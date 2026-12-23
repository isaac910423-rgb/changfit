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

select name as 學員, (body_model is not null) as 已建立身體模型 from public.students order by created_at;
