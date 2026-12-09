-- pgTAP tests for supabase/migrations/20261209200000_staff_login_pins.sql
begin;
select plan(12);

insert into auth.users (id, email, email_confirmed_at) values
  ('00000000-0000-0000-0000-0000000000f1', 'owner-a@example.com', now()),
  ('00000000-0000-0000-0000-0000000000f2', 'manager-a@example.com', now()),
  ('00000000-0000-0000-0000-0000000000f3', 'staff-a@example.com', now()),
  ('00000000-0000-0000-0000-0000000000f4', 'manager-b@example.com', now());

insert into public.organizations (id, name) values
  ('10000000-0000-0000-0000-0000000000f1', 'Org A'),
  ('10000000-0000-0000-0000-0000000000f2', 'Org B');

insert into public.venues (id, organization_id, name) values
  ('20000000-0000-0000-0000-0000000000f1', '10000000-0000-0000-0000-0000000000f1', 'Venue A'),
  ('20000000-0000-0000-0000-0000000000f2', '10000000-0000-0000-0000-0000000000f2', 'Venue B');

insert into public.memberships (user_id, organization_id, venue_id, role) values
  ('00000000-0000-0000-0000-0000000000f1', '10000000-0000-0000-0000-0000000000f1', null, 'organization_owner'),
  ('00000000-0000-0000-0000-0000000000f2', '10000000-0000-0000-0000-0000000000f1', '20000000-0000-0000-0000-0000000000f1', 'venue_manager'),
  ('00000000-0000-0000-0000-0000000000f3', '10000000-0000-0000-0000-0000000000f1', '20000000-0000-0000-0000-0000000000f1', 'staff'),
  ('00000000-0000-0000-0000-0000000000f4', '10000000-0000-0000-0000-0000000000f2', '20000000-0000-0000-0000-0000000000f2', 'venue_manager');

-- 1. Trigger auto-assigned PINs to staff and venue_manager, NOT organization_owner.
select is(
  (select count(*)::int from public.staff_login_pins where user_id = '00000000-0000-0000-0000-0000000000f1'),
  0,
  'organization_owner is NOT auto-assigned a login PIN'
);

select is(
  (select count(*)::int from public.staff_login_pins where user_id = '00000000-0000-0000-0000-0000000000f2'),
  1,
  'venue_manager is auto-assigned a login PIN'
);

select is(
  (select count(*)::int from public.staff_login_pins where user_id = '00000000-0000-0000-0000-0000000000f3'),
  1,
  'staff member is auto-assigned a login PIN'
);

-- 2. Direct table access is denied to authenticated role.
set local role authenticated;
set local "request.jwt.claim.sub" to '00000000-0000-0000-0000-0000000000f3';

select throws_ok(
  $$ select * from public.staff_login_pins $$,
  '42501', null,
  'authenticated clients cannot read staff_login_pins directly'
);

-- 3. Staff cannot reset another user's PIN; manager can reset staff PIN.
select throws_ok(
  $$ select public.reset_staff_login_pin('20000000-0000-0000-0000-0000000000f1', '00000000-0000-0000-0000-0000000000f3') $$,
  '42501', 'forbidden',
  'staff cannot call reset_staff_login_pin'
);

set local "request.jwt.claim.sub" to '00000000-0000-0000-0000-0000000000f2';

select throws_ok(
  $$ select public.reset_staff_login_pin('20000000-0000-0000-0000-0000000000f1', '00000000-0000-0000-0000-0000000000f1') $$,
  '42501', null,
  'cannot issue a login PIN to an organization_owner'
);

select ok(
  public.reset_staff_login_pin('20000000-0000-0000-0000-0000000000f1', '00000000-0000-0000-0000-0000000000f3') ~ '^[0-9]{4}$',
  'venue manager can reset a staff member PIN and receives a 4-digit PIN'
);

-- Cross-tenant manager is refused.
set local "request.jwt.claim.sub" to '00000000-0000-0000-0000-0000000000f4';
select throws_ok(
  $$ select public.reset_staff_login_pin('20000000-0000-0000-0000-0000000000f1', '00000000-0000-0000-0000-0000000000f3') $$,
  '42501', 'forbidden',
  'cross-tenant manager cannot reset another org staff PIN'
);

-- 4. Service-role verification: set a known PIN, test match, mismatch, and 5-attempt lockout.
reset role;
update public.staff_login_pins
   set pin_hash = extensions.crypt('4829', extensions.gen_salt('bf', 8)),
       failed_attempts = 0,
       locked_until = null
 where user_id = '00000000-0000-0000-0000-0000000000f3';

set local role service_role;

select is(
  (select outcome from public.verify_staff_login_pin('staff-a@example.com', '4829')),
  'ok',
  'verify_staff_login_pin succeeds with matching email and 4-digit PIN'
);

select is(
  (select outcome from public.verify_staff_login_pin('owner-a@example.com', '4829')),
  'invalid_credentials',
  'verify_staff_login_pin rejects organization_owner'
);

select is(
  (select outcome from public.verify_staff_login_pin('staff-a@example.com', '9999')),
  'invalid_credentials',
  'verify_staff_login_pin rejects wrong PIN'
);

-- Trigger 4 more failures (total 5) to lock the PIN.
select outcome from public.verify_staff_login_pin('staff-a@example.com', '9999');
select outcome from public.verify_staff_login_pin('staff-a@example.com', '9999');
select outcome from public.verify_staff_login_pin('staff-a@example.com', '9999');
select is(
  (select outcome from public.verify_staff_login_pin('staff-a@example.com', '9999')),
  'locked',
  '5th consecutive wrong PIN locks the account for 15 minutes'
);

reset role;
select * from finish();
rollback;
