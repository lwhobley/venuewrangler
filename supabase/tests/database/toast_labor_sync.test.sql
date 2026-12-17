-- pgTAP for 20261220100000_toast_labor_sync: only people already in the app are kept (existing
-- link, unique exact email, or unique exact full name), people who stop working are removed,
-- unlinking blocks, manager-only reads, the link rules, and the sync lease.

begin;
select plan(22);

insert into auth.users (id, email, email_confirmed_at) values
  ('d1000000-0000-4000-8000-0000000000d1', 'labor-mgr@example.com', now()),
  ('d1000000-0000-4000-8000-0000000000d2', 'ada@example.com', now()),
  ('d1000000-0000-4000-8000-0000000000d3', 'bob@example.com', now()),
  ('d1000000-0000-4000-8000-0000000000d4', 'outsider@example.com', now()),
  ('d1000000-0000-4000-8000-0000000000d5', 'cy-private@example.com', now());
insert into public.profiles (id, display_name) values
  ('d1000000-0000-4000-8000-0000000000d2', 'Ada Lovelace'),
  ('d1000000-0000-4000-8000-0000000000d3', 'Bob Builder'),
  ('d1000000-0000-4000-8000-0000000000d5', 'Cy Young')
on conflict (id) do update set display_name = excluded.display_name;
insert into public.organizations (id, name) values
  ('d2000000-0000-4000-8000-0000000000d1', 'Labor Org');
insert into public.venues (id, organization_id, name, timezone) values
  ('d3000000-0000-4000-8000-0000000000d1', 'd2000000-0000-4000-8000-0000000000d1', 'Labor Venue', 'America/Chicago');
insert into public.memberships (id, user_id, organization_id, venue_id, role) values
  ('d4000000-0000-4000-8000-0000000000d1', 'd1000000-0000-4000-8000-0000000000d1', 'd2000000-0000-4000-8000-0000000000d1', 'd3000000-0000-4000-8000-0000000000d1', 'venue_manager'),
  ('d4000000-0000-4000-8000-0000000000d2', 'd1000000-0000-4000-8000-0000000000d2', 'd2000000-0000-4000-8000-0000000000d1', 'd3000000-0000-4000-8000-0000000000d1', 'staff'),
  ('d4000000-0000-4000-8000-0000000000d3', 'd1000000-0000-4000-8000-0000000000d3', 'd2000000-0000-4000-8000-0000000000d1', 'd3000000-0000-4000-8000-0000000000d1', 'staff'),
  ('d4000000-0000-4000-8000-0000000000d5', 'd1000000-0000-4000-8000-0000000000d5', 'd2000000-0000-4000-8000-0000000000d1', 'd3000000-0000-4000-8000-0000000000d1', 'staff');

insert into public.toast_connections (id, venue_id, api_hostname, client_id, user_access_type, restaurant_guid, encrypted_client_secret)
values ('d5000000-0000-4000-8000-0000000000d1', 'd3000000-0000-4000-8000-0000000000d1', 'ws-api.toasttab.com', 'c', 'TOAST_MACHINE_CLIENT',
        'a1b2c3d4-0000-4000-8000-000000000001', 'v1.iv.ct');

-- 1. Who is kept. Ada matches by email; Cy matches by full name only; the two Bobs share one
-- email (ambiguous); the outsider and the unknown person are not in the app.
select is(
  (select array_agg(g order by g) from unnest(public.toast_apply_roster('d5000000-0000-4000-8000-0000000000d1', $j$[
     {"guid":"emp-ada","first_name":"Ada","last_name":"L","email":"ada@example.com"},
     {"guid":"emp-cy","first_name":"Cy","last_name":"Young","email":null},
     {"guid":"emp-bob-1","first_name":"Bob","last_name":"One","email":"bob@example.com"},
     {"guid":"emp-bob-2","first_name":"Bob","last_name":"Two","email":"bob@example.com"},
     {"guid":"emp-out","first_name":"Out","last_name":"Sider","email":"outsider@example.com"},
     {"guid":"emp-new","first_name":"Brand","last_name":"New","email":"new@example.com"}
   ]$j$::jsonb)) as g),
  array['emp-ada', 'emp-cy'],
  'only people already in the app are kept'
);
select is(
  (select array_agg(employee_guid order by employee_guid) from public.toast_employees),
  array['emp-ada', 'emp-cy'],
  'only kept people are stored'
);
select is(
  (select staff_id from public.toast_employee_mappings where employee_guid = 'emp-cy'),
  'd1000000-0000-4000-8000-0000000000d5'::uuid,
  'a unique full-name match links to the member'
);
select is(
  (select count(*) from public.toast_employee_mappings where staff_id = 'd1000000-0000-4000-8000-0000000000d3'),
  0::bigint,
  'an ambiguous email is not linked'
);
select is(
  (select bool_and(auto_linked) from public.toast_employee_mappings),
  true,
  'the sync marks its links automatic'
);

-- 2. Re-running is stable.
select is(
  array_length(public.toast_apply_roster('d5000000-0000-4000-8000-0000000000d1', $j$[
     {"guid":"emp-ada","first_name":"Ada","last_name":"L","email":"ada@example.com"},
     {"guid":"emp-cy","first_name":"Cy","last_name":"Young","email":null}
   ]$j$::jsonb), 1),
  2,
  'running it again keeps the same people'
);
select is((select count(*) from public.toast_employee_mappings), 2::bigint, 'no duplicate links');

insert into public.toast_time_entries (connection_id, time_entry_guid, employee_guid, business_date, clock_in_at, clock_out_at, regular_hours)
values
  ('d5000000-0000-4000-8000-0000000000d1', 't-ada', 'emp-ada', '2026-12-10', '2026-12-10 17:00+00', '2026-12-10 21:00+00', 4),
  ('d5000000-0000-4000-8000-0000000000d1', 't-cy', 'emp-cy', '2026-12-10', '2026-12-10 17:00+00', '2026-12-10 21:00+00', 4);

-- 3. Cy stopped working: they are no longer offered, so they and their hours are removed.
select is(
  public.toast_apply_roster('d5000000-0000-4000-8000-0000000000d1',
    '[{"guid":"emp-ada","first_name":"Ada","last_name":"L","email":"ada@example.com"}]'::jsonb),
  array['emp-ada'],
  'someone who stopped working is not kept'
);
select is((select count(*) from public.toast_employees where employee_guid = 'emp-cy'), 0::bigint, 'their employee row is gone');
select is((select count(*) from public.toast_employee_mappings where employee_guid = 'emp-cy'), 0::bigint, 'their link is gone');
select is((select count(*) from public.toast_time_entries where employee_guid = 'emp-cy'), 0::bigint, 'their hours are gone');
select is((select count(*) from public.toast_time_entries where employee_guid = 'emp-ada'), 1::bigint, 'everyone else keeps their hours');

-- 4. The sync lease is claimed by one caller at a time.
select is((select count(*) from public.claim_toast_sync('d3000000-0000-4000-8000-0000000000d1')), 1::bigint, 'the first claim gets the lease');
select is((select count(*) from public.claim_toast_sync('d3000000-0000-4000-8000-0000000000d1')), 0::bigint, 'a second claim is refused while it is held');

set local role authenticated;
set local "request.jwt.claim.sub" to 'd1000000-0000-4000-8000-0000000000d1';

-- 5. A manager reads synced data and manages links.
select is((select count(*) from public.toast_time_entries), 1::bigint, 'a manager can read synced hours');
select throws_ok(
  $$ select public.link_toast_employee('d5000000-0000-4000-8000-0000000000d1', 'emp-ada', 'd1000000-0000-4000-8000-0000000000d4') $$,
  '22023', null, 'a person outside the venue cannot be linked'
);
select throws_ok(
  $$ select public.link_toast_employee('d5000000-0000-4000-8000-0000000000d1', 'nope', 'd1000000-0000-4000-8000-0000000000d3') $$,
  'P0002', null, 'an unknown Toast employee is rejected'
);
select lives_ok(
  $$ select public.link_toast_employee('d5000000-0000-4000-8000-0000000000d1', 'emp-ada', null) $$,
  'a manager can unlink'
);
select is(
  (select count(*) from public.toast_employees) + (select count(*) from public.toast_time_entries),
  0::bigint,
  'unlinking removes the person and their hours'
);

-- 6. Unlinked people are blocked from syncing again.
reset role;
select is(
  public.toast_apply_roster('d5000000-0000-4000-8000-0000000000d1',
    '[{"guid":"emp-ada","first_name":"Ada","last_name":"L","email":"ada@example.com"}]'::jsonb),
  '{}'::text[],
  'a blocked employee is not synced again even though they match'
);

-- 7. Staff see nothing and cannot link. A row is stored first, so "nothing" is the policy
-- hiding it and not an empty table.
insert into public.toast_time_entries (connection_id, time_entry_guid, employee_guid, business_date, clock_in_at, clock_out_at, regular_hours)
values ('d5000000-0000-4000-8000-0000000000d1', 't-hidden', 'emp-cy', '2026-12-11', '2026-12-11 17:00+00', '2026-12-11 21:00+00', 4);
set local role authenticated;
set local "request.jwt.claim.sub" to 'd1000000-0000-4000-8000-0000000000d2';
select is((select count(*) from public.toast_time_entries), 0::bigint, 'staff cannot read synced hours');
select throws_ok(
  $$ select public.link_toast_employee('d5000000-0000-4000-8000-0000000000d1', 'emp-ada', null) $$,
  '42501', null, 'staff cannot unlink or link'
);

select * from finish();
rollback;
