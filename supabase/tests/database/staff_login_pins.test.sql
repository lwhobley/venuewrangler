-- pgTAP tests for supabase/migrations/20261209200000_staff_login_pins.sql
-- Org A: owner f1 (org-wide), venue managers f2 and f5, staff f3 and f7, and admin f6 who is
-- organization_admin org-wide AND staff at the venue. Org B: venue manager f4.
begin;
select plan(26);

insert into auth.users (id, email, email_confirmed_at) values
  ('00000000-0000-0000-0000-0000000000f1', 'owner-a@example.com', now()),
  ('00000000-0000-0000-0000-0000000000f2', 'manager-a@example.com', now()),
  ('00000000-0000-0000-0000-0000000000f3', 'staff-a@example.com', now()),
  ('00000000-0000-0000-0000-0000000000f4', 'manager-b@example.com', now()),
  ('00000000-0000-0000-0000-0000000000f5', 'manager-a2@example.com', now()),
  ('00000000-0000-0000-0000-0000000000f6', 'admin-a@example.com', now()),
  ('00000000-0000-0000-0000-0000000000f7', 'staff-a2@example.com', now());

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
  ('00000000-0000-0000-0000-0000000000f4', '10000000-0000-0000-0000-0000000000f2', '20000000-0000-0000-0000-0000000000f2', 'venue_manager'),
  ('00000000-0000-0000-0000-0000000000f5', '10000000-0000-0000-0000-0000000000f1', '20000000-0000-0000-0000-0000000000f1', 'venue_manager'),
  ('00000000-0000-0000-0000-0000000000f6', '10000000-0000-0000-0000-0000000000f1', null, 'organization_admin'),
  ('00000000-0000-0000-0000-0000000000f6', '10000000-0000-0000-0000-0000000000f1', '20000000-0000-0000-0000-0000000000f1', 'staff'),
  ('00000000-0000-0000-0000-0000000000f7', '10000000-0000-0000-0000-0000000000f1', '20000000-0000-0000-0000-0000000000f1', 'staff');

-- 1. Nothing is assigned silently.
select is(
  (select count(*)::int from public.staff_login_pins),
  0,
  'adding memberships never creates a PIN nobody knows'
);

-- 2. Direct table access is denied to clients.
set local role authenticated;
set local "request.jwt.claim.sub" to '00000000-0000-0000-0000-0000000000f3';
select throws_ok(
  $$ select * from public.staff_login_pins $$,
  '42501', null,
  'authenticated clients cannot read staff_login_pins directly'
);
select throws_ok(
  $$ select * from public.staff_login_pin_guard $$,
  '42501', null,
  'authenticated clients cannot read the PIN guard table'
);

-- 3. Who may issue PINs to whom.
select throws_ok(
  $$ select public.reset_staff_login_pin('20000000-0000-0000-0000-0000000000f1', '00000000-0000-0000-0000-0000000000f7') $$,
  '42501', 'forbidden',
  'staff cannot issue PINs'
);

set local "request.jwt.claim.sub" to '00000000-0000-0000-0000-0000000000f2';
select ok(
  public.reset_staff_login_pin('20000000-0000-0000-0000-0000000000f1', '00000000-0000-0000-0000-0000000000f3') ~ '^[0-9]{4}$',
  'a venue manager can issue a staff member a 4-digit PIN'
);
select throws_ok(
  $$ select public.reset_staff_login_pin('20000000-0000-0000-0000-0000000000f1', '00000000-0000-0000-0000-0000000000f5') $$,
  '42501', 'manager_pin_forbidden',
  'a venue manager cannot issue or reset a peer manager''s PIN'
);
select throws_ok(
  $$ select public.reset_staff_login_pin('20000000-0000-0000-0000-0000000000f1', '00000000-0000-0000-0000-0000000000f6') $$,
  '42501', 'owner_pin_forbidden',
  'an organization admin never gets a PIN, even with a staff membership'
);
select throws_ok(
  $$ select public.reset_staff_login_pin('20000000-0000-0000-0000-0000000000f1', '00000000-0000-0000-0000-0000000000f1') $$,
  '42501', null,
  'an organization owner never gets a PIN'
);

set local "request.jwt.claim.sub" to '00000000-0000-0000-0000-0000000000f4';
select throws_ok(
  $$ select public.reset_staff_login_pin('20000000-0000-0000-0000-0000000000f1', '00000000-0000-0000-0000-0000000000f3') $$,
  '42501', 'forbidden',
  'a manager in another organization cannot issue PINs here'
);

set local "request.jwt.claim.sub" to '00000000-0000-0000-0000-0000000000f1';
select ok(
  public.reset_staff_login_pin('20000000-0000-0000-0000-0000000000f1', '00000000-0000-0000-0000-0000000000f5') ~ '^[0-9]{4}$',
  'the organization owner can issue a venue manager''s PIN'
);
select ok(
  public.reset_staff_login_pin('20000000-0000-0000-0000-0000000000f1', '00000000-0000-0000-0000-0000000000f7') ~ '^[0-9]{4}$',
  'the organization owner can issue a staff member''s PIN'
);

-- 4. Promotion to organization admin removes the PIN.
reset role;
insert into public.memberships (user_id, organization_id, venue_id, role) values
  ('00000000-0000-0000-0000-0000000000f7', '10000000-0000-0000-0000-0000000000f1', null, 'organization_admin');
select is(
  (select count(*)::int from public.staff_login_pins where user_id = '00000000-0000-0000-0000-0000000000f7'),
  0,
  'becoming an organization admin removes the PIN'
);

-- 5. Verification. Give staff f3 a known PIN.
update public.staff_login_pins
   set pin_hash = extensions.crypt('4829', extensions.gen_salt('bf', 8)),
       failed_attempts = 0, lock_rounds = 0, locked_until = null
 where user_id = '00000000-0000-0000-0000-0000000000f3';

set local role service_role;
select is(
  (select outcome from public.verify_staff_login_pin('staff-a@example.com', '4829')),
  'ok',
  'the right email and PIN sign in'
);
select is(
  (select outcome from public.verify_staff_login_pin('owner-a@example.com', '4829')),
  'invalid_credentials',
  'an owner cannot sign in with a PIN'
);
select is(
  (select outcome from public.verify_staff_login_pin('nobody@example.com', '4829')),
  'invalid_credentials',
  'an unknown email gets the same answer'
);
select is(
  (select outcome from public.verify_staff_login_pin('staff-a@example.com', '9999')),
  'invalid_credentials',
  'a wrong PIN is refused'
);

-- Four more wrong PINs (five in a row) lock the account for 15 minutes.
select outcome from public.verify_staff_login_pin('staff-a@example.com', '9999');
select outcome from public.verify_staff_login_pin('staff-a@example.com', '9999');
select outcome from public.verify_staff_login_pin('staff-a@example.com', '9999');
select outcome from public.verify_staff_login_pin('staff-a@example.com', '9999');
reset role;
select ok(
  (select locked_until > now() and locked_until < now() + interval '16 minutes' and lock_rounds = 1
   from public.staff_login_pins where user_id = '00000000-0000-0000-0000-0000000000f3'),
  'five wrong PINs lock the account for 15 minutes'
);
set local role service_role;
select is(
  (select outcome from public.verify_staff_login_pin('staff-a@example.com', '4829')),
  'invalid_credentials',
  'while locked even the right PIN is refused'
);
select isnt(
  (select outcome from public.verify_staff_login_pin('staff-a@example.com', '9999')),
  'locked',
  'a locked account answers like an unknown one (no account enumeration)'
);

-- Third lock in a row lasts until a manager resets the PIN.
reset role;
update public.staff_login_pins
   set locked_until = null, lock_rounds = 2, failed_attempts = 4
 where user_id = '00000000-0000-0000-0000-0000000000f3';
set local role service_role;
select outcome from public.verify_staff_login_pin('staff-a@example.com', '9999');
reset role;
select is(
  (select locked_until from public.staff_login_pins where user_id = '00000000-0000-0000-0000-0000000000f3'),
  'infinity'::timestamptz,
  'the third lock in a row lasts until a manager resets the PIN'
);

-- A manager reset clears the lock.
set local role authenticated;
set local "request.jwt.claim.sub" to '00000000-0000-0000-0000-0000000000f2';
select ok(
  public.reset_staff_login_pin('20000000-0000-0000-0000-0000000000f1', '00000000-0000-0000-0000-0000000000f3') ~ '^[0-9]{4}$',
  'the manager resets the locked PIN'
);
reset role;
select ok(
  (select locked_until is null and lock_rounds = 0 and failed_attempts = 0
   from public.staff_login_pins where user_id = '00000000-0000-0000-0000-0000000000f3'),
  'a reset clears the lock and the counters'
);

-- 6. Organization-wide budget: 100 failures in 24 hours pauses PIN sign-in for the org.
update public.staff_login_pins
   set pin_hash = extensions.crypt('4829', extensions.gen_salt('bf', 8))
 where user_id = '00000000-0000-0000-0000-0000000000f3';
select is(
  (select failures from public.staff_login_pin_guard where organization_id = '10000000-0000-0000-0000-0000000000f1'),
  6,
  'every wrong PIN for a real account counts toward the organization budget'
);
update public.staff_login_pin_guard set failures = 100
 where organization_id = '10000000-0000-0000-0000-0000000000f1';
set local role service_role;
select is(
  (select outcome from public.verify_staff_login_pin('staff-a@example.com', '4829')),
  'invalid_credentials',
  'over the organization budget, PIN sign-in is paused'
);
reset role;
update public.staff_login_pin_guard set window_started_at = now() - interval '25 hours'
 where organization_id = '10000000-0000-0000-0000-0000000000f1';
set local role service_role;
select is(
  (select outcome from public.verify_staff_login_pin('staff-a@example.com', '4829')),
  'ok',
  'the budget resets after 24 hours'
);
reset role;
select is(
  (select failures from public.staff_login_pin_guard where organization_id = '10000000-0000-0000-0000-0000000000f1'),
  0,
  'a new window starts counting from zero'
);

select * from finish();
rollback;
