do $$
declare sid uuid; aid uuid;
begin
  select id into sid from public.students where name = '周岱莉' order by created_at limit 1;
  if sid is null then raise exception '找不到周岱莉，請先執行周岱莉的匯入'; end if;
  if not exists (select 1 from public.attendance where student_id = sid and (created_at at time zone 'Asia/Taipei')::date = date '2026-11-28') then
    insert into public.attendance (student_id, method, created_at) values (sid, 'paper', '2026-11-28 10:00:00+08') returning id into aid;
    insert into public.session_ledger (student_id, delta, kind, note, attendance_id, created_at) values (sid, -1, 'checkin', '忘記簽名，補記', aid, '2026-11-28 10:00:00+08');
  end if;
end $$;
select s.name as 學員,
  (select coalesce(sum(delta),0) from public.session_ledger l where l.pool_id = coalesce(s.pool_id, s.id)) as 剩餘堂數,
  coalesce((select string_agg(to_char(a.created_at at time zone 'Asia/Taipei', 'HH24:MI'), '、') from public.attendance a
            where a.student_id = s.id and (a.created_at at time zone 'Asia/Taipei')::date = (now() at time zone 'Asia/Taipei')::date), '今天沒有簽到') as 今天簽到
from public.students s where s.name = '周岱莉';
