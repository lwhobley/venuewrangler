-- pgTAP for 20261223100000_review_fixes_floor_seating_toast_sync: a booking's hold moves with
-- it, clearing a table keeps the hold of a party that has not arrived, a last name alone does
-- not link a Toast employee, an empty Toast snapshot changes nothing, and removing a team member
-- removes their Toast record.

begin;
select plan(29);

insert into auth.users (id, email, email_confirmed_at) values
  ('f1000000-0000-4000-8000-0000000000f1', 'seatfix-mgr@example.com', now()),
  ('f1000000-0000-4000-8000-0000000000f2', 'seatfix-james@example.com', now()),
  ('f1000000-0000-4000-8000-0000000000f3', 'seatfix-cy@example.com', now()),
  ('f1000000-0000-4000-8000-0000000000f4', 'seatfix-ada@example.com', now());
insert into public.profiles (id, display_name) values
  ('f1000000-0000-4000-8000-0000000000f2', 'James'),
  ('f1000000-0000-4000-8000-0000000000f3', 'Cy Young'),
  ('f1000000-0000-4000-8000-0000000000f4', 'Ada Lovelace')
on conflict (id) do update set display_name = excluded.display_name;
insert into public.organizations (id, name) values
  ('f2000000-0000-4000-8000-0000000000f1', 'Seat Fix Org');
insert into public.venues (id, organization_id, name, timezone) values
  ('f3000000-0000-4000-8000-0000000000f1', 'f2000000-0000-4000-8000-0000000000f1', 'Seat Fix Venue', 'America/Chicago');
insert into public.memberships (id, user_id, organization_id, venue_id, role) values
  ('f4000000-0000-4000-8000-0000000000f1', 'f1000000-0000-4000-8000-0000000000f1', 'f2000000-0000-4000-8000-0000000000f1', 'f3000000-0000-4000-8000-0000000000f1', 'venue_manager'),
  ('f4000000-0000-4000-8000-0000000000f2', 'f1000000-0000-4000-8000-0000000000f2', 'f2000000-0000-4000-8000-0000000000f1', 'f3000000-0000-4000-8000-0000000000f1', 'staff'),
  ('f4000000-0000-4000-8000-0000000000f3', 'f1000000-0000-4000-8000-0000000000f3', 'f2000000-0000-4000-8000-0000000000f1', 'f3000000-0000-4000-8000-0000000000f1', 'staff'),
  ('f4000000-0000-4000-8000-0000000000f4', 'f1000000-0000-4000-8000-0000000000f4', 'f2000000-0000-4000-8000-0000000000f1', 'f3000000-0000-4000-8000-0000000000f1', 'staff');

insert into public.floor_plans (id, organization_id, venue_id, name)
values ('f5000000-0000-4000-8000-0000000000f1', 'f2000000-0000-4000-8000-0000000000f1', 'f3000000-0000-4000-8000-0000000000f1', 'Main');

-- T1 to T4 are free; a walk-in is sitting at T5.
insert into public.floor_tables (id, organization_id, venue_id, floor_plan_id, label, capacity, status, is_reservable, x, y, width, height)
values
  ('f6000000-0000-4000-8000-000000000001', 'f2000000-0000-4000-8000-0000000000f1', 'f3000000-0000-4000-8000-0000000000f1', 'f5000000-0000-4000-8000-0000000000f1', 'T1', 4, 'available', true, 0, 0, 1, 1),
  ('f6000000-0000-4000-8000-000000000002', 'f2000000-0000-4000-8000-0000000000f1', 'f3000000-0000-4000-8000-0000000000f1', 'f5000000-0000-4000-8000-0000000000f1', 'T2', 4, 'available', true, 2, 0, 1, 1),
  ('f6000000-0000-4000-8000-000000000003', 'f2000000-0000-4000-8000-0000000000f1', 'f3000000-0000-4000-8000-0000000000f1', 'f5000000-0000-4000-8000-0000000000f1', 'T3', 4, 'available', true, 4, 0, 1, 1),
  ('f6000000-0000-4000-8000-000000000004', 'f2000000-0000-4000-8000-0000000000f1', 'f3000000-0000-4000-8000-0000000000f1', 'f5000000-0000-4000-8000-0000000000f1', 'T4', 4, 'available', true, 6, 0, 1, 1),
  ('f6000000-0000-4000-8000-000000000005', 'f2000000-0000-4000-8000-0000000000f1', 'f3000000-0000-4000-8000-0000000000f1', 'f5000000-0000-4000-8000-0000000000f1', 'T5', 4, 'seated', true, 8, 0, 1, 1);

insert into public.reservations (id, organization_id, venue_id, guest_name, party_size, status, reservation_time)
values
  ('f7000000-0000-4000-8000-000000000001', 'f2000000-0000-4000-8000-0000000000f1', 'f3000000-0000-4000-8000-0000000000f1', 'Seated elsewhere', 2, 'confirmed', now() + interval '10 minutes'),
  ('f7000000-0000-4000-8000-000000000002', 'f2000000-0000-4000-8000-0000000000f1', 'f3000000-0000-4000-8000-0000000000f1', 'Moved later', 2, 'confirmed', now() + interval '4 hours'),
  ('f7000000-0000-4000-8000-000000000003', 'f2000000-0000-4000-8000-0000000000f1', 'f3000000-0000-4000-8000-0000000000f1', 'Not here yet', 2, 'confirmed', now());

-- The booking that has not arrived holds the walk-in's table, and its hold has started.
insert into public.floor_table_assignments (table_id, reservation_id, hold_type, starts_at, ends_at) values
  ('f6000000-0000-4000-8000-000000000005', 'f7000000-0000-4000-8000-000000000003', 'reserved', now() - interval '5 minutes', now() + interval '85 minutes');

-- ---------------------------------------------------------------------------------------------
-- Floor
-- ---------------------------------------------------------------------------------------------
set local role authenticated;
set local "request.jwt.claim.sub" to 'f1000000-0000-4000-8000-0000000000f1';

-- 1. A booking that holds T1 is seated at T2: the hold moves instead of blocking the seating.
select public.assign_tables_to_reservation(
  'f3000000-0000-4000-8000-0000000000f1', array['f6000000-0000-4000-8000-000000000001']::uuid[],
  'f7000000-0000-4000-8000-000000000001', 'reserved', now() + interval '10 minutes', now() + interval '100 minutes');
select lives_ok(
  $$ select public.assign_tables_to_reservation(
       'f3000000-0000-4000-8000-0000000000f1',
       array['f6000000-0000-4000-8000-000000000002']::uuid[],
       'f7000000-0000-4000-8000-000000000001', 'seated') $$,
  'a booking can be seated at a table other than the one it holds'
);
select is(
  (select count(*)::int from public.floor_table_assignments
   where reservation_id = 'f7000000-0000-4000-8000-000000000001'
     and table_id = 'f6000000-0000-4000-8000-000000000001' and released_at is null),
  0,
  'the hold on the table it did not use is released'
);
select is(
  (select status from public.floor_tables where id = 'f6000000-0000-4000-8000-000000000001'),
  'available',
  'the table it did not use is free again'
);
select is(
  (select status from public.floor_tables where id = 'f6000000-0000-4000-8000-000000000002'),
  'seated',
  'the table it was seated at is seated'
);

-- 2. A seated booking cannot be seated again.
select throws_ok(
  $$ select public.assign_tables_to_reservation(
       'f3000000-0000-4000-8000-0000000000f1',
       array['f6000000-0000-4000-8000-000000000003']::uuid[],
       'f7000000-0000-4000-8000-000000000001', 'seated') $$,
  '23505',
  null,
  'a booking that is already seated cannot be seated again'
);

-- Even after an assignment expires, seating requires a genuinely open booking.
reset role;
update public.floor_table_assignments set starts_at = now() - interval '2 hours',
  ends_at = now() - interval '1 hour'
where reservation_id = 'f7000000-0000-4000-8000-000000000001' and released_at is null;
set local role authenticated;
select throws_ok(
  $$ select public.assign_tables_to_reservation(
    'f3000000-0000-4000-8000-0000000000f1', array['f6000000-0000-4000-8000-000000000003']::uuid[],
    'f7000000-0000-4000-8000-000000000001','seated') $$,
  '23505',null,'an expired seating does not reopen the booking');

-- 3. Assigning a later booking to another table moves its hold.
select public.assign_tables_to_reservation(
  'f3000000-0000-4000-8000-0000000000f1', array['f6000000-0000-4000-8000-000000000003']::uuid[],
  'f7000000-0000-4000-8000-000000000002', 'reserved', now() + interval '4 hours', now() + interval '330 minutes');
select lives_ok(
  $$ select public.assign_tables_to_reservation(
       'f3000000-0000-4000-8000-0000000000f1',
       array['f6000000-0000-4000-8000-000000000004']::uuid[],
       'f7000000-0000-4000-8000-000000000002',
       'reserved', now() + interval '4 hours', now() + interval '330 minutes') $$,
  'a later booking can be moved to another table'
);
select is(
  (select array_agg(table_id) from public.floor_table_assignments
   where reservation_id = 'f7000000-0000-4000-8000-000000000002' and released_at is null),
  array['f6000000-0000-4000-8000-000000000004']::uuid[],
  'the moved booking holds only its new table'
);

-- 4. The walk-in leaves T5 after the booking's start time: the booking keeps its table.
select public.update_floor_table_status(
  'f3000000-0000-4000-8000-0000000000f1', 'f6000000-0000-4000-8000-000000000005', 'dirty');
select is(
  (select count(*)::int from public.floor_table_assignments
   where reservation_id = 'f7000000-0000-4000-8000-000000000003' and released_at is null),
  1,
  'clearing a table someone else was sitting at keeps the hold of a booking that has not arrived'
);
select public.update_floor_table_status(
  'f3000000-0000-4000-8000-0000000000f1', 'f6000000-0000-4000-8000-000000000005', 'available');
select is(
  (select status from public.floor_tables where id = 'f6000000-0000-4000-8000-000000000005'),
  'reserved',
  'the cleared table is reserved for that booking'
);

-- 5. Clearing a table that is being kept for a booking still releases the hold.
select public.update_floor_table_status(
  'f3000000-0000-4000-8000-0000000000f1', 'f6000000-0000-4000-8000-000000000005', 'available');
select is(
  (select count(*)::int from public.floor_table_assignments
   where reservation_id = 'f7000000-0000-4000-8000-000000000003' and released_at is null),
  0,
  'clearing a reserved table releases the hold it was reserved for'
);

reset role;
select is(
  (select status from public.reservations where id = 'f7000000-0000-4000-8000-000000000001'),
  'seated',
  'seating at another table still marks the reservation seated'
);

-- ---------------------------------------------------------------------------------------------
-- Simulate a merge of T1 and T3 after a table picker has opened.
update public.floor_tables set merge_group_id = 'f9000000-0000-4000-8000-000000000001'
where id in ('f6000000-0000-4000-8000-000000000001','f6000000-0000-4000-8000-000000000003');
set local role authenticated;
select throws_ok(
  $$ select public.assign_tables_to_reservation(
    'f3000000-0000-4000-8000-0000000000f1',array['f6000000-0000-4000-8000-000000000001']::uuid[],
    'f7000000-0000-4000-8000-000000000003','seated') $$,
  '22023',null,'a stale single-table selection cannot seat half a merged group');
select public.assign_tables_to_reservation(
  'f3000000-0000-4000-8000-0000000000f1',
  array['f6000000-0000-4000-8000-000000000001','f6000000-0000-4000-8000-000000000003']::uuid[],
  'f7000000-0000-4000-8000-000000000003','seated');
select public.update_floor_table_status(
  'f3000000-0000-4000-8000-0000000000f1','f6000000-0000-4000-8000-000000000001','dirty');
select is((select count(*) from public.floor_tables where merge_group_id =
  'f9000000-0000-4000-8000-000000000001' and status='dirty'),2::bigint,'both tables are dirty');
select is((select count(*) from public.floor_table_assignments where reservation_id =
  'f7000000-0000-4000-8000-000000000003' and released_at is null),0::bigint,'both seatings released');
select public.update_floor_table_status(
  'f3000000-0000-4000-8000-0000000000f1','f6000000-0000-4000-8000-000000000003','available');
select is((select count(*) from public.floor_tables where merge_group_id =
  'f9000000-0000-4000-8000-000000000001' and status='available'),2::bigint,'both tables available');
reset role;

-- A pre-merge booking may only have one physical assignment row.
update public.floor_table_assignments
set starts_at = now() + interval '5 minutes', ends_at = now() + interval '95 minutes'
where reservation_id = 'f7000000-0000-4000-8000-000000000002' and released_at is null;
update public.floor_tables set merge_group_id = 'f9000000-0000-4000-8000-000000000002'
where id in ('f6000000-0000-4000-8000-000000000004','f6000000-0000-4000-8000-000000000005');
select is(app_hidden.promote_due_floor_holds('f6000000-0000-4000-8000-000000000004'),
  2,'a due booking marks both group members reserved');
update public.reservations set status='cancelled' where id='f7000000-0000-4000-8000-000000000002';
select is((select count(*) from public.floor_tables where merge_group_id =
  'f9000000-0000-4000-8000-000000000002' and status='available'),2::bigint,'cancellation frees the whole group');

-- Toast
-- ---------------------------------------------------------------------------------------------
insert into public.toast_connections (id, venue_id, api_hostname, client_id, user_access_type, restaurant_guid, encrypted_client_secret)
values ('f8000000-0000-4000-8000-0000000000f1', 'f3000000-0000-4000-8000-0000000000f1', 'ws-api.toasttab.com', 'c', 'TOAST_MACHINE_CLIENT',
        'a1b2c3d4-0000-4000-8000-0000000000f1', 'v1.iv.ct');

-- 6. Maria James shares only a last name with the member called "James". Cy matches on chosen
-- name plus last name; Ada matches by email and is archived in Toast.
select is(
  (select array_agg(g order by g) from unnest(public.toast_apply_roster('f8000000-0000-4000-8000-0000000000f1', $j$[
     {"guid":"emp-maria","first_name":"Maria","last_name":"James","email":null},
     {"guid":"emp-cy","first_name":"Cyrus","chosen_name":"Cy","last_name":"Young","email":null},
     {"guid":"emp-ada","first_name":"Ada","last_name":"L","email":"seatfix-ada@example.com","deleted":true}
   ]$j$::jsonb)) as g),
  array['emp-ada', 'emp-cy'],
  'a last name on its own does not link a Toast employee to a member'
);
select is(
  (select deleted from public.toast_employees where employee_guid = 'emp-ada'),
  true,
  'an employee archived in Toast is stored as archived'
);

insert into public.toast_time_entries (connection_id, time_entry_guid, employee_guid, business_date, clock_in_at, clock_out_at, regular_hours)
values
  ('f8000000-0000-4000-8000-0000000000f1', 't-ada', 'emp-ada', (now() - interval '2 days')::date, now() - interval '2 days', now() - interval '2 days' + interval '4 hours', 4),
  ('f8000000-0000-4000-8000-0000000000f1', 't-cy', 'emp-cy', (now() - interval '2 days')::date, now() - interval '2 days', now() - interval '2 days' + interval '4 hours', 4);

-- 7. Toast returns nobody: nothing stored is removed, and the sync is still recorded.
update public.toast_connections set sync_lease_until = now() + interval '10 minutes'
where id = 'f8000000-0000-4000-8000-0000000000f1';
select is(
  public.toast_apply_snapshot(
    'f8000000-0000-4000-8000-0000000000f1', now() + interval '10 minutes',
    now() - interval '30 days', now(), '[]'::jsonb, '[]'::jsonb),
  '{"employees": 2, "entries": 0, "warning":"empty_snapshot"}'::jsonb,
  'an empty snapshot reports the people already stored'
);
select is(
  (select count(*) from public.toast_employees) + (select count(*) from public.toast_employee_mappings),
  4::bigint,
  'an empty snapshot keeps the stored employees and their links'
);
select is(
  (select count(*) from public.toast_time_entries),
  2::bigint,
  'an empty snapshot keeps the stored hours'
);
select ok(
  (select last_sync_status = 'partial' and sync_lease_until is null
   from public.toast_connections where id = 'f8000000-0000-4000-8000-0000000000f1'),
  'an empty snapshot still records the sync and releases the lease'
);

-- A partial result must preserve both the missing worker and the previous refresh time.
update public.toast_connections set sync_lease_until = now() + interval '10 minutes',
  last_successful_sync_at = now() - interval '1 day' where id = 'f8000000-0000-4000-8000-0000000000f1';
select is(public.toast_apply_snapshot(
  'f8000000-0000-4000-8000-0000000000f1',now()+interval '10 minutes',now()-interval '30 days',now(),
  '[{"guid":"emp-ada"}]','[{"employee_guid":"emp-ada","time_entry_guid":"t-ada"}]')->>'warning',
  'incomplete_snapshot','missing in-window entry prevents replacement');
select ok((select last_sync_status='partial' and sync_lease_until is null
  and last_successful_sync_at=now()-interval '1 day' from public.toast_connections
  where id='f8000000-0000-4000-8000-0000000000f1'),'partial sync retains the last refresh');
select is((select count(*) from public.toast_time_entries where connection_id =
  'f8000000-0000-4000-8000-0000000000f1'),2::bigint,'missing worker hours retained');

-- 8. Removing a team member removes their Toast record and hours straight away.
delete from public.memberships where id = 'f4000000-0000-4000-8000-0000000000f3';
select is(
  (select count(*) from public.toast_employees where employee_guid = 'emp-cy')
    + (select count(*) from public.toast_time_entries where employee_guid = 'emp-cy'),
  0::bigint,
  'removing a team member removes their Toast record and hours'
);
select is(
  (select count(*) from public.toast_employees where employee_guid = 'emp-ada')
    + (select count(*) from public.toast_time_entries where employee_guid = 'emp-ada'),
  2::bigint,
  'everyone else keeps theirs'
);

select * from finish();
rollback;
