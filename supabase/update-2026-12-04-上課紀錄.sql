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
