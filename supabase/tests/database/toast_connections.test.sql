-- pgTAP for 20261219100000_toast_connections: manager-only read of the non-secret columns, no
-- client writes, and the hostname constraint.

begin;
select plan(8);

insert into auth.users (id, email, email_confirmed_at) values
  ('d1000000-0000-4000-8000-0000000000c1', 'toast-mgr@example.com', now()),
  ('d1000000-0000-4000-8000-0000000000c2', 'toast-staff@example.com', now());
insert into public.organizations (id, name) values
  ('d2000000-0000-4000-8000-0000000000c1', 'Toast Org');
insert into public.venues (id, organization_id, name, timezone) values
  ('d3000000-0000-4000-8000-0000000000c1', 'd2000000-0000-4000-8000-0000000000c1', 'Toast Venue', 'America/Chicago');
insert into public.memberships (id, user_id, organization_id, venue_id, role) values
  ('d4000000-0000-4000-8000-0000000000c1', 'd1000000-0000-4000-8000-0000000000c1', 'd2000000-0000-4000-8000-0000000000c1', 'd3000000-0000-4000-8000-0000000000c1', 'venue_manager'),
  ('d4000000-0000-4000-8000-0000000000c2', 'd1000000-0000-4000-8000-0000000000c2', 'd2000000-0000-4000-8000-0000000000c1', 'd3000000-0000-4000-8000-0000000000c1', 'staff');

insert into public.toast_connections
  (venue_id, api_hostname, client_id, user_access_type, restaurant_guid, encrypted_client_secret)
values ('d3000000-0000-4000-8000-0000000000c1', 'ws-api.toasttab.com', 'client-1', 'TOAST_MACHINE_CLIENT',
        'a1b2c3d4-0000-4000-8000-000000000001', 'v1.iv.ct');

select is(
  (select organization_id from public.toast_connections),
  'd2000000-0000-4000-8000-0000000000c1'::uuid,
  'the organization is derived from the venue'
);

select throws_ok(
  $$ insert into public.toast_connections (venue_id, api_hostname, client_id, user_access_type, restaurant_guid, encrypted_client_secret)
     values ('d3000000-0000-4000-8000-0000000000c1', 'evil.example.com', 'c', 'TOAST_MACHINE_CLIENT',
             'a1b2c3d4-0000-4000-8000-000000000002', 'x') $$,
  '23514', null, 'a non-toasttab.com hostname is rejected'
);
select throws_ok(
  $$ insert into public.toast_connections (venue_id, api_hostname, client_id, user_access_type, restaurant_guid, encrypted_client_secret)
     values ('d3000000-0000-4000-8000-0000000000c1', 'ws-api.toasttab.com.evil.com', 'c', 'TOAST_MACHINE_CLIENT',
             'a1b2c3d4-0000-4000-8000-000000000002', 'x') $$,
  '23514', null, 'a lookalike hostname is rejected'
);

set local role authenticated;
set local "request.jwt.claim.sub" to 'd1000000-0000-4000-8000-0000000000c1';

select is(
  (select client_id from public.toast_connections),
  'client-1',
  'a venue manager can read the non-secret columns'
);
select throws_ok(
  $$ select encrypted_client_secret from public.toast_connections $$,
  '42501', null, 'not even a manager can select the encrypted secret'
);
select throws_ok(
  $$ update public.toast_connections set client_id = 'x' $$,
  '42501', null, 'a manager cannot write directly'
);

set local "request.jwt.claim.sub" to 'd1000000-0000-4000-8000-0000000000c2';
select is(
  (select count(*) from public.toast_connections),
  0::bigint,
  'staff cannot see the connection'
);
select throws_ok(
  $$ delete from public.toast_connections $$,
  '42501', null, 'staff cannot delete it'
);

select * from finish();
rollback;
