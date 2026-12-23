-- =====================================================================
-- chang.fit 學員檔案資料庫設定（貼到 Supabase → SQL Editor → Run）
-- 可以重複執行，不會刪掉已經存在的資料。
-- 學員：用私人連結（隨機代碼）＋ 4 位數密碼，透過下面的函式讀寫「自己的」資料。
-- 教練：用 Email 登入，信箱列在 coach_emails 的人可以看、改全部學員。
-- =====================================================================

create extension if not exists pgcrypto with schema extensions;

-- ---------- 表格 ----------
create table if not exists public.coach_emails (
  email text primary key
);
insert into public.coach_emails (email) values ('isaac910423@gmail.com') on conflict do nothing;

create table if not exists public.students (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  note text default '',
  token_hash text unique not null,      -- 私人連結代碼的雜湊（不存原文）
  pin_hash text not null,               -- 4 位數密碼的雜湊
  consent_at timestamptz,               -- 學員同意個資說明的時間
  failed_attempts int not null default 0,
  locked_until timestamptz,
  created_at timestamptz not null default now()
);

create table if not exists public.plans (
  student_id uuid primary key references public.students(id) on delete cascade,
  items jsonb not null default '[]'::jsonb,   -- [{video, name, dose, note}]
  note text default '',
  updated_at timestamptz not null default now()
);

create table if not exists public.assessments (
  id uuid primary key default gen_random_uuid(),
  student_id uuid not null references public.students(id) on delete cascade,
  created_at timestamptz not null default now(),
  data jsonb not null
);
create index if not exists assessments_student_idx on public.assessments(student_id, created_at desc);

-- ---------- 權限：全部關起來，只開給教練 ----------
alter table public.coach_emails enable row level security;
alter table public.students enable row level security;
alter table public.plans enable row level security;
alter table public.assessments enable row level security;

create or replace function public.is_coach() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.coach_emails where email = lower(coalesce(auth.jwt() ->> 'email', '')));
$$;

drop policy if exists coach_all_students on public.students;
create policy coach_all_students on public.students for all to authenticated using (public.is_coach()) with check (public.is_coach());
drop policy if exists coach_all_plans on public.plans;
create policy coach_all_plans on public.plans for all to authenticated using (public.is_coach()) with check (public.is_coach());
drop policy if exists coach_all_assessments on public.assessments;
create policy coach_all_assessments on public.assessments for all to authenticated using (public.is_coach()) with check (public.is_coach());
drop policy if exists coach_read_self on public.coach_emails;
create policy coach_read_self on public.coach_emails for select to authenticated using (public.is_coach());

-- ---------- 小工具 ----------
create or replace function public._token_hash(p_token text) returns text
language sql immutable set search_path = public, extensions as $$
  select encode(extensions.digest(coalesce(p_token, ''), 'sha256'), 'hex');
$$;

create or replace function public._new_pin() returns text
language sql volatile set search_path = public, extensions as $$
  select lpad(((get_byte(extensions.gen_random_bytes(2), 0) * 256 + get_byte(extensions.gen_random_bytes(2), 1)) % 10000)::text, 4, '0');
$$;

-- 驗證學員：回傳 {id} 或 {error}；不用 raise，失敗次數才會真的存下來。密碼錯 10 次鎖 15 分鐘
drop function if exists public._student_auth(text, text);
drop function if exists public.student_open(text, text);
drop function if exists public.student_consent(text, text);
drop function if exists public.student_save_assessment(text, text, jsonb);

create or replace function public._student_check(p_token text, p_pin text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare s public.students;
begin
  select * into s from public.students where token_hash = public._token_hash(p_token);
  if s.id is null then return jsonb_build_object('error', 'invalid_link'); end if;
  if s.locked_until is not null and s.locked_until > now() then return jsonb_build_object('error', 'locked'); end if;
  if s.pin_hash <> extensions.crypt(coalesce(p_pin, ''), s.pin_hash) then
    update public.students set failed_attempts = failed_attempts + 1,
      locked_until = case when failed_attempts + 1 >= 10 then now() + interval '15 minutes' else null end
      where id = s.id;
    return jsonb_build_object('error', case when s.failed_attempts + 1 >= 10 then 'locked' else 'wrong_pin' end);
  end if;
  if s.failed_attempts <> 0 then
    update public.students set failed_attempts = 0, locked_until = null where id = s.id;
  end if;
  return jsonb_build_object('id', s.id);
end $$;

-- ---------- 學員用（不用登入，靠連結代碼＋密碼）；回傳 {error} 代表失敗 ----------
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
                             from (select * from public.assessments where student_id = s.id order by created_at desc limit 20) a), '[]'::jsonb)
  ) into out from public.students s where s.id = sid;
  return out;
end $$;

create or replace function public.student_consent(p_token text, p_pin text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare chk jsonb;
begin
  chk := public._student_check(p_token, p_pin);
  if chk ? 'error' then return chk; end if;
  update public.students set consent_at = coalesce(consent_at, now()) where id = (chk->>'id')::uuid;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.student_save_assessment(p_token text, p_pin text, p_data jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare chk jsonb; sid uuid; nid uuid;
begin
  chk := public._student_check(p_token, p_pin);
  if chk ? 'error' then return chk; end if;
  sid := (chk->>'id')::uuid;
  if (select consent_at from public.students where id = sid) is null then return jsonb_build_object('error', 'no_consent'); end if;
  if octet_length(p_data::text) > 3000000 then return jsonb_build_object('error', 'too_large'); end if;
  if (select count(*) from public.assessments where student_id = sid and created_at > now() - interval '1 day') >= 20 then
    return jsonb_build_object('error', 'too_many');
  end if;
  insert into public.assessments (student_id, data) values (sid, p_data) returning id into nid;
  return jsonb_build_object('id', nid);
end $$;

-- ---------- 教練用（要登入，信箱在 coach_emails）----------
create or replace function public.coach_create_student(p_name text, p_note text default '') returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare tok text; pin text; nid uuid;
begin
  if not public.is_coach() then raise exception 'not_coach'; end if;
  tok := encode(extensions.gen_random_bytes(16), 'hex');
  pin := public._new_pin();
  insert into public.students (name, note, token_hash, pin_hash)
    values (p_name, coalesce(p_note, ''), public._token_hash(tok), extensions.crypt(pin, extensions.gen_salt('bf')))
    returning id into nid;
  insert into public.plans (student_id) values (nid);
  return jsonb_build_object('id', nid, 'token', tok, 'pin', pin);
end $$;

-- 重新產生連結與密碼（舊連結立刻失效）
create or replace function public.coach_reset_link(p_student uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare tok text; pin text;
begin
  if not public.is_coach() then raise exception 'not_coach'; end if;
  tok := encode(extensions.gen_random_bytes(16), 'hex');
  pin := public._new_pin();
  update public.students set token_hash = public._token_hash(tok), pin_hash = extensions.crypt(pin, extensions.gen_salt('bf')),
    failed_attempts = 0, locked_until = null where id = p_student;
  if not found then raise exception 'not_found'; end if;
  return jsonb_build_object('token', tok, 'pin', pin);
end $$;

-- =====================================================================
-- 簽到與堂數（2026-12-03 新增）
-- =====================================================================
create table if not exists public.class_sessions (
  id uuid primary key default gen_random_uuid(),
  title text not null default '今日課程',
  code text not null,                      -- 4 位數簽到碼
  starts_at timestamptz not null default now(),
  expires_at timestamptz not null,
  closed boolean not null default false
);
create index if not exists class_sessions_code_idx on public.class_sessions(code) where not closed;

create table if not exists public.attendance (
  id uuid primary key default gen_random_uuid(),
  student_id uuid not null references public.students(id) on delete cascade,
  session_id uuid references public.class_sessions(id) on delete set null,
  method text not null default 'code',     -- code = 學員輸入簽到碼；coach = 教練幫忙簽
  created_at timestamptz not null default now()
);
create unique index if not exists attendance_once_idx on public.attendance(student_id, session_id) where session_id is not null;
create index if not exists attendance_student_idx on public.attendance(student_id, created_at desc);

-- 堂數帳本：買課 +N、簽到 -1（刪除簽到時對應的 -1 會一起刪掉）
create table if not exists public.session_ledger (
  id uuid primary key default gen_random_uuid(),
  student_id uuid not null references public.students(id) on delete cascade,
  delta int not null,
  kind text not null default 'buy',        -- buy 買課、checkin 簽到、adjust 調整
  note text default '',
  attendance_id uuid references public.attendance(id) on delete cascade,
  created_at timestamptz not null default now()
);
create index if not exists ledger_student_idx on public.session_ledger(student_id);

alter table public.students add column if not exists code_fails int not null default 0;
alter table public.students add column if not exists code_fail_at timestamptz;

alter table public.class_sessions enable row level security;
alter table public.attendance enable row level security;
alter table public.session_ledger enable row level security;
drop policy if exists coach_all_sessions on public.class_sessions;
create policy coach_all_sessions on public.class_sessions for all to authenticated using (public.is_coach()) with check (public.is_coach());
drop policy if exists coach_all_attendance on public.attendance;
create policy coach_all_attendance on public.attendance for all to authenticated using (public.is_coach()) with check (public.is_coach());
drop policy if exists coach_all_ledger on public.session_ledger;
create policy coach_all_ledger on public.session_ledger for all to authenticated using (public.is_coach()) with check (public.is_coach());

create or replace function public._remaining(p_student uuid) returns int
language sql stable security definer set search_path = public as $$
  select coalesce(sum(delta), 0)::int from public.session_ledger where student_id = p_student;
$$;

-- 學員打開檔案：加上剩餘堂數與出席紀錄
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
    'has_credits', exists (select 1 from public.session_ledger where student_id = s.id),
    'attendance', coalesce((select jsonb_agg(jsonb_build_object('at', x.created_at, 'title', x.title) order by x.created_at desc)
                            from (select a.created_at, coalesce(c.title, '上課') as title from public.attendance a
                                  left join public.class_sessions c on c.id = a.session_id
                                  where a.student_id = s.id order by a.created_at desc limit 30) x), '[]'::jsonb),
    'attend_count', (select count(*) from public.attendance where student_id = s.id)
  ) into out from public.students s where s.id = sid;
  return out;
end $$;

-- 學員簽到：輸入現場的 4 位數簽到碼。簽到碼錯 8 次（1 小時內）暫停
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
    return jsonb_build_object('ok', true, 'already', true, 'title', ses.title, 'remaining', public._remaining(sid));
  end if;
  insert into public.attendance (student_id, session_id, method) values (sid, ses.id, 'code') returning id into aid;
  if exists (select 1 from public.session_ledger where student_id = sid) then
    insert into public.session_ledger (student_id, delta, kind, attendance_id, note) values (sid, -1, 'checkin', aid, ses.title);
  end if;
  return jsonb_build_object('ok', true, 'title', ses.title, 'remaining', public._remaining(sid),
                            'has_credits', exists (select 1 from public.session_ledger where student_id = sid));
end $$;

-- 教練開始上課：產生 4 位數簽到碼（同一時間開著的場次不重複）
create or replace function public.coach_start_session(p_title text default '今日課程', p_hours numeric default 3) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare c text; r public.class_sessions; tries int := 0;
begin
  if not public.is_coach() then raise exception 'not_coach'; end if;
  loop
    c := public._new_pin(); tries := tries + 1;
    exit when not exists (select 1 from public.class_sessions where code = c and not closed and expires_at > now()) or tries > 20;
  end loop;
  insert into public.class_sessions (title, code, expires_at)
    values (coalesce(nullif(trim(p_title), ''), '今日課程'), c, now() + make_interval(mins => greatest(10, least(720, round(p_hours * 60)::int))))
    returning * into r;
  return to_jsonb(r);
end $$;

-- 教練幫學員簽到（學員忘了帶手機時）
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
  if exists (select 1 from public.session_ledger where student_id = p_student) then
    insert into public.session_ledger (student_id, delta, kind, attendance_id, note) values (p_student, -1, 'checkin', aid, coalesce(t, '教練簽到'));
  end if;
  return jsonb_build_object('ok', true, 'remaining', public._remaining(p_student));
end $$;

-- ---------- 函式權限 ----------
revoke all on function public._student_check(text, text) from public, anon, authenticated;
revoke all on function public._new_pin() from public, anon, authenticated;
grant execute on function public.student_open(text, text) to anon, authenticated;
grant execute on function public.student_consent(text, text) to anon, authenticated;
grant execute on function public.student_save_assessment(text, text, jsonb) to anon, authenticated;
grant execute on function public.coach_create_student(text, text) to authenticated;
grant execute on function public.coach_reset_link(uuid) to authenticated;
grant execute on function public.is_coach() to authenticated;
revoke execute on function public.coach_create_student(text, text) from public, anon;
revoke execute on function public.coach_reset_link(uuid) from public, anon;
grant execute on function public.student_checkin(text, text, text) to anon, authenticated;
revoke all on function public._remaining(uuid) from public, anon, authenticated;
revoke execute on function public.coach_start_session(text, numeric) from public, anon;
revoke execute on function public.coach_checkin(uuid, uuid) from public, anon;
grant execute on function public.coach_start_session(text, numeric) to authenticated;
grant execute on function public.coach_checkin(uuid, uuid) to authenticated;

-- ---------- 表格權限（新版 Supabase 專案不會自動開放，必須明確授權；實際讀寫仍受上面的 RLS 規則限制）----------
grant usage on schema public to anon, authenticated;
grant select, insert, update, delete on table public.students, public.plans, public.assessments, public.class_sessions, public.attendance, public.session_ledger to authenticated;
grant select on table public.coach_emails to authenticated;

-- ---------- 共用課程堂數（2026-12-04）：共用的學員指向同一個堂數帳戶 pool_id ----------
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

create table if not exists public.session_logs (
  id uuid primary key default gen_random_uuid(),
  student_id uuid not null references public.students(id) on delete cascade,
  log_date date not null default ((now() at time zone 'Asia/Taipei')::date),
  data jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);
create index if not exists session_logs_student_idx on public.session_logs(student_id, log_date);
alter table public.session_logs enable row level security;
drop policy if exists coach_all_logs on public.session_logs;
create policy coach_all_logs on public.session_logs for all to authenticated using (public.is_coach()) with check (public.is_coach());
grant select, insert, update, delete on table public.session_logs to authenticated;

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
    'attend_count', (select count(*) from public.attendance where student_id = s.id),
    'logs', coalesce((select jsonb_agg(jsonb_build_object('date', g.log_date, 'data', g.data) order by g.log_date, g.created_at)
                      from (select * from public.session_logs where student_id = s.id order by log_date desc limit 300) g), '[]'::jsonb)
  ) into out from public.students s where s.id = sid;
  return out;
end $$;
grant execute on function public.student_open(text, text) to anon, authenticated;

alter table public.students add column if not exists body_model jsonb;
alter table public.students alter column body_model set default '{"version":1,"regions":{"thoracic":{"rot_r":45,"rot_l":45,"side_r":25,"side_l":25,"flex":35,"ext":20,"b_rot":0,"b_side":0,"note":""},"pelvis":{"rot_r":25,"rot_l":25,"ant":25,"post":30,"shift_r":50,"shift_l":50,"b_tilt":0,"b_rot":0,"b_shift":0,"note":""},"shoulder":{"R":{"flex":180,"abd":180,"ext":50,"ir":70,"er":90,"b_rot":0,"b_prot":0},"L":{"flex":180,"abd":180,"ext":50,"ir":70,"er":90,"b_rot":0,"b_prot":0},"note":""},"forearm":{"R":{"pro":80,"sup":85},"L":{"pro":80,"sup":85},"note":""},"hip":{"R":{"flex":120,"ext":20,"abd":45,"add":30,"ir":45,"er":45,"b_rot":0},"L":{"flex":120,"ext":20,"abd":45,"add":30,"ir":45,"er":45,"b_rot":0},"note":""},"knee":{"R":{"flex":145,"ext":5,"b_valgus":0},"L":{"flex":145,"ext":5,"b_valgus":0},"note":""},"ankle":{"R":{"df":20,"pf":50,"inv":25,"ev":15,"b_arch":0},"L":{"df":20,"pf":50,"inv":25,"ev":15,"b_arch":0},"note":""}}}'::jsonb;
update public.students set body_model = '{"version":1,"regions":{"thoracic":{"rot_r":45,"rot_l":45,"side_r":25,"side_l":25,"flex":35,"ext":20,"b_rot":0,"b_side":0,"note":""},"pelvis":{"rot_r":25,"rot_l":25,"ant":25,"post":30,"shift_r":50,"shift_l":50,"b_tilt":0,"b_rot":0,"b_shift":0,"note":""},"shoulder":{"R":{"flex":180,"abd":180,"ext":50,"ir":70,"er":90,"b_rot":0,"b_prot":0},"L":{"flex":180,"abd":180,"ext":50,"ir":70,"er":90,"b_rot":0,"b_prot":0},"note":""},"forearm":{"R":{"pro":80,"sup":85},"L":{"pro":80,"sup":85},"note":""},"hip":{"R":{"flex":120,"ext":20,"abd":45,"add":30,"ir":45,"er":45,"b_rot":0},"L":{"flex":120,"ext":20,"abd":45,"add":30,"ir":45,"er":45,"b_rot":0},"note":""},"knee":{"R":{"flex":145,"ext":5,"b_valgus":0},"L":{"flex":145,"ext":5,"b_valgus":0},"note":""},"ankle":{"R":{"df":20,"pf":50,"inv":25,"ev":15,"b_arch":0},"L":{"df":20,"pf":50,"inv":25,"ev":15,"b_arch":0},"note":""}}}'::jsonb where body_model is null;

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
    'attend_count', (select count(*) from public.attendance where student_id = s.id),
    'body_model', s.body_model,
    'logs', coalesce((select jsonb_agg(jsonb_build_object('date', g.log_date, 'data', g.data) order by g.log_date, g.created_at)
                      from (select * from public.session_logs where student_id = s.id order by log_date desc limit 300) g), '[]'::jsonb)
  ) into out from public.students s where s.id = sid;
  return out;
end $$;
grant execute on function public.student_open(text, text) to anon, authenticated;

