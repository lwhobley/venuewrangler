-- pgTAP for 20261225110000_review_fixes_people_and_time.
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

-- ------------------------------------------------------------------ deleting a shift
select pg_temp.act_as('a1100000-0000-4000-8000-000000000003');
insert into public.staff_requests (id, venue_id, kind, requested_shift_id, title) values
  ('a1600000-0000-4000-8000-000000000001', 'a1300000-0000-4000-8000-000000000001', 'drop_shift', 'a1500000-0000-4000-8000-000000000001', 'Pending drop'),
  ('a1600000-0000-4000-8000-000000000002', 'a1300000-0000-4000-8000-000000000001', 'drop_shift', 'a1500000-0000-4000-8000-000000000002', 'Denied drop');
select pg_temp.act_as('a1100000-0000-4000-8000-000000000002');
select throws_ok(
  $$ update public.staff_requests set requested_shift_id = null where id = 'a1600000-0000-4000-8000-000000000001' $$,
  '42501', null, 'a manager still cannot unlink a shift that exists');
update public.staff_requests set status = 'denied' where id = 'a1600000-0000-4000-8000-000000000002';
select lives_ok($$ select public.remove_or_cancel_shift('a1500000-0000-4000-8000-000000000001') $$,
  'a shift with a pending request can be deleted');
select lives_ok($$ select public.remove_or_cancel_shift('a1500000-0000-4000-8000-000000000002') $$,
  'a shift with a denied request can be deleted');
select results_eq(
  $$ select status, requested_shift_id is null from public.staff_requests where venue_id = 'a1300000-0000-4000-8000-000000000001' order by title $$,
  $$ values ('denied', true), ('cancelled', true) $$,
  'the pending request is closed, the reviewed one keeps its answer, and both lose the link');

select pg_temp.act_as('a1100000-0000-4000-8000-000000000003');
insert into public.time_entries (id, venue_id, shift_id, clock_in_lat, clock_in_lng, clock_in_accuracy_m, breaks)
values ('a1700000-0000-4000-8000-000000000001', 'a1300000-0000-4000-8000-000000000001', 'a1500000-0000-4000-8000-000000000003', 1, 1, 5, '{"a":1}');
select is((select breaks from public.time_entries where id = 'a1700000-0000-4000-8000-000000000001'),
  '[]'::jsonb, 'a punch starts with no breaks, whatever the client sent');
select throws_ok(
  $$ update public.time_entries set shift_id = null where id = 'a1700000-0000-4000-8000-000000000001' $$,
  '42501', null, 'staff still cannot unlink a shift that exists');
select throws_ok(
  $$ update public.time_entries set breaks = '[{"type":5}]' where id = 'a1700000-0000-4000-8000-000000000001' $$,
  '23514', null, 'a malformed break is refused');
select lives_ok(
  $$ update public.time_entries set breaks = '[{"type":"unpaid","start_at":"2026-01-01T00:00:00Z"}]' where id = 'a1700000-0000-4000-8000-000000000001' $$,
  'a well-formed break can be started');
select pg_temp.act_as('a1100000-0000-4000-8000-000000000002');
select throws_ok(
  $$ select public.correct_time_entry('a1700000-0000-4000-8000-000000000001', null, '[{"type":5}]') $$,
  '23514', null, 'a manager correction cannot store malformed breaks either');
select lives_ok($$ select public.remove_or_cancel_shift('a1500000-0000-4000-8000-000000000003') $$,
  'a shift with a linked punch can be deleted');
select ok((select shift_id is null and is_open from public.time_entries where id = 'a1700000-0000-4000-8000-000000000001'),
  'the punch stays open and loses only the link');

-- ------------------------------------------------------------------ swaps
select pg_temp.act_as('a1100000-0000-4000-8000-000000000003');
insert into public.shift_swaps (id, shift_id) values ('a1800000-0000-4000-8000-000000000001', 'a1500000-0000-4000-8000-000000000004');
insert into public.shift_swaps (id, shift_id) values ('a1800000-0000-4000-8000-000000000002', 'a1500000-0000-4000-8000-000000000005');
select pg_temp.act_as('a1100000-0000-4000-8000-000000000002');
update public.shifts set staff_id = 'a1100000-0000-4000-8000-000000000004' where id = 'a1500000-0000-4000-8000-000000000004';
select is((select status from public.shift_swaps where id = 'a1800000-0000-4000-8000-000000000001'), 'cancelled',
  'reassigning a shift closes its old swap');
select pg_temp.act_as('a1100000-0000-4000-8000-000000000004');
select lives_ok($$ insert into public.shift_swaps (shift_id) values ('a1500000-0000-4000-8000-000000000004') $$,
  'the new holder can offer the shift');
update public.shift_swaps set status = 'claimed', accepted_by = 'a1100000-0000-4000-8000-000000000004'
 where id = 'a1800000-0000-4000-8000-000000000002';
select pg_temp.act_as('a1100000-0000-4000-8000-000000000002');
update public.shift_swaps set status = 'accepted' where id = 'a1800000-0000-4000-8000-000000000002';
select results_eq(
  $$ select w.status, s.staff_id from public.shift_swaps w join public.shifts s on s.id = w.shift_id where w.id = 'a1800000-0000-4000-8000-000000000002' $$,
  $$ values ('accepted', 'a1100000-0000-4000-8000-000000000004'::uuid) $$,
  'approving a swap still hands over the shift and stays approved');
reset role;
select set_config('request.jwt.claim.sub', '', true);
select lives_ok($$ update public.shifts set staff_id = 'a1100000-0000-4000-8000-000000000003' where id = 'a1500000-0000-4000-8000-000000000004' $$,
  'a server-side reassignment (no signed-in user) also works');

-- ------------------------------------------------------------------ PIN of a removed manager
select pg_temp.act_as('a1100000-0000-4000-8000-000000000006');
select public.reset_staff_login_pin('a1300000-0000-4000-8000-000000000001', 'a1100000-0000-4000-8000-000000000004') as pin_by_manager \gset
select pg_temp.act_as('a1100000-0000-4000-8000-000000000001');
select public.reset_staff_login_pin('a1300000-0000-4000-8000-000000000001', 'a1100000-0000-4000-8000-000000000005') as pin_by_owner \gset
reset role;
select is((select outcome from public.verify_staff_login_pin('pt4@example.com', :'pin_by_manager')), 'ok', 'the PIN works while its issuer manages the venue');
select pg_temp.act_as('a1100000-0000-4000-8000-000000000001');
select public.remove_member('a1400000-0000-4000-8000-000000000006');
reset role;
select is((select outcome from public.verify_staff_login_pin('pt4@example.com', :'pin_by_manager')), 'invalid_credentials', 'it stops working when its issuer is removed');
select is((select outcome from public.verify_staff_login_pin('pt5@example.com', :'pin_by_owner')), 'ok', 'PINs issued by others are untouched');

-- ------------------------------------------------------------------ removing a clocked-in member
insert into public.employee_hr_profiles (venue_id, user_id, legal_name, hourly_rate_cents)
values ('a1300000-0000-4000-8000-000000000001', 'a1100000-0000-4000-8000-000000000003', 'Ann Legal', 2000);
select pg_temp.act_as('a1100000-0000-4000-8000-000000000001');
select public.remove_member('a1400000-0000-4000-8000-000000000003');
select ok((select not is_open and clock_out_at is not null and breaks -> -1 ->> 'end_at' is not null
           from public.time_entries where id = 'a1700000-0000-4000-8000-000000000001'),
  'removing a clocked-in member closes the punch and its open break');
select is((select hourly_rate_cents from public.employee_hr_profiles where user_id = 'a1100000-0000-4000-8000-000000000003'), 2000,
  'the owner can still read the pay rate of someone who left');
update public.employee_hr_profiles set hourly_rate_cents = 1 where user_id = 'a1100000-0000-4000-8000-000000000003';
select is((select hourly_rate_cents from public.employee_hr_profiles where user_id = 'a1100000-0000-4000-8000-000000000003'), 2000,
  'but cannot change it');
select pg_temp.act_as('a1100000-0000-4000-8000-000000000004');
select is((select count(*)::int from public.employee_hr_profiles where user_id = 'a1100000-0000-4000-8000-000000000003'), 0, 'staff cannot read it');
select pg_temp.act_as('a1100000-0000-4000-8000-000000000003');
select lives_ok(
  $$ insert into public.time_entries (venue_id, clock_in_lat, clock_in_lng, clock_in_accuracy_m) values ('a1300000-0000-4000-8000-000000000002', 2, 2, 5) $$,
  'they can clock in at their other job');

-- ------------------------------------------------------------------ invites
reset role;
insert into public.invites (id, organization_id, venue_id, email, role, invited_by, expires_at)
values ('a1900000-0000-4000-8000-000000000001', 'a1200000-0000-4000-8000-000000000001', 'a1300000-0000-4000-8000-000000000001', 'new@example.com', 'staff', 'a1100000-0000-4000-8000-000000000002', now() + interval '10 days');
alter table public.invites disable trigger user;
update public.invites set expires_at = now() + interval '5 minutes' where id = 'a1900000-0000-4000-8000-000000000001';
alter table public.invites enable trigger user;
select pg_temp.act_as('a1100000-0000-4000-8000-000000000002');
select ok((select expires_at >= now() + interval '14 days' and id = 'a1900000-0000-4000-8000-000000000001'
           from public.prepare_staff_invite('a1300000-0000-4000-8000-000000000001', 'new@example.com', 'staff')),
  'inviting again restarts the 14 days on the same invitation');

-- ------------------------------------------------------------------ ownership and deletion
select pg_temp.act_as('a1100000-0000-4000-8000-000000000001');
select public.transfer_ownership('a1200000-0000-4000-8000-000000000001', 'a1100000-0000-4000-8000-000000000005');
select is((select count(*)::int from public.memberships where user_id = 'a1100000-0000-4000-8000-000000000005' and venue_id is null), 1, 'ownership is transferred');
reset role;
select throws_ok(
  $$ insert into public.memberships (user_id, organization_id, venue_id, role) values ('a1100000-0000-4000-8000-000000000005', 'a1200000-0000-4000-8000-000000000001', null, 'organization_owner') $$,
  '23505', null, 'nobody can hold two organization-level roles');
insert into public.account_deletion_jobs (user_id, status) values ('a1100000-0000-4000-8000-000000000004', 'failed');
select pg_temp.act_as('a1100000-0000-4000-8000-000000000001');
select throws_ok(
  $$ select public.transfer_ownership('a1200000-0000-4000-8000-000000000001', 'a1100000-0000-4000-8000-000000000004') $$,
  'P0001', 'target_not_a_member', 'ownership cannot go to an account that is being deleted');
select pg_temp.act_as('a1100000-0000-4000-8000-000000000004');
select throws_ok($$ select public.create_workspace('X', 'Y', 'UTC') $$, '42501', null,
  'an account whose deletion is being retried cannot create a workspace');

reset role;
select * from finish();
rollback;
