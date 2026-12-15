-- pgTAP for 20261216100000_floor_future_holds_brighthr_disconnect: later holds may go on a busy
-- table, clashing windows are still rejected, clearing a table keeps later holds, and the
-- BrightHR disconnect fence uses the database clock.

begin;
select plan(11);

insert into auth.users (id, email, email_confirmed_at) values
  ('c1000000-0000-4000-8000-0000000000a1', 'fh-mgr@example.com', now());

insert into public.organizations (id, name) values
  ('c2000000-0000-4000-8000-0000000000a1', 'Future Holds Org');

insert into public.venues (id, organization_id, name, timezone) values
  ('c3000000-0000-4000-8000-0000000000a1', 'c2000000-0000-4000-8000-0000000000a1', 'Future Holds Venue', 'America/Chicago'),
  ('c3000000-0000-4000-8000-0000000000a2', 'c2000000-0000-4000-8000-0000000000a1', 'Second Venue', 'America/Chicago');

insert into public.memberships (id, user_id, organization_id, venue_id, role) values
  ('c4000000-0000-4000-8000-0000000000a1', 'c1000000-0000-4000-8000-0000000000a1', 'c2000000-0000-4000-8000-0000000000a1', 'c3000000-0000-4000-8000-0000000000a1', 'venue_manager');

insert into public.floor_plans (id, organization_id, venue_id, name)
values ('c5000000-0000-4000-8000-0000000000a1', 'c2000000-0000-4000-8000-0000000000a1', 'c3000000-0000-4000-8000-0000000000a1', 'Main');

insert into public.floor_tables (id, organization_id, venue_id, floor_plan_id, label, capacity, status, is_reservable, x, y, width, height)
values
  ('c6000000-0000-4000-8000-000000000001', 'c2000000-0000-4000-8000-0000000000a1', 'c3000000-0000-4000-8000-0000000000a1', 'c5000000-0000-4000-8000-0000000000a1', 'T1', 4, 'seated', true, 0, 0, 1, 1),
  ('c6000000-0000-4000-8000-000000000002', 'c2000000-0000-4000-8000-0000000000a1', 'c3000000-0000-4000-8000-0000000000a1', 'c5000000-0000-4000-8000-0000000000a1', 'T2', 4, 'available', true, 2, 0, 1, 1),
  ('c6000000-0000-4000-8000-000000000003', 'c2000000-0000-4000-8000-0000000000a1', 'c3000000-0000-4000-8000-0000000000a1', 'c5000000-0000-4000-8000-0000000000a1', 'T3', 4, 'out_of_service', true, 4, 0, 1, 1);

insert into public.reservations (id, organization_id, venue_id, guest_name, party_size, status, reservation_time)
values
  ('c7000000-0000-4000-8000-000000000001', 'c2000000-0000-4000-8000-0000000000a1', 'c3000000-0000-4000-8000-0000000000a1', 'Nine PM', 2, 'confirmed', now() + interval '3 hours'),
  ('c7000000-0000-4000-8000-000000000002', 'c2000000-0000-4000-8000-0000000000a1', 'c3000000-0000-4000-8000-0000000000a1', 'Overlap', 2, 'confirmed', now() + interval '3 hours'),
  ('c7000000-0000-4000-8000-000000000003', 'c2000000-0000-4000-8000-0000000000a1', 'c3000000-0000-4000-8000-0000000000a1', 'Walk-in', 2, 'confirmed', now()),
  ('c7000000-0000-4000-8000-000000000004', 'c2000000-0000-4000-8000-0000000000a1', 'c3000000-0000-4000-8000-0000000000a1', 'Six PM', 2, 'confirmed', now()),
  ('c7000000-0000-4000-8000-000000000005', 'c2000000-0000-4000-8000-0000000000a1', 'c3000000-0000-4000-8000-0000000000a1', 'Later', 2, 'confirmed', now() + interval '3 hours');

set local role authenticated;
set local "request.jwt.claim.sub" to 'c1000000-0000-4000-8000-0000000000a1';

-- 1. A later booking can go on a table that is seated now.
select lives_ok(
  $$ select public.assign_tables_to_reservation(
       'c3000000-0000-4000-8000-0000000000a1',
       array['c6000000-0000-4000-8000-000000000001']::uuid[],
       'c7000000-0000-4000-8000-000000000001',
       'reserved', now() + interval '3 hours', now() + interval '270 minutes'
     ) $$,
  'a later booking can be assigned to a currently seated table'
);
select is(
  (select status from public.floor_tables where id = 'c6000000-0000-4000-8000-000000000001'),
  'seated',
  'assigning a later booking leaves the live seated status alone'
);

-- 2. The overlap trigger still rejects a clashing window on the same table.
select throws_ok(
  $$ select public.assign_tables_to_reservation(
       'c3000000-0000-4000-8000-0000000000a1',
       array['c6000000-0000-4000-8000-000000000001']::uuid[],
       'c7000000-0000-4000-8000-000000000002',
       'reserved', now() + interval '200 minutes', now() + interval '290 minutes'
     ) $$,
  '23P01',
  null,
  'a booking that overlaps an existing hold is rejected'
);

-- 3. Seating someone now still needs a free table.
select throws_ok(
  $$ select public.assign_tables_to_reservation(
       'c3000000-0000-4000-8000-0000000000a1',
       array['c6000000-0000-4000-8000-000000000001']::uuid[],
       'c7000000-0000-4000-8000-000000000003',
       'seated'
     ) $$,
  '22023',
  null,
  'seating a party on a seated table is rejected'
);

-- 4. Out-of-service tables never take a booking, even a later one.
select throws_ok(
  $$ select public.assign_tables_to_reservation(
       'c3000000-0000-4000-8000-0000000000a1',
       array['c6000000-0000-4000-8000-000000000003']::uuid[],
       'c7000000-0000-4000-8000-000000000005',
       'reserved', now() + interval '3 hours', now() + interval '270 minutes'
     ) $$,
  '22023',
  null,
  'a later booking cannot go on an out-of-service table'
);

-- 5. Two bookings at different times on one table: a hold now, then a later one.
select lives_ok(
  $$ select public.assign_tables_to_reservation(
       'c3000000-0000-4000-8000-0000000000a1',
       array['c6000000-0000-4000-8000-000000000002']::uuid[],
       'c7000000-0000-4000-8000-000000000004',
       'reserved', now(), now() + interval '90 minutes'
     ) $$,
  'a booking starting now goes on a free table'
);
select lives_ok(
  $$ select public.assign_tables_to_reservation(
       'c3000000-0000-4000-8000-0000000000a1',
       array['c6000000-0000-4000-8000-000000000002']::uuid[],
       'c7000000-0000-4000-8000-000000000005',
       'reserved', now() + interval '3 hours', now() + interval '270 minutes'
     ) $$,
  'a second, later booking goes on the same (now reserved) table'
);

-- 6. Clearing the table releases the booking that has started but keeps the later one.
select lives_ok(
  $$ select public.update_floor_table_status(
       'c3000000-0000-4000-8000-0000000000a1',
       'c6000000-0000-4000-8000-000000000002',
       'dirty'
     ) $$,
  'clearing a table with a later booking succeeds'
);
select ok(
  (select released_at is not null from public.floor_table_assignments
   where reservation_id = 'c7000000-0000-4000-8000-000000000004'),
  'clearing a table releases the booking that has started'
);
select ok(
  (select released_at is null from public.floor_table_assignments
   where reservation_id = 'c7000000-0000-4000-8000-000000000005'),
  'clearing a table keeps the later booking'
);
reset role;

-- 7. BrightHR disconnect fence: a live lease blocks, an expired one deletes.
insert into public.brighthr_connections (organization_id, venue_id, client_id, encrypted_client_secret, sync_lease_until)
values
  ('c2000000-0000-4000-8000-0000000000a1', 'c3000000-0000-4000-8000-0000000000a1', 'client-a', 'x.y', now() + interval '5 minutes'),
  ('c2000000-0000-4000-8000-0000000000a1', 'c3000000-0000-4000-8000-0000000000a2', 'client-b', 'x.y', now() - interval '1 minute');
select is(
  array[
    public.disconnect_brighthr_if_idle('c3000000-0000-4000-8000-0000000000a1'),
    public.disconnect_brighthr_if_idle('c3000000-0000-4000-8000-0000000000a2'),
    public.disconnect_brighthr_if_idle('c3000000-0000-4000-8000-0000000000a2')
  ],
  array['busy', 'deleted', 'none'],
  'disconnect_brighthr_if_idle: live lease is busy, expired lease deletes, then none'
);

select * from finish();
rollback;
