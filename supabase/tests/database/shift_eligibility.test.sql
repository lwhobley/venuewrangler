-- Cancelled and expired shifts stay off the schedule.
begin;
select no_plan();

create function pg_temp.act_as(p text) returns void language sql as $$
  select set_config('role', 'authenticated', true),
         set_config('request.jwt.claim.sub', p, true);
$$;
grant execute on function pg_temp.act_as(text) to public;

insert into auth.users (id, email, email_confirmed_at)
select ('a1100000-0000-4000-8000-00000000000' || n)::uuid, 'pt' || n || '@example.com', now()
from generate_series(1, 6) n;
-- 1 owner, 2 manager, 3 Ann (staff), 4 Bob (staff), 5 new owner, 6 second manager
insert into public.organizations (id, name) values
  ('a1200000-0000-4000-8000-000000000001', 'PT Org A'), ('a1200000-0000-4000-8000-000000000002', 'PT Org B');
insert into public.venues (id, organization_id, name, timezone, latitude, longitude) values
  ('a1300000-0000-4000-8000-000000000001', 'a1200000-0000-4000-8000-000000000001', 'PT Venue A', 'America/Chicago', 1, 1),
  ('a1300000-0000-4000-8000-000000000002', 'a1200000-0000-4000-8000-000000000002', 'PT Venue B', 'America/Chicago', 2, 2);
insert into public.memberships (id, user_id, organization_id, venue_id, role) values
  ('a1400000-0000-4000-8000-000000000001', 'a1100000-0000-4000-8000-000000000001', 'a1200000-0000-4000-8000-000000000001', null, 'organization_owner'),
  ('a1400000-0000-4000-8000-000000000002', 'a1100000-0000-4000-8000-000000000002', 'a1200000-0000-4000-8000-000000000001', 'a1300000-0000-4000-8000-000000000001', 'venue_manager'),
  ('a1400000-0000-4000-8000-000000000003', 'a1100000-0000-4000-8000-000000000003', 'a1200000-0000-4000-8000-000000000001', 'a1300000-0000-4000-8000-000000000001', 'staff'),
  ('a1400000-0000-4000-8000-000000000004', 'a1100000-0000-4000-8000-000000000004', 'a1200000-0000-4000-8000-000000000001', 'a1300000-0000-4000-8000-000000000001', 'staff'),
  ('a1400000-0000-4000-8000-000000000005', 'a1100000-0000-4000-8000-000000000005', 'a1200000-0000-4000-8000-000000000001', 'a1300000-0000-4000-8000-000000000001', 'staff'),
  ('a1400000-0000-4000-8000-000000000006', 'a1100000-0000-4000-8000-000000000006', 'a1200000-0000-4000-8000-000000000001', 'a1300000-0000-4000-8000-000000000001', 'venue_manager'),
  ('a1400000-0000-4000-8000-00000000000b', 'a1100000-0000-4000-8000-000000000003', 'a1200000-0000-4000-8000-000000000002', 'a1300000-0000-4000-8000-000000000002', 'staff');
insert into public.shifts (id, organization_id, venue_id, staff_id, start_time, end_time)
select ('a1500000-0000-4000-8000-00000000000' || n)::uuid, 'a1200000-0000-4000-8000-000000000001',
       'a1300000-0000-4000-8000-000000000001', 'a1100000-0000-4000-8000-000000000003',
       now() + make_interval(days => n), now() + make_interval(days => n, hours => 6)
from generate_series(1, 5) n;

-- Reuse the same shift IDs across a schedule edit. A claim or an approval
-- made for the original hours must never transfer to the new hours.
update public.shifts set staff_id = null where id='a1500000-0000-4000-8000-000000000005';
select pg_temp.act_as('a1100000-0000-4000-8000-000000000003');
insert into public.shift_swaps(id,shift_id) values
  ('a1800000-0000-4000-8000-000000000001','a1500000-0000-4000-8000-000000000001'),
  ('a1800000-0000-4000-8000-000000000002','a1500000-0000-4000-8000-000000000002');
insert into public.staff_requests(id,venue_id,kind,requested_shift_id,title) values
  ('a1600000-0000-4000-8000-000000000005','a1300000-0000-4000-8000-000000000001','add_shift','a1500000-0000-4000-8000-000000000005','Pick up');
select pg_temp.act_as('a1100000-0000-4000-8000-000000000004');
update public.shift_swaps set status='claimed', accepted_by=auth.uid()
  where id='a1800000-0000-4000-8000-000000000001';
select pg_temp.act_as('a1100000-0000-4000-8000-000000000002');
update public.shifts set start_time=start_time, end_time=end_time;
select is((select status from public.shift_swaps where id='a1800000-0000-4000-8000-000000000001'),
  'claimed','saving unchanged hours preserves the claim');
select is((select status from public.staff_requests where id='a1600000-0000-4000-8000-000000000005'),
  'pending','saving unchanged hours preserves the request');
update public.shifts set start_time=start_time+interval '14 days', end_time=end_time+interval '14 days'
 where id in ('a1500000-0000-4000-8000-000000000001','a1500000-0000-4000-8000-000000000005');
update public.shifts set end_time=end_time+interval '1 hour'
 where id='a1500000-0000-4000-8000-000000000002';
select is((select status from public.shift_swaps where id='a1800000-0000-4000-8000-000000000001'),
  'cancelled','moving a claimed shift closes the claim');
select is((select status from public.shift_swaps where id='a1800000-0000-4000-8000-000000000002'),
  'cancelled','changing only the end time closes the offer');
select is((select status from public.staff_requests where id='a1600000-0000-4000-8000-000000000005'),
  'cancelled','moving an opening closes its Add Shift request');
select throws_ok($$ update public.shift_swaps set status='accepted' where id='a1800000-0000-4000-8000-000000000001' $$,
  '42501',null,'a stale claim cannot transfer the new hours');
select throws_ok($$ update public.staff_requests set status='approved' where id='a1600000-0000-4000-8000-000000000005' $$,
  '42501',null,'a stale pickup cannot transfer the new hours');
select ok((select staff_id='a1100000-0000-4000-8000-000000000003' from public.shifts where id='a1500000-0000-4000-8000-000000000001'),
  'the original assignee keeps the rescheduled shift');
select ok((select staff_id is null from public.shifts where id='a1500000-0000-4000-8000-000000000005'),
  'the rescheduled opening stays vacant');
reset role;

-- A cancelled POS-mapped shift remains as a row. Its pending requests must
-- close, and even a pre-existing stale request must not put it back on sale.
update public.shifts set staff_id = null where id = 'a1500000-0000-4000-8000-000000000001';
select pg_temp.act_as('a1100000-0000-4000-8000-000000000003');
insert into public.staff_requests (id,venue_id,kind,requested_shift_id,title) values
 ('a1600000-0000-4000-8000-000000000001','a1300000-0000-4000-8000-000000000001','add_shift','a1500000-0000-4000-8000-000000000001','Cover');
select pg_temp.act_as('a1100000-0000-4000-8000-000000000002');
update public.shifts set status='cancelled' where id='a1500000-0000-4000-8000-000000000001';
select is((select status from public.staff_requests where id='a1600000-0000-4000-8000-000000000001'),
  'cancelled','cancelling a shift closes its pending staff request');
select pg_temp.act_as('a1100000-0000-4000-8000-000000000003');
insert into public.staff_requests (id,venue_id,kind,requested_shift_id,title) values
 ('a1600000-0000-4000-8000-000000000002','a1300000-0000-4000-8000-000000000001','add_shift','a1500000-0000-4000-8000-000000000001','Late reply');
select pg_temp.act_as('a1100000-0000-4000-8000-000000000002');
select throws_ok($$ update public.staff_requests set status='approved' where id='a1600000-0000-4000-8000-000000000002' $$,
  'PT409',null,'a delayed approval cannot revive a cancelled shift');
select ok((select status='cancelled' and staff_id is null from public.shifts where id='a1500000-0000-4000-8000-000000000001'),
  'the shift is still cancelled and vacant');

-- A fresh swap after cancellation, and pending swaps that expire before
-- claim or approval, must all be refused. Staff may still withdraw.
update public.shifts set status='cancelled' where id='a1500000-0000-4000-8000-000000000002';
select pg_temp.act_as('a1100000-0000-4000-8000-000000000003');
select throws_ok($$ insert into public.shift_swaps(shift_id) values ('a1500000-0000-4000-8000-000000000002') $$,
  'PT409',null,'a cancelled shift cannot be offered again');
insert into public.shift_swaps(id,shift_id) values
  ('a1800000-0000-4000-8000-000000000003','a1500000-0000-4000-8000-000000000003'),
  ('a1800000-0000-4000-8000-000000000004','a1500000-0000-4000-8000-000000000004');
select pg_temp.act_as('a1100000-0000-4000-8000-000000000004');
update public.shift_swaps set status='claimed',accepted_by=auth.uid() where id='a1800000-0000-4000-8000-000000000004';
select pg_temp.act_as('a1100000-0000-4000-8000-000000000002');
update public.shifts set start_time=start_time-interval '8 days',end_time=end_time-interval '8 days'
  where id in ('a1500000-0000-4000-8000-000000000003','a1500000-0000-4000-8000-000000000004');
select throws_ok($$ update public.shift_swaps set status='accepted' where id='a1800000-0000-4000-8000-000000000004' $$,
  'PT409',null,'an expired swap cannot be approved');
select pg_temp.act_as('a1100000-0000-4000-8000-000000000004');
select throws_ok($$ update public.shift_swaps set status='claimed',accepted_by=auth.uid() where id='a1800000-0000-4000-8000-000000000003' $$,
  'PT409',null,'an expired swap cannot be claimed');
select lives_ok($$ update public.shift_swaps set status='pending',accepted_by=null where id='a1800000-0000-4000-8000-000000000004' $$,
  'an expired claim can still be withdrawn');

select * from finish();
rollback;
