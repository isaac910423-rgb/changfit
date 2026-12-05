do $$
declare sid uuid; aid uuid; d date;
begin
  select id into sid from public.students where name = '周岱莉' order by created_at limit 1;
  if sid is null then raise exception '找不到周岱莉，請先執行周岱莉的匯入'; end if;
  update public.attendance set created_at = created_at + interval '7 days'
    where student_id = sid and (created_at at time zone 'Asia/Taipei')::date = date '2026-11-14';
  update public.session_ledger set created_at = created_at + interval '7 days'
    where student_id = sid and kind = 'checkin' and (created_at at time zone 'Asia/Taipei')::date = date '2026-11-14';
  foreach d in array array[date '2026-11-28', date '2026-12-05'] loop
    if not exists (select 1 from public.attendance where student_id = sid and (created_at at time zone 'Asia/Taipei')::date = d) then
      insert into public.attendance (student_id, method, created_at) values (sid, 'paper', (d::text || ' 10:00:00+08')::timestamptz) returning id into aid;
      insert into public.session_ledger (student_id, delta, kind, note, attendance_id, created_at) values (sid, -1, 'checkin', '忘記簽名，補記', aid, (d::text || ' 10:00:00+08')::timestamptz);
    end if;
  end loop;
end $$;
select s.name as 學員,
  (select coalesce(sum(delta),0) from public.session_ledger l where l.pool_id = coalesce(s.pool_id, s.id)) as 剩餘堂數,
  (select string_agg(to_char(a.created_at at time zone 'Asia/Taipei', 'MM/DD'), '、' order by a.created_at) from public.attendance a
     where a.student_id = s.id and a.created_at >= '2026-10-01') as 十月以後上課日期
from public.students s where s.name = '周岱莉';
