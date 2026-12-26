-- pgTAP for 20261225120000_review_fixes_floor_and_events.
begin;
select no_plan();

create function pg_temp.act_as(p text) returns void language sql as $$
  select set_config('role', 'authenticated', true),
         set_config('request.jwt.claim.sub', p, true);
$$;
grant execute on function pg_temp.act_as(text) to public;

insert into auth.users (id, email, email_confirmed_at)
select ('b1100000-0000-4000-8000-00000000000' || n)::uuid, 'fe' || n || '@example.com', now()
from generate_series(1, 4) n;
-- 1 manager, 2 staff, 3 second staff member, 4 staff
insert into public.organizations (id, name) values ('b1200000-0000-4000-8000-000000000001', 'fe Org');
insert into public.venues (id, organization_id, name, timezone) values
  ('b1300000-0000-4000-8000-000000000001', 'b1200000-0000-4000-8000-000000000001', 'fe Venue', 'America/Chicago');
insert into public.memberships (id, user_id, organization_id, venue_id, role) values
  ('b1400000-0000-4000-8000-000000000001', 'b1100000-0000-4000-8000-000000000001', 'b1200000-0000-4000-8000-000000000001', 'b1300000-0000-4000-8000-000000000001', 'venue_manager'),
  ('b1400000-0000-4000-8000-000000000002', 'b1100000-0000-4000-8000-000000000002', 'b1200000-0000-4000-8000-000000000001', 'b1300000-0000-4000-8000-000000000001', 'staff'),
  ('b1400000-0000-4000-8000-000000000003', 'b1100000-0000-4000-8000-000000000003', 'b1200000-0000-4000-8000-000000000001', 'b1300000-0000-4000-8000-000000000001', 'staff'),
  ('b1400000-0000-4000-8000-000000000004', 'b1100000-0000-4000-8000-000000000004', 'b1200000-0000-4000-8000-000000000001', 'b1300000-0000-4000-8000-000000000001', 'staff');
insert into public.floor_plans (id, organization_id, venue_id, name)
values ('b1500000-0000-4000-8000-000000000001', 'b1200000-0000-4000-8000-000000000001', 'b1300000-0000-4000-8000-000000000001', 'Main');
insert into public.floor_tables (id, organization_id, venue_id, floor_plan_id, label, capacity, status)
select ('b1600000-0000-4000-8000-00000000000' || n)::uuid, 'b1200000-0000-4000-8000-000000000001', 'b1300000-0000-4000-8000-000000000001',
       'b1500000-0000-4000-8000-000000000001', 'T' || n, 4, case when n = 4 then 'seated' else 'available' end
from generate_series(1, 6) n;
insert into public.reservations (id, organization_id, venue_id, guest_name, party_size, status, reservation_time)
select ('b1700000-0000-4000-8000-00000000000' || n)::uuid, 'b1200000-0000-4000-8000-000000000001', 'b1300000-0000-4000-8000-000000000001',
       'G' || n, 2, 'confirmed', now() + interval '10 minutes'
from generate_series(1, 5) n;

select results_eq(
  $$ select count(*)::int from pg_class where oid in ('public.checklist_item_checks'::regclass, 'public.floor_tables'::regclass) and relreplident = 'f' $$,
  $$ values (2) $$,
  'deletes on live lists carry the whole old row, so filtered streams see them');

create function pg_temp.assign(p_table int, p_res int, p_type text, p_from interval default '10 minutes') returns void language sql as $$
  select public.assign_tables_to_reservation('b1300000-0000-4000-8000-000000000001',
    array[('b1600000-0000-4000-8000-00000000000' || p_table)::uuid], ('b1700000-0000-4000-8000-00000000000' || p_res)::uuid,
    p_type, now() + p_from, now() + p_from + interval '90 minutes');
$$;
create function pg_temp.move(p_table int, p_res int) returns void language sql as $$
  select public.move_seated_reservation('b1300000-0000-4000-8000-000000000001',
    array[('b1600000-0000-4000-8000-00000000000' || p_table)::uuid], ('b1700000-0000-4000-8000-00000000000' || p_res)::uuid);
$$;
create function pg_temp.st(p_table int) returns text language sql as $$
  select status from public.floor_tables where id = ('b1600000-0000-4000-8000-00000000000' || p_table)::uuid;
$$;
grant execute on all functions in schema pg_temp to public;

-- ------------------------------------------------------------------ seating from the list
select pg_temp.act_as('b1100000-0000-4000-8000-000000000002');
select pg_temp.assign(1, 1, 'reserved');
update public.reservations set status = 'seated' where id = 'b1700000-0000-4000-8000-000000000001';
select is(pg_temp.st(1), 'seated', 'marking a booking seated seats its held table');
select throws_ok($$ select pg_temp.move(1, 1) $$, '23505', null, 'moving a party to the table it is at is refused');
select lives_ok($$ select pg_temp.move(2, 1) $$, 'a seated party can move');
select is(pg_temp.st(1) || ' ' || pg_temp.st(2), 'available seated', 'its old table is freed and the new one is seated');
select is((select count(*)::int from public.floor_table_assignments where reservation_id = 'b1700000-0000-4000-8000-000000000001' and released_at is null), 1,
  'one live assignment remains');

-- A walk-in is sitting at the held table.
select pg_temp.assign(4, 2, 'reserved', '45 minutes');
update public.reservations set status = 'seated' where id = 'b1700000-0000-4000-8000-000000000002';
select is((select hold_type from public.floor_table_assignments where reservation_id = 'b1700000-0000-4000-8000-000000000002' and released_at is null), 'reserved',
  'a table someone else is using is not taken over');
select lives_ok($$ select pg_temp.move(3, 2) $$, 'that party can be given a free table');
select is(pg_temp.st(4) || ' ' || pg_temp.st(3), 'seated seated', 'and the walk-in stays seated');

-- No table at all, and refusals.
select throws_ok($$ select pg_temp.move(5, 3) $$, '22023', 'only a seated party can be moved', 'only seated parties move');
update public.reservations set status = 'seated' where id = 'b1700000-0000-4000-8000-000000000003';
select throws_ok($$ select pg_temp.move(2, 3) $$, '22023', null, 'a party cannot be moved onto an occupied table');
select lives_ok($$ select pg_temp.move(5, 3) $$, 'a party seated without a table can be given one');
select lives_ok($$ select pg_temp.assign(1, 4, 'seated', '0 minutes') $$, 'seating from the floor still works');
select throws_ok($$ select pg_temp.assign(6, 4, 'seated', '0 minutes') $$, '23505', null, 'and a seated party is still not moved by a plain seat');
update public.reservations set status = 'completed' where id = 'b1700000-0000-4000-8000-000000000001';
select is(pg_temp.st(2), 'available', 'completing a moved party frees its table');

-- ------------------------------------------------------------------ deleting a booking
select pg_temp.assign(6, 5, 'reserved');
select is(pg_temp.st(6), 'reserved', 'the table is held');
select pg_temp.act_as('b1100000-0000-4000-8000-000000000001');
delete from public.reservations where id = 'b1700000-0000-4000-8000-000000000005';
select is(pg_temp.st(6), 'available', 'deleting the booking frees the table');
select is((select count(*)::int from public.floor_table_assignments where reservation_id is null and released_at is null), 0, 'no ownerless hold is left');

-- ------------------------------------------------------------------ private events
insert into public.crm_beos (id, venue_id, event_name, event_date, guest_count)
values ('b1800000-0000-4000-8000-000000000001', 'b1300000-0000-4000-8000-000000000001', 'Party', now() + interval '10 days', 20);
update public.crm_beos set status = 'confirmed' where id = 'b1800000-0000-4000-8000-000000000001';
insert into public.crm_beos (id, venue_id, event_name, event_date, guest_count, status)
values ('b1800000-0000-4000-8000-000000000002','b1300000-0000-4000-8000-000000000001',
  'Rescheduled', now() + interval '9 days', 2, 'confirmed');
select public.assign_tables_to_reservation(venue_id,
  array['b1600000-0000-4000-8000-000000000006']::uuid[], id, 'reserved',
  reservation_time, reservation_time + interval '4 hours')
from public.reservations where beo_id = 'b1800000-0000-4000-8000-000000000002';
update public.crm_beos set event_date = now() + interval '21 days' where id = 'b1800000-0000-4000-8000-000000000002';
select is((select starts_at from public.floor_table_assignments
  where table_id='b1600000-0000-4000-8000-000000000006' and released_at is null),
  now() + interval '21 days', 'a confirmed event moves its table hold');
update public.crm_beos set status = 'amended' where id = 'b1800000-0000-4000-8000-000000000002';
update public.crm_beos set event_date = now() + interval '22 days' where id = 'b1800000-0000-4000-8000-000000000002';
select is((select starts_at from public.floor_table_assignments
  where table_id='b1600000-0000-4000-8000-000000000006' and released_at is null),
  now() + interval '21 days', 'an amendment keeps the original tables until confirmation');
select throws_ok($$ insert into public.reservations (venue_id,guest_name,party_size,reservation_time)
  values ('b1300000-0000-4000-8000-000000000001','Blocked',2,now() + interval '22 days 2 hours') $$,
  '23505', null, 'the amended event protects its new window');
update public.crm_beos set status = 'confirmed' where id = 'b1800000-0000-4000-8000-000000000002';
select lives_ok($$ insert into public.reservations (venue_id,guest_name,party_size,reservation_time)
  values ('b1300000-0000-4000-8000-000000000001','Old slot',2,now() + interval '21 days') $$,
  'the previous time is free');
select throws_ok($$ update public.crm_beos set event_date = now() + interval '21 days'
  where id = 'b1800000-0000-4000-8000-000000000002' $$,
  '23505', null, 'a confirmed move cannot displace an existing reservation');
select is((select ends_at from public.floor_table_assignments
  where table_id='b1600000-0000-4000-8000-000000000006' and released_at is null),
  now() + interval '22 days 4 hours', 'a rejected move leaves the existing table hold intact');
select pg_temp.act_as('b1100000-0000-4000-8000-000000000002');
select throws_ok($$ update public.reservations set party_size = 3 where beo_id = 'b1800000-0000-4000-8000-000000000001' $$, '42501', null, 'staff cannot resize a private event');
select throws_ok($$ update public.reservations set reservation_time = now() + interval '20 days' where beo_id = 'b1800000-0000-4000-8000-000000000001' $$, '42501', null, 'or move it');
select throws_ok($$ update public.reservations set status = 'no_show' where beo_id = 'b1800000-0000-4000-8000-000000000001' $$, '42501', null, 'or mark it a no-show');
select lives_ok($$ update public.reservations set status = 'seated' where beo_id = 'b1800000-0000-4000-8000-000000000001' $$, 'but can seat it');
select throws_ok($$ update public.reservations set status = 'completed' where beo_id = 'b1800000-0000-4000-8000-000000000001' $$, '42501', null, 'and not complete it before it starts');
select pg_temp.act_as('b1100000-0000-4000-8000-000000000001');
select lives_ok($$ update public.reservations set status = 'completed' where beo_id = 'b1800000-0000-4000-8000-000000000001' $$, 'a manager can');
update public.crm_beos set guest_count = 25 where id = 'b1800000-0000-4000-8000-000000000001';
select results_eq($$ select status, party_size from public.reservations where beo_id = 'b1800000-0000-4000-8000-000000000001' $$, $$ values ('completed', 25) $$,
  'correcting the guest count does not reopen a finished event');

update public.crm_beos set event_name = 'Renamed party' where id = 'b1800000-0000-4000-8000-000000000001';
select is((select guest_name from public.reservations where beo_id = 'b1800000-0000-4000-8000-000000000001'), 'Renamed party', 'renaming an event renames its booking');

update public.crm_beos set status = 'amended', event_date = event_date + interval '1 day' where id = 'b1800000-0000-4000-8000-000000000001';
update public.crm_beos set status = 'confirmed' where id = 'b1800000-0000-4000-8000-000000000001';
update public.crm_beos set status = 'amended' where id = 'b1800000-0000-4000-8000-000000000001';
select throws_ok(
  $$ insert into public.reservations (venue_id, guest_name, party_size, reservation_time)
     select venue_id, 'Clash', 2, event_date from public.crm_beos where id = 'b1800000-0000-4000-8000-000000000001' $$,
  '23505', null, 'an amended event still holds the room');
update public.crm_beos set status = 'cancelled' where id = 'b1800000-0000-4000-8000-000000000001';
select is((select status from public.reservations where beo_id = 'b1800000-0000-4000-8000-000000000001'), 'cancelled', 'cancelling the event cancels its booking');
select throws_ok($$ update public.reservations set status = 'seated' where beo_id = 'b1800000-0000-4000-8000-000000000001' $$, '42501', null, 'nobody can seat a cancelled event');
select lives_ok($$ update public.crm_beos set status = 'confirmed' where id = 'b1800000-0000-4000-8000-000000000001' $$, 'a manager can confirm it again');
select is((select status from public.reservations where beo_id = 'b1800000-0000-4000-8000-000000000001'), 'confirmed', 'which brings the booking back');

-- ------------------------------------------------------------------ venue deletion still cascades
reset role;
select lives_ok($$ delete from public.venues where id = 'b1300000-0000-4000-8000-000000000001' $$, 'a venue with live bookings can be deleted');

select * from finish();
rollback;
