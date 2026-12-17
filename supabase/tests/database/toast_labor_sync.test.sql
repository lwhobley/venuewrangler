-- pgTAP for 20261220100000_toast_labor_sync: manager-only reads, the link rules, exact-email
-- auto-link, the sync lease, and unlinking when a member leaves.

begin;
select plan(16);

insert into auth.users (id, email, email_confirmed_at) values
  ('d1000000-0000-4000-8000-0000000000d1', 'labor-mgr@example.com', now()),
  ('d1000000-0000-4000-8000-0000000000d2', 'ada@example.com', now()),
  ('d1000000-0000-4000-8000-0000000000d3', 'bob@example.com', now()),
  ('d1000000-0000-4000-8000-0000000000d4', 'outsider@example.com', now());
insert into public.organizations (id, name) values
  ('d2000000-0000-4000-8000-0000000000d1', 'Labor Org');
insert into public.venues (id, organization_id, name, timezone) values
  ('d3000000-0000-4000-8000-0000000000d1', 'd2000000-0000-4000-8000-0000000000d1', 'Labor Venue', 'America/Chicago');
insert into public.memberships (id, user_id, organization_id, venue_id, role) values
  ('d4000000-0000-4000-8000-0000000000d1', 'd1000000-0000-4000-8000-0000000000d1', 'd2000000-0000-4000-8000-0000000000d1', 'd3000000-0000-4000-8000-0000000000d1', 'venue_manager'),
  ('d4000000-0000-4000-8000-0000000000d2', 'd1000000-0000-4000-8000-0000000000d2', 'd2000000-0000-4000-8000-0000000000d1', 'd3000000-0000-4000-8000-0000000000d1', 'staff'),
  ('d4000000-0000-4000-8000-0000000000d3', 'd1000000-0000-4000-8000-0000000000d3', 'd2000000-0000-4000-8000-0000000000d1', 'd3000000-0000-4000-8000-0000000000d1', 'staff');

insert into public.toast_connections (id, venue_id, api_hostname, client_id, user_access_type, restaurant_guid, encrypted_client_secret)
values ('d5000000-0000-4000-8000-0000000000d1', 'd3000000-0000-4000-8000-0000000000d1', 'ws-api.toasttab.com', 'c', 'TOAST_MACHINE_CLIENT',
        'a1b2c3d4-0000-4000-8000-000000000001', 'v1.iv.ct');

insert into public.toast_employees (connection_id, employee_guid, first_name, email, deleted) values
  ('d5000000-0000-4000-8000-0000000000d1', 'emp-ada', 'Ada', 'ada@example.com', false),
  ('d5000000-0000-4000-8000-0000000000d1', 'emp-bob-1', 'Bob', 'bob@example.com', false),
  ('d5000000-0000-4000-8000-0000000000d1', 'emp-bob-2', 'Bob duplicate', 'bob@example.com', false),
  ('d5000000-0000-4000-8000-0000000000d1', 'emp-out', 'Outsider', 'outsider@example.com', false),
  ('d5000000-0000-4000-8000-0000000000d1', 'emp-gone', 'Gone', 'ada@example.com', true);
insert into public.toast_time_entries (connection_id, time_entry_guid, employee_guid, business_date, clock_in_at, clock_out_at, regular_hours)
values ('d5000000-0000-4000-8000-0000000000d1', 't1', 'emp-ada', '2026-12-10', '2026-12-10 17:00+00', '2026-12-10 21:00+00', 4);

-- 1. Auto-link: Ada matches exactly one employee and one member. Bob matches two Toast
-- employees (ambiguous), the outsider is not a member, and a deleted employee never links.
select is(public.toast_auto_link('d5000000-0000-4000-8000-0000000000d1'), 1, 'only the unambiguous email match is linked');
select is(
  (select employee_guid from public.toast_employee_mappings where staff_id = 'd1000000-0000-4000-8000-0000000000d2'),
  'emp-ada', 'Ada is linked to her Toast employee'
);
select is(
  (select auto_linked from public.toast_employee_mappings where employee_guid = 'emp-ada'),
  true, 'the link is marked automatic'
);
select is(
  (select count(*) from public.toast_employee_mappings where staff_id = 'd1000000-0000-4000-8000-0000000000d3'),
  0::bigint, 'an ambiguous email is left for a manager'
);
select is(public.toast_auto_link('d5000000-0000-4000-8000-0000000000d1'), 0, 'running it again links nothing new');

-- 2. The sync lease is claimed by one caller at a time.
select is((select count(*) from public.claim_toast_sync('d3000000-0000-4000-8000-0000000000d1')), 1::bigint, 'the first claim gets the lease');
select is((select count(*) from public.claim_toast_sync('d3000000-0000-4000-8000-0000000000d1')), 0::bigint, 'a second claim is refused while it is held');

set local role authenticated;
set local "request.jwt.claim.sub" to 'd1000000-0000-4000-8000-0000000000d1';

-- 3. A manager reads synced data and links by hand.
select is((select count(*) from public.toast_time_entries), 1::bigint, 'a manager can read synced hours');
select lives_ok(
  $$ select public.link_toast_employee('d5000000-0000-4000-8000-0000000000d1', 'emp-bob-1', 'd1000000-0000-4000-8000-0000000000d3') $$,
  'a manager can link a venue member'
);
select throws_ok(
  $$ select public.link_toast_employee('d5000000-0000-4000-8000-0000000000d1', 'emp-out', 'd1000000-0000-4000-8000-0000000000d4') $$,
  '22023', null, 'a person outside the venue cannot be linked'
);
select throws_ok(
  $$ select public.link_toast_employee('d5000000-0000-4000-8000-0000000000d1', 'nope', 'd1000000-0000-4000-8000-0000000000d3') $$,
  'P0002', null, 'an unknown Toast employee is rejected'
);
select lives_ok(
  $$ select public.link_toast_employee('d5000000-0000-4000-8000-0000000000d1', 'emp-bob-1', null) $$,
  'a manager can unlink'
);

-- 4. Staff see nothing and cannot link.
set local "request.jwt.claim.sub" to 'd1000000-0000-4000-8000-0000000000d2';
select is((select count(*) from public.toast_time_entries), 0::bigint, 'staff cannot read synced hours');
select throws_ok(
  $$ select public.link_toast_employee('d5000000-0000-4000-8000-0000000000d1', 'emp-ada', 'd1000000-0000-4000-8000-0000000000d2') $$,
  '42501', null, 'staff cannot link'
);
select throws_ok($$ delete from public.toast_time_entries $$, '42501', null, 'staff cannot delete hours');

-- 5. Removing a member from the venue unlinks them.
reset role;
delete from public.memberships where id = 'd4000000-0000-4000-8000-0000000000d2';
select is(
  (select count(*) from public.toast_employee_mappings where staff_id = 'd1000000-0000-4000-8000-0000000000d2'),
  0::bigint, 'a removed member is unlinked'
);

select * from finish();
rollback;
