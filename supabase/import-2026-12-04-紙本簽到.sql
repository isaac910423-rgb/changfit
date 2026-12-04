alter table public.students add column if not exists pool_id uuid;
alter table public.session_ledger add column if not exists pool_id uuid;
update public.session_ledger set pool_id = student_id where pool_id is null;
create index if not exists ledger_pool_idx on public.session_ledger(pool_id);

create or replace function public._pool(p_student uuid) returns uuid
language sql stable security definer set search_path = public as $$
  select coalesce(pool_id, id) from public.students where id = p_student;
$$;

create or replace function public._ledger_pool() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.pool_id is null then new.pool_id := public._pool(new.student_id); end if;
  return new;
end $$;
drop trigger if exists ledger_pool_trg on public.session_ledger;
create trigger ledger_pool_trg before insert on public.session_ledger for each row execute function public._ledger_pool();

create or replace function public._remaining(p_student uuid) returns int
language sql stable security definer set search_path = public as $$
  select coalesce(sum(delta), 0)::int from public.session_ledger where pool_id = public._pool(p_student);
$$;

create or replace function public._has_credits(p_student uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.session_ledger where pool_id = public._pool(p_student));
$$;

create or replace function public.student_open(p_token text, p_pin text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare chk jsonb; sid uuid; out jsonb;
begin
  chk := public._student_check(p_token, p_pin);
  if chk ? 'error' then return chk; end if;
  sid := (chk->>'id')::uuid;
  select jsonb_build_object(
    'name', s.name,
    'consented', s.consent_at is not null,
    'plan', (select jsonb_build_object('items', p.items, 'note', p.note, 'updated_at', p.updated_at) from public.plans p where p.student_id = s.id),
    'assessments', coalesce((select jsonb_agg(jsonb_build_object('id', a.id, 'created_at', a.created_at, 'data', a.data) order by a.created_at desc)
                             from (select * from public.assessments where student_id = s.id order by created_at desc limit 20) a), '[]'::jsonb),
    'remaining', public._remaining(s.id),
    'has_credits', public._has_credits(s.id),
    'shared_with', coalesce((select jsonb_agg(o.name order by o.name) from public.students o
                             where o.id <> s.id and coalesce(o.pool_id, o.id) = public._pool(s.id)), '[]'::jsonb),
    'attendance', coalesce((select jsonb_agg(jsonb_build_object('at', x.created_at, 'title', x.title) order by x.created_at desc)
                            from (select a.created_at, coalesce(c.title, '上課') as title from public.attendance a
                                  left join public.class_sessions c on c.id = a.session_id
                                  where a.student_id = s.id order by a.created_at desc limit 30) x), '[]'::jsonb),
    'attend_count', (select count(*) from public.attendance where student_id = s.id)
  ) into out from public.students s where s.id = sid;
  return out;
end $$;

create or replace function public.student_checkin(p_token text, p_pin text, p_code text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare chk jsonb; sid uuid; ses public.class_sessions; s public.students; aid uuid;
begin
  chk := public._student_check(p_token, p_pin);
  if chk ? 'error' then return chk; end if;
  sid := (chk->>'id')::uuid;
  select * into s from public.students where id = sid;
  if s.consent_at is null then return jsonb_build_object('error', 'no_consent'); end if;
  if s.code_fail_at is not null and s.code_fail_at > now() - interval '1 hour' and s.code_fails >= 8 then
    return jsonb_build_object('error', 'too_many_codes');
  end if;
  select * into ses from public.class_sessions
    where code = trim(coalesce(p_code, '')) and not closed and expires_at > now() order by starts_at desc limit 1;
  if ses.id is null then
    update public.students set
      code_fails = case when code_fail_at is null or code_fail_at < now() - interval '1 hour' then 1 else code_fails + 1 end,
      code_fail_at = case when code_fail_at is null or code_fail_at < now() - interval '1 hour' then now() else code_fail_at end
      where id = sid;
    return jsonb_build_object('error', 'bad_code');
  end if;
  update public.students set code_fails = 0, code_fail_at = null where id = sid;
  if exists (select 1 from public.attendance where student_id = sid and session_id = ses.id) then
    return jsonb_build_object('ok', true, 'already', true, 'title', ses.title, 'remaining', public._remaining(sid), 'has_credits', public._has_credits(sid));
  end if;
  insert into public.attendance (student_id, session_id, method) values (sid, ses.id, 'code') returning id into aid;
  if public._has_credits(sid) then
    insert into public.session_ledger (student_id, delta, kind, attendance_id, note) values (sid, -1, 'checkin', aid, ses.title);
  end if;
  return jsonb_build_object('ok', true, 'title', ses.title, 'remaining', public._remaining(sid), 'has_credits', public._has_credits(sid));
end $$;

create or replace function public.coach_checkin(p_student uuid, p_session uuid default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare aid uuid; t text;
begin
  if not public.is_coach() then raise exception 'not_coach'; end if;
  if p_session is not null and exists (select 1 from public.attendance where student_id = p_student and session_id = p_session) then
    return jsonb_build_object('ok', true, 'already', true, 'remaining', public._remaining(p_student));
  end if;
  insert into public.attendance (student_id, session_id, method) values (p_student, p_session, 'coach') returning id into aid;
  select title into t from public.class_sessions where id = p_session;
  if public._has_credits(p_student) then
    insert into public.session_ledger (student_id, delta, kind, attendance_id, note) values (p_student, -1, 'checkin', aid, coalesce(t, '教練簽到'));
  end if;
  return jsonb_build_object('ok', true, 'remaining', public._remaining(p_student));
end $$;

create or replace function public.coach_share_pool(p_student uuid, p_with uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a_pool uuid; b_pool uuid;
begin
  if not public.is_coach() then raise exception 'not_coach'; end if;
  if p_student = p_with then raise exception 'same_student'; end if;
  a_pool := public._pool(p_student); b_pool := public._pool(p_with);
  if a_pool is null or b_pool is null then raise exception 'not_found'; end if;
  if a_pool <> b_pool then
    update public.students set pool_id = b_pool where coalesce(pool_id, id) = a_pool;
    update public.session_ledger set pool_id = b_pool where pool_id = a_pool;
  end if;
  update public.students set pool_id = b_pool where id = p_with;
  return jsonb_build_object('ok', true, 'remaining', public._remaining(p_student));
end $$;

create or replace function public.coach_unshare_pool(p_student uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare p uuid; np uuid;
begin
  if not public.is_coach() then raise exception 'not_coach'; end if;
  p := public._pool(p_student);
  if p = p_student and exists (select 1 from public.students where pool_id = p_student and id <> p_student) then
    np := gen_random_uuid();
    update public.students set pool_id = np where pool_id = p_student and id <> p_student;
    update public.session_ledger set pool_id = np where pool_id = p_student;
  end if;
  update public.students set pool_id = null where id = p_student;
  return jsonb_build_object('ok', true, 'remaining', public._remaining(p_student));
end $$;

revoke all on function public._pool(uuid) from public, anon, authenticated;
revoke all on function public._remaining(uuid) from public, anon, authenticated;
revoke all on function public._has_credits(uuid) from public, anon, authenticated;
revoke execute on function public.coach_share_pool(uuid, uuid) from public, anon;
revoke execute on function public.coach_unshare_pool(uuid) from public, anon;
grant execute on function public.coach_share_pool(uuid, uuid) to authenticated;
grant execute on function public.coach_unshare_pool(uuid) to authenticated;
grant execute on function public.student_checkin(text, text, text) to anon, authenticated;
grant execute on function public.student_open(text, text) to anon, authenticated;

create temp table _imp(pool int, name text, at timestamptz, delta int, kind text, note text);
insert into _imp values
(1,'謝合益','2025-10-11 09:00:00+08'::timestamptz,10,'buy','紙本：買 10 堂'),
(1,'謝合益','2025-10-11 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2025-10-18 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2025-10-25 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2025-11-02 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2025-11-05 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2025-11-12 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2025-11-22 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2025-11-29 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2025-12-04 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2025-12-27 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2026-01-04 09:00:00+08'::timestamptz,10,'buy','紙本：買 10 堂'),
(1,'謝合益','2026-01-04 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2026-01-08 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2026-01-24 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2026-01-31 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2026-02-07 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2026-02-09 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2026-02-22 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2026-03-01 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2026-03-07 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2026-03-10 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2026-03-21 09:00:00+08'::timestamptz,10,'buy','紙本：買 10 堂'),
(1,'謝合益','2026-03-21 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2026-03-28 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2026-03-31 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2026-04-11 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2026-04-18 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2026-04-25 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2026-05-09 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2026-05-17 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2026-05-20 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'王姿仁','2026-06-03 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2026-06-06 09:00:00+08'::timestamptz,10,'buy','紙本：買 10 堂'),
(1,'謝合益','2026-06-06 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2026-06-13 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2026-06-13 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2026-06-21 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2026-06-27 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'王姿仁','2026-07-01 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2026-07-04 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'王姿仁','2026-07-08 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2026-07-12 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2026-07-17 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'王姿仁','2026-07-22 09:00:00+08'::timestamptz,10,'buy','紙本：買 10 堂'),
(1,'王姿仁','2026-07-22 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2026-07-25 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'王姿仁','2026-07-29 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2026-08-01 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'王姿仁','2026-08-05 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2026-08-08 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'王姿仁','2026-08-12 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2026-08-15 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'王姿仁','2026-08-19 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2026-08-22 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'王姿仁','2026-08-26 09:00:00+08'::timestamptz,10,'buy','紙本：買 10 堂'),
(1,'王姿仁','2026-08-26 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2026-08-28 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'王姿仁','2026-09-02 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2026-09-05 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'王姿仁','2026-09-09 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'王姿仁','2026-09-16 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2026-09-18 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'王姿仁','2026-09-23 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2026-10-03 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'王姿仁','2026-10-07 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2026-10-10 09:00:00+08'::timestamptz,10,'buy','紙本：買 10 堂'),
(1,'謝合益','2026-10-10 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2026-10-17 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2026-10-24 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'王姿仁','2026-10-29 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2026-10-31 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'王姿仁','2026-11-03 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'王姿仁','2026-11-11 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2026-11-12 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2026-11-14 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'王姿仁','2026-11-20 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'謝合益','2026-11-28 09:00:00+08'::timestamptz,10,'buy','紙本：買 10 堂'),
(1,'謝合益','2026-11-28 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(1,'王姿仁','2026-12-02 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉美玲','2025-10-11 09:00:00+08'::timestamptz,10,'buy','紙本：買 10 堂'),
(2,'劉美玲','2025-10-11 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉美玲','2025-10-18 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉美玲','2025-10-25 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2025-10-25 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2025-11-01 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉美玲','2025-11-01 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉美玲','2025-11-05 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2025-11-07 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2025-11-12 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉美玲','2025-11-12 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2025-11-22 09:00:00+08'::timestamptz,10,'buy','紙本：買 10 堂'),
(2,'劉芯瑩','2025-11-22 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉美玲','2025-11-22 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2025-11-29 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉美玲','2025-11-29 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2025-12-03 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉美玲','2025-12-03 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2025-12-21 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉美玲','2025-12-21 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2025-12-27 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉美玲','2025-12-27 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉美玲','2026-01-04 09:00:00+08'::timestamptz,10,'buy','紙本：買 10 堂'),
(2,'劉美玲','2026-01-04 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2026-01-06 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉美玲','2026-01-07 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2026-01-24 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉美玲','2026-01-24 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2026-01-31 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉美玲','2026-01-31 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2026-02-07 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉美玲','2026-02-07 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2026-02-11 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2026-02-22 09:00:00+08'::timestamptz,10,'buy','紙本：買 10 堂'),
(2,'劉芯瑩','2026-02-22 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2026-03-01 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉美玲','2026-03-01 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2026-03-07 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉美玲','2026-03-07 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2026-03-11 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉美玲','2026-03-18 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉美玲','2026-03-25 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉美玲','2026-04-01 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2026-04-01 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2026-04-11 09:00:00+08'::timestamptz,10,'buy','紙本：買 10 堂'),
(2,'劉芯瑩','2026-04-11 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2026-04-18 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2026-04-25 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉美玲','2026-04-25 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2026-05-02 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉美玲','2026-05-02 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉美玲','2026-05-06 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2026-05-09 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉美玲','2026-05-13 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2026-05-17 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2026-05-23 09:00:00+08'::timestamptz,10,'buy','紙本：買 10 堂'),
(2,'劉芯瑩','2026-05-23 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉美玲','2026-06-03 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉美玲','2026-06-03 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2026-06-06 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉美玲','2026-06-10 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2026-06-13 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉美玲','2026-06-17 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2026-06-17 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉美玲','2026-06-24 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2026-06-27 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉美玲','2026-07-01 09:00:00+08'::timestamptz,10,'buy','紙本：買 10 堂'),
(2,'劉美玲','2026-07-01 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2026-07-04 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉美玲','2026-07-08 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2026-07-08 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉美玲','2026-07-15 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2026-07-15 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉美玲','2026-07-22 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2026-07-25 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2026-08-01 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉美玲','2026-08-05 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2026-08-05 09:00:00+08'::timestamptz,10,'buy','紙本：買 10 堂'),
(2,'劉芯瑩','2026-08-05 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉美玲','2026-08-12 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2026-08-15 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉美玲','2026-08-18 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2026-08-22 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉美玲','2026-08-26 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2026-08-26 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉美玲','2026-09-02 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2026-09-05 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉美玲','2026-09-09 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2026-09-12 09:00:00+08'::timestamptz,10,'buy','紙本：買 10 堂'),
(2,'劉芯瑩','2026-09-12 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉美玲','2026-09-16 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2026-09-19 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉美玲','2026-09-23 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉美玲','2026-09-30 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2026-10-03 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2026-10-10 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉美玲','2026-10-14 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2026-10-17 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉美玲','2026-10-21 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2026-10-24 09:00:00+08'::timestamptz,10,'buy','紙本：買 10 堂'),
(2,'劉芯瑩','2026-10-24 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉美玲','2026-10-28 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2026-10-28 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉美玲','2026-11-04 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2026-11-04 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉美玲','2026-11-11 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2026-11-11 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2026-11-18 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2026-11-25 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2026-12-02 10:00:00+08'::timestamptz,-1,'checkin','紙本簽到'),
(2,'劉芯瑩','2026-12-02 09:00:00+08'::timestamptz,10,'buy','紙本：買 10 堂（尚未繳費）'),
(2,'劉美玲','2026-12-02 10:00:00+08'::timestamptz,-1,'checkin','忘記簽名，補記');
do $$
declare r record; sid uuid; pid uuid; aid uuid; nm text; grp int;
begin
  for nm in select unnest(array['王姿仁','謝合益','劉美玲','劉芯瑩']) loop
    if not exists (select 1 from public.students where name = nm) then
      update public.students set name = nm where id = (select id from public.students where name = any(case nm
        when '王姿仁' then array['王之仁','王資仁'] when '謝合益' then array['謝和益','謝和義','謝合義']
        when '劉芯瑩' then array['劉欣瑩','劉心瑩','劉欣莹'] else array['劉美琳'] end) order by created_at limit 1);
    end if;
    if not exists (select 1 from public.students where name = nm) then
      insert into public.students (name, token_hash, pin_hash) values (nm, encode(extensions.gen_random_bytes(32), 'hex'), 'reset-needed') returning id into sid;
      insert into public.plans (student_id) values (sid);
    end if;
  end loop;
  for grp in 1..2 loop
    select s.id into pid from public.students s where s.name = case grp when 1 then '謝合益' else '劉美玲' end order by s.created_at limit 1;
    pid := coalesce((select pool_id from public.students where id = pid), pid);
    if exists (select 1 from public.session_ledger l where l.pool_id = pid and l.note like '紙本%') then
      raise notice '第 % 組已匯入過，略過', grp; continue;
    end if;
    for sid in select id from public.students where name in (select distinct name from _imp where pool = grp) loop
      update public.session_ledger set pool_id = pid where pool_id = coalesce((select pool_id from public.students where id = sid), sid);
      update public.students set pool_id = pid where id = sid or pool_id = sid;
    end loop;
    for r in select * from _imp where pool = grp order by at loop
      select id into sid from public.students where name = r.name order by created_at limit 1;
      aid := null;
      if r.kind = 'checkin' then
        insert into public.attendance (student_id, method, created_at) values (sid, 'paper', r.at) returning id into aid;
      end if;
      insert into public.session_ledger (student_id, pool_id, delta, kind, note, attendance_id, created_at) values (sid, pid, r.delta, r.kind, r.note, aid, r.at);
    end loop;
  end loop;
end $$;
select s.name, (select coalesce(sum(delta),0) from public.session_ledger l where l.pool_id = coalesce(s.pool_id, s.id)) as 剩餘堂數
from public.students s where s.name in ('王姿仁','謝合益','劉美玲','劉芯瑩') order by s.name;
