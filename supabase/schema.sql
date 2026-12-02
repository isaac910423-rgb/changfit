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
