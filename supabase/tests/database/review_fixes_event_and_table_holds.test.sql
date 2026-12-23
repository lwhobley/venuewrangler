-- pgTAP for 20261226100000_review_fixes_event_and_table_holds.
begin;
select no_plan();

insert into auth.users (id, email, email_confirmed_at)
values ('c1100000-0000-4000-8000-000000000001', 'holds-manager@test.example', now());
insert into public.organizations (id, name) values ('c1200000-0000-4000-8000-000000000001', 'Holds Org');
insert into public.venues (id, organization_id, name, timezone) values
  ('c1300000-0000-4000-8000-000000000001', 'c1200000-0000-4000-8000-000000000001', 'Holds Venue', 'America/Chicago');
insert into public.memberships (user_id, organization_id, venue_id, role) values
  ('c1100000-0000-4000-8000-000000000001', 'c1200000-0000-4000-8000-000000000001', 'c1300000-0000-4000-8000-000000000001', 'venue_manager');
insert into public.floor_plans (id, organization_id, venue_id, name) values
  ('c1500000-0000-4000-8000-000000000001', 'c1200000-0000-4000-8000-000000000001', 'c1300000-0000-4000-8000-000000000001', 'Main');
insert into public.floor_tables (id, organization_id, venue_id, floor_plan_id, label, capacity)
select ('c1600000-0000-4000-8000-00000000000' || n)::uuid, 'c1200000-0000-4000-8000-000000000001',
       'c1300000-0000-4000-8000-000000000001', 'c1500000-0000-4000-8000-000000000001', 'T' || n, 30
from generate_series(1, 9) n;

create function pg_temp.t(n int) returns uuid language sql as $$ select ('c1600000-0000-4000-8000-00000000000' || n)::uuid $$;
create function pg_temp.r(n int) returns uuid language sql as $$ select ('c1700000-0000-4000-8000-00000000000' || n)::uuid $$;
create function pg_temp.st(n int) returns text language sql as $$ select status from public.floor_tables where id = pg_temp.t(n) $$;
create function pg_temp.book(n int, p_in interval) returns void language sql as $$
  insert into public.reservations (id, venue_id, guest_name, party_size, status, reservation_time, duration_minutes)
  values (pg_temp.r(n), 'c1300000-0000-4000-8000-000000000001', 'G' || n, 2, 'confirmed', now() + p_in, 90);
$$;
create function pg_temp.hold(p_tables int[], p_res uuid) returns void language sql as $$
  select public.assign_tables_to_reservation('c1300000-0000-4000-8000-000000000001',
    array(select pg_temp.t(n) from unnest(p_tables) n), r.id, 'reserved', r.reservation_time,
    r.reservation_time + make_interval(mins => r.duration_minutes))
  from public.reservations r where r.id = p_res;
$$;
-- Live holds of a booking, as table labels and hours from now.
create function pg_temp.holds(p_res uuid) returns text language sql as $$
  select coalesce(string_agg(t.label || '@' || round(extract(epoch from a.starts_at - now()) / 3600, 1)
    || '-' || round(extract(epoch from a.ends_at - now()) / 3600, 1), ' ' order by t.label), 'none')
  from public.floor_table_assignments a join public.floor_tables t on t.id = a.table_id
  where a.reservation_id = p_res and a.released_at is null;
$$;
create function pg_temp.event_booking(p_beo uuid) returns uuid language sql as $$
  select id from public.reservations where beo_id = p_beo $$;
grant execute on all functions in schema pg_temp to public;

select set_config('role', 'authenticated', true),
       set_config('request.jwt.claim.sub', 'c1100000-0000-4000-8000-000000000001', true);

-- ------------------------------------------------------------------ amended events
insert into public.crm_beos (id, venue_id, event_name, event_date, guest_count, status) values
  ('c1800000-0000-4000-8000-000000000001', 'c1300000-0000-4000-8000-000000000001', 'Gala', now() + interval '10 days', 20, 'confirmed');
update public.crm_beos set status = 'amended', event_date = now() + interval '15 days'
where id = 'c1800000-0000-4000-8000-000000000001';
select is((select reservation_time from public.reservations where beo_id = 'c1800000-0000-4000-8000-000000000001'),
  now() + interval '10 days', 'an amended event keeps its booking where it was');
select throws_ok($$ select pg_temp.book(1, '10 days 1 hour') $$, '23505', null, 'so nobody else can book that time');
select throws_ok($$ select pg_temp.book(1, '15 days') $$, '23505', null, 'or the proposed new time');
select throws_ok(
  $$ insert into public.crm_beos (venue_id, event_name, event_date, guest_count, status)
     values ('c1300000-0000-4000-8000-000000000001', 'Rival', now() + interval '10 days', 20, 'confirmed') $$,
  '23505', null, 'and another event cannot be confirmed over it');
select lives_ok($$ select pg_temp.book(1, '10 days 4 hours') $$, 'a booking right after it is fine');
select lives_ok($$ update public.crm_beos set status = 'confirmed' where id = 'c1800000-0000-4000-8000-000000000001' $$,
  'the event can be confirmed at its new date');
select lives_ok($$ select pg_temp.book(2, '10 days') $$, 'which frees the old time');
update public.crm_beos set status = 'cancelled' where id = 'c1800000-0000-4000-8000-000000000001';
select lives_ok($$ select pg_temp.book(3, '15 days') $$, 'and cancelling it frees the new one');
delete from public.reservations where id in (pg_temp.r(1), pg_temp.r(2), pg_temp.r(3));

-- ------------------------------------------------------------------ rescheduled holds
insert into public.crm_beos (id, venue_id, event_name, event_date, guest_count, status) values
  ('c1800000-0000-4000-8000-000000000002', 'c1300000-0000-4000-8000-000000000001', 'Wedding', now() + interval '48 hours', 50, 'confirmed');
select pg_temp.hold('{1,2}', pg_temp.event_booking('c1800000-0000-4000-8000-000000000002'));
update public.crm_beos set event_date = now() + interval '96 hours' where id = 'c1800000-0000-4000-8000-000000000002';
select is(pg_temp.holds(pg_temp.event_booking('c1800000-0000-4000-8000-000000000002')), 'T1@96.0-100.0 T2@96.0-100.0',
  'moving an event moves its tables');
select pg_temp.book(1, '48 hours');
select lives_ok($$ select pg_temp.hold('{1}', pg_temp.r(1)) $$, 'and its old time is free again');

update public.reservations set duration_minutes = 120 where id = pg_temp.r(1);
select is(pg_temp.holds(pg_temp.r(1)), 'T1@48.0-50.0', 'a longer booking holds its table longer');
update public.reservations set guest_name = 'Renamed' where id = pg_temp.r(1);
select is((select count(*)::int from public.floor_table_assignments where reservation_id = pg_temp.r(1)), 2,
  'other edits leave the hold alone');

-- One of two tables is taken at the new time.
select pg_temp.book(2, '24 hours');
select pg_temp.hold('{1,3}', pg_temp.r(2));
update public.reservations set reservation_time = now() + interval '49 hours' where id = pg_temp.r(2);
select is(pg_temp.holds(pg_temp.r(2)), 'none', 'if a table is taken at the new time, the booking needs new tables');
select is(pg_temp.holds(pg_temp.r(1)), 'T1@48.0-50.0', 'and the other booking keeps its table');

-- Table status follows the hold.
select pg_temp.book(3, '15 minutes');
select pg_temp.hold('{4}', pg_temp.r(3));
select is(pg_temp.st(4), 'reserved', 'a table held for a booking that is due is reserved');
update public.reservations set reservation_time = now() + interval '5 hours' where id = pg_temp.r(3);
select is(pg_temp.st(4) || ' ' || pg_temp.holds(pg_temp.r(3)), 'available T4@5.0-6.5', 'and free again when the booking moves later');
update public.reservations set reservation_time = now() + interval '12 minutes' where id = pg_temp.r(3);
select is(pg_temp.st(4) || ' ' || pg_temp.holds(pg_temp.r(3)), 'reserved T4@0.2-1.7', 'and reserved when it moves back');
update public.reservations set reservation_time = now() + interval '5 hours' where id = pg_temp.r(3);
update public.floor_tables set status = 'seated' where id = pg_temp.t(4);
update public.reservations set reservation_time = now() + interval '12 minutes' where id = pg_temp.r(3);
select is(pg_temp.st(4) || ' ' || pg_temp.holds(pg_temp.r(3)), 'seated none', 'a booking brought forward does not claim a table in use');

-- ------------------------------------------------------------------ merged tables
select pg_temp.book(5, '40 minutes'), pg_temp.book(6, '60 minutes');
select pg_temp.hold('{5}', pg_temp.r(5)), pg_temp.hold('{6}', pg_temp.r(6));
select throws_ok($$ select public.merge_floor_tables('c1300000-0000-4000-8000-000000000001', array[pg_temp.t(5), pg_temp.t(6)], 4) $$,
  '23P01', null, 'tables held for different parties at the same time cannot be merged');
-- Tables merged before that was refused can still be in this state.
reset role;
update public.floor_tables set merge_group_id = 'c1900000-0000-4000-8000-000000000001' where id in (pg_temp.t(5), pg_temp.t(6));
set local role authenticated;
update public.reservations set status = 'seated' where id = pg_temp.r(5);
select is(pg_temp.st(5) || ' ' || pg_temp.st(6), 'available available',
  'seating one party does not take a merged table held for another');
select is(pg_temp.holds(pg_temp.r(6)), 'T6@1.0-2.5', 'whose hold is untouched');
select lives_ok($$ select public.move_seated_reservation('c1300000-0000-4000-8000-000000000001', array[pg_temp.t(7)], pg_temp.r(5)) $$,
  'the seated party can be given another table');

select pg_temp.book(8, '40 minutes');
select pg_temp.hold('{8}', pg_temp.r(8));
select public.merge_floor_tables('c1300000-0000-4000-8000-000000000001', array[pg_temp.t(8), pg_temp.t(9)], 4);
update public.reservations set status = 'seated' where id = pg_temp.r(8);
select is(pg_temp.st(8) || ' ' || pg_temp.st(9), 'seated seated', 'a merged group nobody else holds is seated whole');

select * from finish();
rollback;
