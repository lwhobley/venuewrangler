-- pgTAP for 20261216110000_floor_later_hold_lead_time: a hold only counts as "later" with at
-- least 30 minutes' lead, and a later booking leaves a free table free.

begin;
select plan(5);

insert into auth.users (id, email, email_confirmed_at) values
  ('d1000000-0000-4000-8000-0000000000a1', 'lead-mgr@example.com', now());

insert into public.organizations (id, name) values
  ('d2000000-0000-4000-8000-0000000000a1', 'Lead Time Org');

insert into public.venues (id, organization_id, name, timezone) values
  ('d3000000-0000-4000-8000-0000000000a1', 'd2000000-0000-4000-8000-0000000000a1', 'Lead Time Venue', 'America/Chicago');

insert into public.memberships (id, user_id, organization_id, venue_id, role) values
  ('d4000000-0000-4000-8000-0000000000a1', 'd1000000-0000-4000-8000-0000000000a1', 'd2000000-0000-4000-8000-0000000000a1', 'd3000000-0000-4000-8000-0000000000a1', 'venue_manager');

insert into public.floor_plans (id, organization_id, venue_id, name)
values ('d5000000-0000-4000-8000-0000000000a1', 'd2000000-0000-4000-8000-0000000000a1', 'd3000000-0000-4000-8000-0000000000a1', 'Main');

insert into public.floor_tables (id, organization_id, venue_id, floor_plan_id, label, capacity, status, is_reservable, x, y, width, height)
values
  ('d6000000-0000-4000-8000-000000000001', 'd2000000-0000-4000-8000-0000000000a1', 'd3000000-0000-4000-8000-0000000000a1', 'd5000000-0000-4000-8000-0000000000a1', 'T1', 4, 'seated', true, 0, 0, 1, 1),
  ('d6000000-0000-4000-8000-000000000002', 'd2000000-0000-4000-8000-0000000000a1', 'd3000000-0000-4000-8000-0000000000a1', 'd5000000-0000-4000-8000-0000000000a1', 'T2', 4, 'available', true, 2, 0, 1, 1),
  ('d6000000-0000-4000-8000-000000000003', 'd2000000-0000-4000-8000-0000000000a1', 'd3000000-0000-4000-8000-0000000000a1', 'd5000000-0000-4000-8000-0000000000a1', 'T3', 4, 'available', true, 4, 0, 1, 1);

insert into public.reservations (id, organization_id, venue_id, guest_name, party_size, status, reservation_time)
values
  ('d7000000-0000-4000-8000-000000000001', 'd2000000-0000-4000-8000-0000000000a1', 'd3000000-0000-4000-8000-0000000000a1', 'Sneaky', 2, 'confirmed', now()),
  ('d7000000-0000-4000-8000-000000000002', 'd2000000-0000-4000-8000-0000000000a1', 'd3000000-0000-4000-8000-0000000000a1', 'Nine PM', 2, 'confirmed', now() + interval '4 hours'),
  ('d7000000-0000-4000-8000-000000000003', 'd2000000-0000-4000-8000-0000000000a1', 'd3000000-0000-4000-8000-0000000000a1', 'Soon', 2, 'confirmed', now() + interval '10 minutes');

set local role authenticated;
set local "request.jwt.claim.sub" to 'd1000000-0000-4000-8000-0000000000a1';

-- 1. A hold timed a second ahead is not "later": it cannot go on a seated table.
select throws_ok(
  $$ select public.assign_tables_to_reservation(
       'd3000000-0000-4000-8000-0000000000a1',
       array['d6000000-0000-4000-8000-000000000001']::uuid[],
       'd7000000-0000-4000-8000-000000000001',
       'reserved', now() + interval '1 second', now() + interval '91 minutes'
     ) $$,
  '22023',
  null,
  'a hold starting within the lead time cannot go on a seated table'
);

-- 2. A later booking on a free table succeeds and leaves the table free.
select lives_ok(
  $$ select public.assign_tables_to_reservation(
       'd3000000-0000-4000-8000-0000000000a1',
       array['d6000000-0000-4000-8000-000000000002']::uuid[],
       'd7000000-0000-4000-8000-000000000002',
       'reserved', now() + interval '4 hours', now() + interval '330 minutes'
     ) $$,
  'a later booking goes on a free table'
);
select is(
  (select status from public.floor_tables where id = 'd6000000-0000-4000-8000-000000000002'),
  'available',
  'a later booking leaves the table available until its hold is near'
);

-- 3. A hold starting within the lead time still marks a free table reserved.
select lives_ok(
  $$ select public.assign_tables_to_reservation(
       'd3000000-0000-4000-8000-0000000000a1',
       array['d6000000-0000-4000-8000-000000000003']::uuid[],
       'd7000000-0000-4000-8000-000000000003',
       'reserved', now() + interval '10 minutes', now() + interval '100 minutes'
     ) $$,
  'a booking starting soon goes on a free table'
);
select is(
  (select status from public.floor_tables where id = 'd6000000-0000-4000-8000-000000000003'),
  'reserved',
  'a booking starting soon marks the table reserved'
);
reset role;

select * from finish();
rollback;
