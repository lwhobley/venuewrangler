-- pgTAP: a punch can only be attached to the puncher's own shift (20261204120000).
-- Fixture: venue A1 with manager ...004, staff ...005 and staff ...008, org B venue B1.

begin;
select plan(5);

insert into auth.users (id, email) values
  ('00000000-0000-0000-0000-000000000004', 'manager@example.com'),
  ('00000000-0000-0000-0000-000000000005', 'staff-1@example.com'),
  ('00000000-0000-0000-0000-000000000008', 'staff-2@example.com');

insert into public.organizations (id, name) values
  ('10000000-0000-0000-0000-00000000000a', 'Org A'),
  ('10000000-0000-0000-0000-00000000000b', 'Org B');

insert into public.venues (id, organization_id, name, latitude, longitude, geofence_radius_m) values
  ('20000000-0000-0000-0000-0000000000a1', '10000000-0000-0000-0000-00000000000a', 'Venue A1', 29.7604, -95.3698, 100),
  ('20000000-0000-0000-0000-0000000000b1', '10000000-0000-0000-0000-00000000000b', 'Venue B1', 29.7604, -95.3698, 100);

insert into public.memberships (user_id, organization_id, venue_id, role) values
  ('00000000-0000-0000-0000-000000000004', '10000000-0000-0000-0000-00000000000a', '20000000-0000-0000-0000-0000000000a1', 'venue_manager'),
  ('00000000-0000-0000-0000-000000000005', '10000000-0000-0000-0000-00000000000a', '20000000-0000-0000-0000-0000000000a1', 'staff'),
  ('00000000-0000-0000-0000-000000000008', '10000000-0000-0000-0000-00000000000a', '20000000-0000-0000-0000-0000000000a1', 'staff');

insert into public.shifts (id, venue_id, start_time, end_time, staff_id) values
  -- staff 1's shift
  ('30000000-0000-0000-0000-000000000001', '20000000-0000-0000-0000-0000000000a1',
   now(), now() + interval '4 hours', '00000000-0000-0000-0000-000000000005'),
  -- staff 2's shift
  ('30000000-0000-0000-0000-000000000002', '20000000-0000-0000-0000-0000000000a1',
   now(), now() + interval '4 hours', '00000000-0000-0000-0000-000000000008');

-- Staff 1 cannot clock in against staff 2's shift.
set local role authenticated;
set local "request.jwt.claim.sub" to '00000000-0000-0000-0000-000000000005';

select throws_ok(
  $$ insert into public.time_entries (venue_id, shift_id, clock_in_lat, clock_in_lng, clock_in_accuracy_m)
     values ('20000000-0000-0000-0000-0000000000a1', '30000000-0000-0000-0000-000000000002',
             29.7604, -95.3698, 15.0) $$,
  '23503',
  'shift must be your own shift at this venue',
  'staff cannot attach a punch to a coworker''s shift'
);

-- An unknown shift gets the same answer.
select throws_ok(
  $$ insert into public.time_entries (venue_id, shift_id, clock_in_lat, clock_in_lng, clock_in_accuracy_m)
     values ('20000000-0000-0000-0000-0000000000a1', '30000000-0000-0000-0000-0000000000ff',
             29.7604, -95.3698, 15.0) $$,
  '23503',
  'shift must be your own shift at this venue',
  'an unknown shift is refused the same way'
);

-- Staff 1 can clock in against their own shift.
select lives_ok(
  $$ insert into public.time_entries (venue_id, shift_id, clock_in_lat, clock_in_lng, clock_in_accuracy_m)
     values ('20000000-0000-0000-0000-0000000000a1', '30000000-0000-0000-0000-000000000001',
             29.7604, -95.3698, 15.0) $$,
  'staff can attach a punch to their own shift'
);

-- The attested path goes through the same trigger.
reset role;
select throws_ok(
  $$ select public.record_attested_punch(
       '00000000-0000-0000-0000-000000000008', '20000000-0000-0000-0000-0000000000a1', 'in',
       29.7604, -95.3698, 15.0, false, true, '30000000-0000-0000-0000-000000000001') $$,
  '23503',
  'shift must be your own shift at this venue',
  'record_attested_punch refuses a coworker''s shift'
);

-- A manager recording a punch for staff 2 may still name staff 2's shift.
set local role authenticated;
set local "request.jwt.claim.sub" to '00000000-0000-0000-0000-000000000004';

select lives_ok(
  $$ insert into public.time_entries (venue_id, user_id, shift_id, clock_in_lat, clock_in_lng, clock_in_accuracy_m)
     values ('20000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-000000000008',
             '30000000-0000-0000-0000-000000000002', 29.7604, -95.3698, 15.0) $$,
  'a manager can record a punch on a staff member''s shift'
);

select * from finish();
rollback;
