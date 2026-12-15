-- pgTAP for 20261217100000_review_fixes_floor_holds_pin_scope.
-- Org with venues A and B. Owner e1 (org-wide); e2 manages A; e3 manages A and B; e4 is staff at
-- A; e5 is staff at A and supervisor at B; e6 is staff at A and a platform admin; e7 and e8 are
-- staff at A.

begin;
select plan(24);

insert into auth.users (id, email, email_confirmed_at) values
  ('e1000000-0000-4000-8000-0000000000e1', 'pinfix-owner@example.com', now()),
  ('e1000000-0000-4000-8000-0000000000e2', 'pinfix-manager-a@example.com', now()),
  ('e1000000-0000-4000-8000-0000000000e3', 'pinfix-manager-ab@example.com', now()),
  ('e1000000-0000-4000-8000-0000000000e4', 'pinfix-staff@example.com', now()),
  ('e1000000-0000-4000-8000-0000000000e5', 'pinfix-two-venues@example.com', now()),
  ('e1000000-0000-4000-8000-0000000000e6', 'pinfix-platform@example.com', now()),
  ('e1000000-0000-4000-8000-0000000000e7', 'pinfix-promoted@example.com', now()),
  ('e1000000-0000-4000-8000-0000000000e8', 'pinfix-owner-issued@example.com', now());

insert into public.organizations (id, name) values
  ('e2000000-0000-4000-8000-0000000000e1', 'Pin Fix Org');

insert into public.venues (id, organization_id, name, timezone) values
  ('e3000000-0000-4000-8000-0000000000a1', 'e2000000-0000-4000-8000-0000000000e1', 'Pin Fix Venue A', 'America/Chicago'),
  ('e3000000-0000-4000-8000-0000000000b1', 'e2000000-0000-4000-8000-0000000000e1', 'Pin Fix Venue B', 'America/Chicago');

insert into public.memberships (user_id, organization_id, venue_id, role) values
  ('e1000000-0000-4000-8000-0000000000e1', 'e2000000-0000-4000-8000-0000000000e1', null, 'organization_owner'),
  ('e1000000-0000-4000-8000-0000000000e2', 'e2000000-0000-4000-8000-0000000000e1', 'e3000000-0000-4000-8000-0000000000a1', 'venue_manager'),
  ('e1000000-0000-4000-8000-0000000000e3', 'e2000000-0000-4000-8000-0000000000e1', 'e3000000-0000-4000-8000-0000000000a1', 'venue_manager'),
  ('e1000000-0000-4000-8000-0000000000e3', 'e2000000-0000-4000-8000-0000000000e1', 'e3000000-0000-4000-8000-0000000000b1', 'venue_manager'),
  ('e1000000-0000-4000-8000-0000000000e4', 'e2000000-0000-4000-8000-0000000000e1', 'e3000000-0000-4000-8000-0000000000a1', 'staff'),
  ('e1000000-0000-4000-8000-0000000000e5', 'e2000000-0000-4000-8000-0000000000e1', 'e3000000-0000-4000-8000-0000000000a1', 'staff'),
  ('e1000000-0000-4000-8000-0000000000e5', 'e2000000-0000-4000-8000-0000000000e1', 'e3000000-0000-4000-8000-0000000000b1', 'supervisor'),
  ('e1000000-0000-4000-8000-0000000000e6', 'e2000000-0000-4000-8000-0000000000e1', 'e3000000-0000-4000-8000-0000000000a1', 'staff'),
  ('e1000000-0000-4000-8000-0000000000e7', 'e2000000-0000-4000-8000-0000000000e1', 'e3000000-0000-4000-8000-0000000000a1', 'staff'),
  ('e1000000-0000-4000-8000-0000000000e8', 'e2000000-0000-4000-8000-0000000000e1', 'e3000000-0000-4000-8000-0000000000a1', 'staff');

insert into public.floor_plans (id, organization_id, venue_id, name)
values ('e5000000-0000-4000-8000-0000000000a1', 'e2000000-0000-4000-8000-0000000000e1', 'e3000000-0000-4000-8000-0000000000a1', 'Main');

insert into public.floor_tables (id, organization_id, venue_id, floor_plan_id, label, capacity, status, is_reservable, x, y, width, height)
values
  ('e6000000-0000-4000-8000-000000000001', 'e2000000-0000-4000-8000-0000000000e1', 'e3000000-0000-4000-8000-0000000000a1', 'e5000000-0000-4000-8000-0000000000a1', 'T1', 4, 'available', true, 0, 0, 1, 1),
  ('e6000000-0000-4000-8000-000000000002', 'e2000000-0000-4000-8000-0000000000e1', 'e3000000-0000-4000-8000-0000000000a1', 'e5000000-0000-4000-8000-0000000000a1', 'T2', 4, 'seated', true, 2, 0, 1, 1),
  ('e6000000-0000-4000-8000-000000000003', 'e2000000-0000-4000-8000-0000000000e1', 'e3000000-0000-4000-8000-0000000000a1', 'e5000000-0000-4000-8000-0000000000a1', 'T3', 4, 'available', true, 4, 0, 1, 1),
  ('e6000000-0000-4000-8000-000000000004', 'e2000000-0000-4000-8000-0000000000e1', 'e3000000-0000-4000-8000-0000000000a1', 'e5000000-0000-4000-8000-0000000000a1', 'T4', 4, 'available', true, 6, 0, 1, 1),
  ('e6000000-0000-4000-8000-000000000005', 'e2000000-0000-4000-8000-0000000000e1', 'e3000000-0000-4000-8000-0000000000a1', 'e5000000-0000-4000-8000-0000000000a1', 'T5', 4, 'available', true, 8, 0, 1, 1);

insert into public.reservations (id, organization_id, venue_id, guest_name, party_size, status, reservation_time)
values
  ('e7000000-0000-4000-8000-000000000001', 'e2000000-0000-4000-8000-0000000000e1', 'e3000000-0000-4000-8000-0000000000a1', 'Later on T1', 2, 'confirmed', now() + interval '4 hours'),
  ('e7000000-0000-4000-8000-000000000002', 'e2000000-0000-4000-8000-0000000000e1', 'e3000000-0000-4000-8000-0000000000a1', 'Later on T2', 2, 'confirmed', now() + interval '4 hours'),
  ('e7000000-0000-4000-8000-000000000003', 'e2000000-0000-4000-8000-0000000000e1', 'e3000000-0000-4000-8000-0000000000a1', 'Seated on T3', 2, 'confirmed', now()),
  ('e7000000-0000-4000-8000-000000000004', 'e2000000-0000-4000-8000-0000000000e1', 'e3000000-0000-4000-8000-0000000000a1', 'Later on T3', 2, 'confirmed', now() + interval '4 hours'),
  ('e7000000-0000-4000-8000-000000000005', 'e2000000-0000-4000-8000-0000000000e1', 'e3000000-0000-4000-8000-0000000000a1', 'Soon on T4', 2, 'confirmed', now() + interval '10 minutes'),
  ('e7000000-0000-4000-8000-000000000006', 'e2000000-0000-4000-8000-0000000000e1', 'e3000000-0000-4000-8000-0000000000a1', 'Cancelled on T5', 2, 'confirmed', now() + interval '4 hours'),
  ('e7000000-0000-4000-8000-000000000007', 'e2000000-0000-4000-8000-0000000000e1', 'e3000000-0000-4000-8000-0000000000a1', 'Still coming to T5', 2, 'confirmed', now() + interval '7 hours');

-- ---------------------------------------------------------------------------------------------
-- Floor
-- ---------------------------------------------------------------------------------------------
set local role authenticated;
set local "request.jwt.claim.sub" to 'e1000000-0000-4000-8000-0000000000e2';

select public.assign_tables_to_reservation(
  'e3000000-0000-4000-8000-0000000000a1', array['e6000000-0000-4000-8000-000000000001']::uuid[],
  'e7000000-0000-4000-8000-000000000001', 'reserved', now() + interval '4 hours', now() + interval '330 minutes');
select public.assign_tables_to_reservation(
  'e3000000-0000-4000-8000-0000000000a1', array['e6000000-0000-4000-8000-000000000002']::uuid[],
  'e7000000-0000-4000-8000-000000000002', 'reserved', now() + interval '4 hours', now() + interval '330 minutes');
select public.assign_tables_to_reservation(
  'e3000000-0000-4000-8000-0000000000a1', array['e6000000-0000-4000-8000-000000000003']::uuid[],
  'e7000000-0000-4000-8000-000000000003', 'seated', now(), now() + interval '90 minutes');
select public.assign_tables_to_reservation(
  'e3000000-0000-4000-8000-0000000000a1', array['e6000000-0000-4000-8000-000000000003']::uuid[],
  'e7000000-0000-4000-8000-000000000004', 'reserved', now() + interval '4 hours', now() + interval '330 minutes');
select public.assign_tables_to_reservation(
  'e3000000-0000-4000-8000-0000000000a1', array['e6000000-0000-4000-8000-000000000004']::uuid[],
  'e7000000-0000-4000-8000-000000000005', 'reserved', now() + interval '10 minutes', now() + interval '100 minutes');
select public.assign_tables_to_reservation(
  'e3000000-0000-4000-8000-0000000000a1', array['e6000000-0000-4000-8000-000000000005']::uuid[],
  'e7000000-0000-4000-8000-000000000006', 'reserved', now() + interval '4 hours', now() + interval '330 minutes');
select public.assign_tables_to_reservation(
  'e3000000-0000-4000-8000-0000000000a1', array['e6000000-0000-4000-8000-000000000005']::uuid[],
  'e7000000-0000-4000-8000-000000000007', 'reserved', now() + interval '7 hours', now() + interval '510 minutes');

-- 1. A table holding a later booking is 'available' but cannot be removed from the layout.
select is(
  (select status from public.floor_tables where id = 'e6000000-0000-4000-8000-000000000001'),
  'available',
  'a later booking leaves its table available'
);
select throws_ok(
  $$ select public.save_floor_layout_checked(
       'e3000000-0000-4000-8000-0000000000a1', 'e5000000-0000-4000-8000-0000000000a1',
       '[]'::jsonb, '[]'::jsonb, array['e6000000-0000-4000-8000-000000000001']::uuid[],
       (select jsonb_agg(jsonb_build_object(
          'id', id, 'label', label, 'shape', shape, 'capacity', capacity,
          'x', x, 'y', y, 'width', width, 'height', height,
          'rotation', rotation, 'section', section))
        from public.floor_tables where id = 'e6000000-0000-4000-8000-000000000001')
     ) $$,
  '55006',
  null,
  'a layout publish cannot remove a table that holds a later booking'
);
select is(
  (select count(*)::int from public.floor_table_assignments
   where table_id = 'e6000000-0000-4000-8000-000000000001' and released_at is null),
  1,
  'the later booking keeps its hold after the refused removal'
);

-- 2. Releasing a later booking from a table a walk-in is sitting at does not free the table.
select is(
  public.release_table_assignments(
    'e3000000-0000-4000-8000-0000000000a1', array['e6000000-0000-4000-8000-000000000002']::uuid[],
    'e7000000-0000-4000-8000-000000000002'),
  1,
  'the later booking on the walk-in table is released'
);
select is(
  (select status from public.floor_tables where id = 'e6000000-0000-4000-8000-000000000002'),
  'seated',
  'the walk-in table stays seated when a later booking is released from it'
);

-- 3. Releasing the seated party frees the table even though a later booking is still on it.
select is(
  public.release_table_assignments(
    'e3000000-0000-4000-8000-0000000000a1', array['e6000000-0000-4000-8000-000000000003']::uuid[],
    'e7000000-0000-4000-8000-000000000003'),
  1,
  'the seated party is released'
);
select is(
  (select status from public.floor_tables where id = 'e6000000-0000-4000-8000-000000000003'),
  'available',
  'releasing the seated party frees the table despite a later booking'
);
select is(
  (select count(*)::int from public.floor_table_assignments
   where table_id = 'e6000000-0000-4000-8000-000000000003' and released_at is null),
  1,
  'the later booking stays on the freed table'
);

-- 4. Releasing a hold that reserved its table frees it.
select is(
  (select status from public.floor_tables where id = 'e6000000-0000-4000-8000-000000000004'),
  'reserved',
  'a booking starting soon reserves its table'
);
select public.release_table_assignments(
  'e3000000-0000-4000-8000-0000000000a1', array['e6000000-0000-4000-8000-000000000004']::uuid[],
  'e7000000-0000-4000-8000-000000000005');
select is(
  (select status from public.floor_tables where id = 'e6000000-0000-4000-8000-000000000004'),
  'available',
  'releasing the hold that reserved a table frees it'
);

-- 5. Clearing a table releases a cancelled reservation's later hold, and only that one.
reset role;
update public.reservations set status = 'cancelled' where id = 'e7000000-0000-4000-8000-000000000006';
set local role authenticated;
set local "request.jwt.claim.sub" to 'e1000000-0000-4000-8000-0000000000e2';
select public.update_floor_table_status(
  'e3000000-0000-4000-8000-0000000000a1', 'e6000000-0000-4000-8000-000000000005', 'available');
select is(
  (select count(*)::int from public.floor_table_assignments
   where reservation_id = 'e7000000-0000-4000-8000-000000000006' and released_at is null),
  0,
  'clearing a table releases the later hold of a cancelled reservation'
);
select is(
  (select count(*)::int from public.floor_table_assignments
   where reservation_id = 'e7000000-0000-4000-8000-000000000007' and released_at is null),
  1,
  'clearing a table keeps the later hold of a live reservation'
);

-- ---------------------------------------------------------------------------------------------
-- Staff login PINs
-- ---------------------------------------------------------------------------------------------

-- 6. A venue manager issues PINs only to people whose memberships are all at venues they manage.
select ok(
  public.reset_staff_login_pin('e3000000-0000-4000-8000-0000000000a1', 'e1000000-0000-4000-8000-0000000000e4') ~ '^[0-9]{4}$',
  'a venue manager can issue a PIN to staff who work only at their venue'
);
select throws_ok(
  $$ select public.reset_staff_login_pin('e3000000-0000-4000-8000-0000000000a1', 'e1000000-0000-4000-8000-0000000000e5') $$,
  '42501', 'forbidden',
  'a venue manager cannot issue a PIN to someone who also works at a venue they do not manage'
);
select ok(
  public.reset_staff_login_pin('e3000000-0000-4000-8000-0000000000a1', 'e1000000-0000-4000-8000-0000000000e7') ~ '^[0-9]{4}$',
  'a venue manager can issue a second staff member a PIN'
);

set local "request.jwt.claim.sub" to 'e1000000-0000-4000-8000-0000000000e3';
select ok(
  public.reset_staff_login_pin('e3000000-0000-4000-8000-0000000000a1', 'e1000000-0000-4000-8000-0000000000e5') ~ '^[0-9]{4}$',
  'a manager of both venues can issue that person a PIN'
);

set local "request.jwt.claim.sub" to 'e1000000-0000-4000-8000-0000000000e1';
select ok(
  public.reset_staff_login_pin('e3000000-0000-4000-8000-0000000000a1', 'e1000000-0000-4000-8000-0000000000e8') ~ '^[0-9]{4}$',
  'the organization owner can issue a PIN'
);

-- 7. Platform admins never hold a PIN.
reset role;
insert into public.staff_login_pins (user_id, organization_id, venue_id, pin_hash)
values ('e1000000-0000-4000-8000-0000000000e6', 'e2000000-0000-4000-8000-0000000000e1',
        'e3000000-0000-4000-8000-0000000000a1', 'x');
insert into public.platform_admins (user_id) values ('e1000000-0000-4000-8000-0000000000e6');
select is(
  (select count(*)::int from public.staff_login_pins where user_id = 'e1000000-0000-4000-8000-0000000000e6'),
  0,
  'becoming a platform admin removes the PIN'
);
select ok(
  not app_hidden.user_is_pin_eligible('e1000000-0000-4000-8000-0000000000e6'),
  'a platform admin with a staff membership is not PIN-eligible'
);
set local role authenticated;
set local "request.jwt.claim.sub" to 'e1000000-0000-4000-8000-0000000000e1';
select throws_ok(
  $$ select public.reset_staff_login_pin('e3000000-0000-4000-8000-0000000000a1', 'e1000000-0000-4000-8000-0000000000e6') $$,
  '42501', 'forbidden',
  'nobody can issue a platform admin a PIN'
);

-- 8. A manager-issued PIN does not survive its holder outgrowing the issuer's authority.
reset role;
insert into public.memberships (user_id, organization_id, venue_id, role) values
  ('e1000000-0000-4000-8000-0000000000e4', 'e2000000-0000-4000-8000-0000000000e1', 'e3000000-0000-4000-8000-0000000000b1', 'staff');
select is(
  (select count(*)::int from public.staff_login_pins where user_id = 'e1000000-0000-4000-8000-0000000000e4'),
  0,
  'joining another venue removes a manager-issued PIN'
);
update public.memberships set role = 'venue_manager'
where user_id = 'e1000000-0000-4000-8000-0000000000e7' and venue_id = 'e3000000-0000-4000-8000-0000000000a1';
select is(
  (select count(*)::int from public.staff_login_pins where user_id = 'e1000000-0000-4000-8000-0000000000e7'),
  0,
  'promotion to venue manager removes a manager-issued PIN'
);
update public.memberships set role = 'supervisor'
where user_id = 'e1000000-0000-4000-8000-0000000000e5' and venue_id = 'e3000000-0000-4000-8000-0000000000a1';
select is(
  (select count(*)::int from public.staff_login_pins where user_id = 'e1000000-0000-4000-8000-0000000000e5'),
  1,
  'a change that stays below manager keeps the PIN'
);
update public.memberships set role = 'venue_manager'
where user_id = 'e1000000-0000-4000-8000-0000000000e8' and venue_id = 'e3000000-0000-4000-8000-0000000000a1';
select is(
  (select count(*)::int from public.staff_login_pins where user_id = 'e1000000-0000-4000-8000-0000000000e8'),
  1,
  'an owner-issued PIN survives promotion to venue manager'
);

select * from finish();
rollback;
