-- pgTAP tests for 20261215110000_review_fixes_dec15_part2.sql

begin;
select plan(6);

do $$
declare
  v_org uuid := '11111111-1111-4111-8111-111111111111';
  v_venue uuid := '22222222-2222-4222-8222-222222222222';
  v_owner uuid := '33333333-3333-4333-8333-333333333333';
  v_staff uuid := '44444444-4444-4444-8444-444444444444';
  v_banned uuid := '55555555-5555-4555-8555-555555555555';
  v_plan uuid := '66666666-6666-4666-8666-666666666666';
  v_table uuid := '77777777-7777-4777-8777-777777777777';
  v_res_closed uuid := '88888888-8888-4888-8888-888888888888';
  v_res_future uuid := '99999999-9999-4999-8999-999999999999';
begin
  insert into auth.users (id, email, email_confirmed_at, banned_until) values
    (v_owner, 'owner-p2@test.local', now(), null),
    (v_staff, 'staff-p2@test.local', now(), null),
    (v_banned, 'banned-p2@test.local', now(), now() + interval '1 day');

  insert into public.organizations (id, name) values (v_org, 'Dec15 Part2 Org');
  insert into public.venues (id, organization_id, name, timezone)
  values (v_venue, v_org, 'Dec15 Part2 Venue', 'Invalid/Zone');

  insert into public.memberships (organization_id, venue_id, user_id, role) values
    (v_org, null, v_owner, 'organization_owner'),
    (v_org, v_venue, v_staff, 'staff'),
    (v_org, v_venue, v_banned, 'staff');

  insert into public.staff_login_pins (user_id, organization_id, venue_id, pin_hash)
  values (
    v_banned,
    v_org,
    v_venue,
    extensions.crypt('4829', extensions.gen_salt('bf', 8))
  )
  on conflict (user_id) do update set pin_hash = excluded.pin_hash;

  insert into public.floor_plans (id, organization_id, venue_id, name)
  values (v_plan, v_org, v_venue, 'Main');

  insert into public.floor_tables (id, organization_id, venue_id, floor_plan_id, label, capacity, status, is_reservable)
  values (v_table, v_org, v_venue, v_plan, 'T1', 4, 'seated', true);

  insert into public.reservations (id, organization_id, venue_id, guest_name, party_size, status, reservation_time) values
    (v_res_closed, v_org, v_venue, 'Closed Guest', 2, 'cancelled', now() + interval '4 hours'),
    (v_res_future, v_org, v_venue, 'Future Guest', 2, 'confirmed', now() + interval '6 hours');
end $$;

-- 1. verify_staff_login_pin rejects banned users even with the right PIN
select is(
  (select outcome from public.verify_staff_login_pin('banned-p2@test.local', '4829')),
  'invalid_credentials',
  'verify_staff_login_pin rejects banned auth.users'
);

-- 2. verify_staff_login_pin rejects soft-deleted users
update auth.users set banned_until = null, deleted_at = now()
where id = '55555555-5555-4555-8555-555555555555';

select is(
  (select outcome from public.verify_staff_login_pin('banned-p2@test.local', '4829')),
  'invalid_credentials',
  'verify_staff_login_pin rejects soft-deleted auth.users'
);

-- 3. checklist_business_date falls back to UTC on invalid venue timezone instead of crashing
select ok(
  app_hidden.checklist_business_date('22222222-2222-4222-8222-222222222222') is not null,
  'checklist_business_date falls back to UTC on invalid timezone'
);

-- 4. assign_tables_to_reservation rejects closed reservations
set local role authenticated;
select set_config('request.jwt.claim.sub', '33333333-3333-4333-8333-333333333333', true);

select throws_ok(
  $$select public.assign_tables_to_reservation(
      '22222222-2222-4222-8222-222222222222'::uuid,
      array['77777777-7777-4777-8777-777777777777'::uuid],
      '88888888-8888-4888-8888-888888888888'::uuid,
      'reserved',
      now() + interval '4 hours',
      now() + interval '5 hours'
    )$$,
  '23514',
  'cannot assign tables to a closed reservation',
  'assign_tables_to_reservation rejects cancelled reservations'
);

-- 5. A later booking may go on a table that is seated now (20261216100000); the overlap
--    trigger, not the live status, guards clashing windows.
select lives_ok(
  $$select public.assign_tables_to_reservation(
      '22222222-2222-4222-8222-222222222222'::uuid,
      array['77777777-7777-4777-8777-777777777777'::uuid],
      '99999999-9999-4999-8999-999999999999'::uuid,
      'reserved',
      now() + interval '6 hours',
      now() + interval '7 hours'
    )$$,
  'assign_tables_to_reservation accepts a later booking on a seated table'
);

reset role;
select is(
  (select status from public.floor_tables where id = '77777777-7777-4777-8777-777777777777'),
  'seated',
  'a later booking leaves the live seated status unchanged'
);

select * from finish();
rollback;
