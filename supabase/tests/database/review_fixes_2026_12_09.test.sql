-- pgTAP tests for supabase/migrations/20261209180000_review_fixes_role_oracle_brighthr_punch.sql:
--   1. change_member_role uniform 42501 for foreign membership UUIDs (no scope/role oracle)
--   2. prune_brighthr_stale_employees lease fence and live-mapping protection
--   3. punch_nonce_is_in_flight detection for recently consumed nonces without receipts
begin;
select plan(11);

insert into auth.users (id, email) values
  ('00000000-0000-0000-0000-0000000000d1', 'org-a-owner@example.com'),
  ('00000000-0000-0000-0000-0000000000d2', 'org-a-staff@example.com'),
  ('00000000-0000-0000-0000-0000000000d3', 'org-b-manager@example.com');

insert into public.organizations (id, name) values
  ('10000000-0000-0000-0000-0000000000d1', 'Org A'),
  ('10000000-0000-0000-0000-0000000000d2', 'Org B');

insert into public.venues (id, organization_id, name) values
  ('20000000-0000-0000-0000-0000000000d1', '10000000-0000-0000-0000-0000000000d1', 'Venue A'),
  ('20000000-0000-0000-0000-0000000000d2', '10000000-0000-0000-0000-0000000000d2', 'Venue B');

insert into public.memberships (id, user_id, organization_id, venue_id, role) values
  ('40000000-0000-0000-0000-0000000000d1', '00000000-0000-0000-0000-0000000000d1', '10000000-0000-0000-0000-0000000000d1', null, 'organization_owner'),
  ('40000000-0000-0000-0000-0000000000d2', '00000000-0000-0000-0000-0000000000d2', '10000000-0000-0000-0000-0000000000d1', '20000000-0000-0000-0000-0000000000d1', 'staff'),
  ('40000000-0000-0000-0000-0000000000d3', '00000000-0000-0000-0000-0000000000d3', '10000000-0000-0000-0000-0000000000d2', '20000000-0000-0000-0000-0000000000d2', 'venue_manager');

-- 1. Cross-tenant caller receives uniform 42501 regardless of target role/scope/existence.
set local role authenticated;
set local "request.jwt.claim.sub" to '00000000-0000-0000-0000-0000000000d3';

select throws_ok(
  $$ select public.change_member_role('40000000-0000-0000-0000-0000000000ff', 'staff') $$,
  '42501', 'forbidden',
  'missing membership UUID raises uniform 42501'
);

select throws_ok(
  $$ select public.change_member_role('40000000-0000-0000-0000-0000000000d1', 'staff') $$,
  '42501', 'forbidden',
  'foreign org-level membership raises uniform 42501 instead of role_not_allowed'
);

select throws_ok(
  $$ select public.change_member_role('40000000-0000-0000-0000-0000000000d2', 'staff') $$,
  '42501', 'forbidden',
  'foreign venue membership with matching role raises uniform 42501 instead of no-op success'
);

reset role;

-- 2. BrightHR lease-fenced stale employee pruning.
insert into public.brighthr_connections
  (id, organization_id, venue_id, client_id, encrypted_client_secret, status, next_sync_at)
values
  ('30000000-0000-0000-0000-0000000000d1', '10000000-0000-0000-0000-0000000000d1',
   '20000000-0000-0000-0000-0000000000d1', 'client-d1', 'v1.enc', 'connected', now() - interval '1 minute');

insert into public.brighthr_employees
  (connection_id, external_employee_id, given_name, synced_at)
values
  ('30000000-0000-0000-0000-0000000000d1', 'stale-linked', 'Linked Person', now() - interval '2 hours'),
  ('30000000-0000-0000-0000-0000000000d1', 'stale-unlinked', 'Old Person', now() - interval '2 hours'),
  ('30000000-0000-0000-0000-0000000000d1', 'fresh-unlinked', 'New Person', now());

insert into public.brighthr_employee_mappings
  (connection_id, external_employee_id, staff_id)
values
  ('30000000-0000-0000-0000-0000000000d1', 'stale-linked', '00000000-0000-0000-0000-0000000000d2');

set local role service_role;
select is(
  (select count(*)::int from public.claim_brighthr_sync_lease(1, '30000000-0000-0000-0000-0000000000d1')),
  1, 'worker claims BrightHR lease'
);

select throws_ok(
  $$ select public.prune_brighthr_stale_employees(
       '30000000-0000-0000-0000-0000000000d1', now(), now() - interval '1 hour') $$,
  '55000', 'BrightHR sync lease lost',
  'stale-employee prune rejects wrong lease'
);

select lives_ok(
  $$ select public.prune_brighthr_stale_employees(
       '30000000-0000-0000-0000-0000000000d1',
       (select sync_lease_until from public.brighthr_connections where id = '30000000-0000-0000-0000-0000000000d1'),
       now() - interval '1 hour') $$,
  'lease owner prunes stale unlinked employees'
);

select results_eq(
  $$ select external_employee_id from public.brighthr_employees
     where connection_id = '30000000-0000-0000-0000-0000000000d1'
     order by external_employee_id $$,
  $$ values ('fresh-unlinked'::text), ('stale-linked'::text) $$,
  'prune deletes only stale unlinked employees and preserves linked and fresh rows'
);

-- 3. In-flight punch nonce detection.
select lives_ok(
  $$ select public.issue_punch_nonce('00000000-0000-0000-0000-0000000000d2', repeat('c', 64)) $$,
  'issue punch nonce'
);
select is(
  (select public.punch_nonce_is_in_flight('00000000-0000-0000-0000-0000000000d2', repeat('c', 64))),
  false,
  'unconsumed nonce is not in flight'
);
-- Consume and check in separate statements: punch_nonce_is_in_flight is STABLE, so inside
-- the consuming statement it would still see the nonce as unconsumed.
select ok(
  public.consume_punch_nonce('00000000-0000-0000-0000-0000000000d2', repeat('c', 64)),
  'consume punch nonce'
);
select is(
  public.punch_nonce_is_in_flight('00000000-0000-0000-0000-0000000000d2', repeat('c', 64)),
  true,
  'recently consumed nonce without receipt is reported in flight'
);
reset role;

select * from finish();
rollback;
