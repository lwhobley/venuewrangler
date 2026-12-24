-- pgTAP for audit-3 DB integrity: H1 owner-lock interlock, H2 inventory idempotency,
-- M1/L6 EXECUTE revokes, M2 floor status/assign/merge, M7 uniform PIN denials, L5 bcrypt cost,
-- and M9 coverage for Dec 14/15 RPCs that lacked dedicated tests.

begin;
select plan(37);

insert into auth.users (id, email, email_confirmed_at) values
  ('a1000000-0000-4000-8000-0000000000a1', 'a3-owner-a@example.com', now()),
  ('a1000000-0000-4000-8000-0000000000a2', 'a3-owner-b@example.com', now()),
  ('a1000000-0000-4000-8000-0000000000a3', 'a3-mgr-a@example.com', now()),
  ('a1000000-0000-4000-8000-0000000000b3', 'a3-mgr-b@example.com', now()),
  ('a1000000-0000-4000-8000-0000000000a4', 'a3-staff@example.com', now()),
  ('a1000000-0000-4000-8000-0000000000a5', 'a3-peer-mgr@example.com', now()),
  ('a1000000-0000-4000-8000-0000000000a6', 'a3-two-org@example.com', now());

insert into public.organizations (id, name) values
  ('a2000000-0000-4000-8000-0000000000a1', 'Audit3 Org A'),
  ('a2000000-0000-4000-8000-0000000000b1', 'Audit3 Org B');

insert into public.venues (id, organization_id, name, timezone) values
  ('a3000000-0000-4000-8000-0000000000a1', 'a2000000-0000-4000-8000-0000000000a1', 'Audit3 Venue A', 'America/Chicago'),
  ('a3000000-0000-4000-8000-0000000000b1', 'a2000000-0000-4000-8000-0000000000b1', 'Audit3 Venue B', 'America/Chicago');

insert into public.memberships (id, user_id, organization_id, venue_id, role) values
  ('a4000000-0000-4000-8000-0000000000a1', 'a1000000-0000-4000-8000-0000000000a1', 'a2000000-0000-4000-8000-0000000000a1', null, 'organization_owner'),
  ('a4000000-0000-4000-8000-0000000000a2', 'a1000000-0000-4000-8000-0000000000a2', 'a2000000-0000-4000-8000-0000000000a1', null, 'organization_owner'),
  ('a4000000-0000-4000-8000-0000000000a3', 'a1000000-0000-4000-8000-0000000000a3', 'a2000000-0000-4000-8000-0000000000a1', 'a3000000-0000-4000-8000-0000000000a1', 'venue_manager'),
  ('a4000000-0000-4000-8000-0000000000b3', 'a1000000-0000-4000-8000-0000000000b3', 'a2000000-0000-4000-8000-0000000000b1', 'a3000000-0000-4000-8000-0000000000b1', 'venue_manager'),
  ('a4000000-0000-4000-8000-0000000000a4', 'a1000000-0000-4000-8000-0000000000a4', 'a2000000-0000-4000-8000-0000000000a1', 'a3000000-0000-4000-8000-0000000000a1', 'staff'),
  ('a4000000-0000-4000-8000-0000000000a5', 'a1000000-0000-4000-8000-0000000000a5', 'a2000000-0000-4000-8000-0000000000a1', 'a3000000-0000-4000-8000-0000000000a1', 'venue_manager'),
  ('a4000000-0000-4000-8000-0000000000a6', 'a1000000-0000-4000-8000-0000000000a6', 'a2000000-0000-4000-8000-0000000000a1', 'a3000000-0000-4000-8000-0000000000a1', 'staff'),
  ('a4000000-0000-4000-8000-0000000000b6', 'a1000000-0000-4000-8000-0000000000a6', 'a2000000-0000-4000-8000-0000000000b1', 'a3000000-0000-4000-8000-0000000000b1', 'staff');

-- Inventory stock: venue insert seeds a default area; item insert seeds stock there.
set local role authenticated;
set local "request.jwt.claim.sub" to 'a1000000-0000-4000-8000-0000000000a3';
insert into public.inventory_items (id, venue_id, name, quantity, count_unit, unit_cost_usd)
values ('a7000000-0000-4000-8000-0000000000a1', 'a3000000-0000-4000-8000-0000000000a1', 'A3 Bottle', 2, 'Bottle', 10);
reset role;
set local role authenticated;
set local "request.jwt.claim.sub" to 'a1000000-0000-4000-8000-0000000000b3';
insert into public.inventory_items (id, venue_id, name, quantity, count_unit, unit_cost_usd)
values ('a7000000-0000-4000-8000-0000000000b1', 'a3000000-0000-4000-8000-0000000000b1', 'B3 Bottle', 2, 'Bottle', 10);
reset role;

-- ---------------------------------------------------------------------------
-- H1: all three owner-set paths share org-owners and take it before last-owner work.
-- A live two-session dblink race is not runnable in CI: the postgres role is not a
-- superuser, so dblink requires a password, but local/trust auth never requests one.
-- ---------------------------------------------------------------------------
select ok(
  pg_get_functiondef('public.request_account_deletion(text)'::regprocedure)
    ~ 'pg_advisory_xact_lock\(hashtextextended\(''org-owners:''',
  'request_account_deletion uses org-owners advisory key'
);
select ok(
  pg_get_functiondef('public.change_member_role(uuid, public.app_role)'::regprocedure)
    ~ 'pg_advisory_xact_lock\(hashtextextended\(''org-owners:''',
  'change_member_role uses org-owners advisory key'
);
select ok(
  pg_get_functiondef('public.remove_member(uuid)'::regprocedure)
    ~ 'pg_advisory_xact_lock\(hashtextextended\(''org-owners:''',
  'remove_member uses org-owners advisory key'
);
select ok(
  position('owner-deletion:' in pg_get_functiondef('public.request_account_deletion(text)'::regprocedure)) = 0,
  'request_account_deletion no longer uses owner-deletion key'
);
select ok(
  position('pg_advisory_xact_lock' in pg_get_functiondef('public.request_account_deletion(text)'::regprocedure))
    < position('request_account_deletion_impl' in pg_get_functiondef('public.request_account_deletion(text)'::regprocedure)),
  'request_account_deletion takes org-owners before the sole-owner impl'
);
select ok(
  position('pg_advisory_xact_lock' in pg_get_functiondef('public.change_member_role(uuid, public.app_role)'::regprocedure))
    < position(' for update' in lower(pg_get_functiondef('public.change_member_role(uuid, public.app_role)'::regprocedure))),
  'change_member_role takes org-owners before membership FOR UPDATE'
);
select ok(
  position('pg_advisory_xact_lock' in pg_get_functiondef('public.remove_member(uuid)'::regprocedure))
    < position(' for update' in lower(pg_get_functiondef('public.remove_member(uuid)'::regprocedure))),
  'remove_member takes org-owners before membership FOR UPDATE'
);

-- ---------------------------------------------------------------------------
-- H2: venue-scoped inventory_start_count_once (no cross-tenant UUID claim/oracle).
-- Capture venue A's server id while privileged so later cross-tenant asserts are not
-- blinded by inventory_counts RLS (authenticated only sees its own venue).
-- ---------------------------------------------------------------------------
create temporary table audit3_h2 (venue_a_count_id uuid);
grant all on table audit3_h2 to authenticated;

set local role authenticated;
set local "request.jwt.claim.sub" to 'a1000000-0000-4000-8000-0000000000a3';

select lives_ok(
  $$ select public.inventory_start_count_once(
       'a8000000-0000-4000-8000-0000000000a1',
       'a3000000-0000-4000-8000-0000000000a1',
       'partial'
     ) $$,
  'manager can start an idempotent count'
);
reset role;

insert into audit3_h2 (venue_a_count_id)
select id from public.inventory_counts
 where venue_id = 'a3000000-0000-4000-8000-0000000000a1'
   and client_request_id = 'a8000000-0000-4000-8000-0000000000a1';

select is(
  (select client_request_id from public.inventory_counts
    where venue_id = 'a3000000-0000-4000-8000-0000000000a1'
      and client_request_id = 'a8000000-0000-4000-8000-0000000000a1'),
  'a8000000-0000-4000-8000-0000000000a1'::uuid,
  'client request id is stored separately from the count primary key'
);

select is(
  (select venue_a_count_id = 'a8000000-0000-4000-8000-0000000000a1'::uuid from audit3_h2),
  false,
  'count id is server-generated and distinct from the client request id'
);

set local role authenticated;
set local "request.jwt.claim.sub" to 'a1000000-0000-4000-8000-0000000000a3';
select is(
  public.inventory_start_count_once(
    'a8000000-0000-4000-8000-0000000000a1',
    'a3000000-0000-4000-8000-0000000000a1',
    'partial'
  ),
  (select venue_a_count_id from audit3_h2),
  'retry with the same venue-scoped request returns the same count'
);

-- Foreign venue manager reuses the same request UUID: must create their own count, not 23505.
set local "request.jwt.claim.sub" to 'a1000000-0000-4000-8000-0000000000b3';
select lives_ok(
  $$ select public.inventory_start_count_once(
       'a8000000-0000-4000-8000-0000000000a1',
       'a3000000-0000-4000-8000-0000000000b1',
       'partial'
     ) $$,
  'another venue can reuse the same client request id without cross-tenant collision'
);
reset role;

select is(
  (select count(*)::int from public.inventory_counts
    where client_request_id = 'a8000000-0000-4000-8000-0000000000a1'),
  2,
  'identical client request ids coexist across venues'
);

-- Using another venue's count PK as a request id must not 23505-oracle; it starts a new count.
set local role authenticated;
set local "request.jwt.claim.sub" to 'a1000000-0000-4000-8000-0000000000b3';
select lives_ok(
  format(
    $$ select public.inventory_start_count_once(
         %L::uuid,
         'a3000000-0000-4000-8000-0000000000b1',
         'partial'
       ) $$,
    (select venue_a_count_id from audit3_h2)
  ),
  'reusing a foreign venue count id as request id does not hijack or oracle'
);
reset role;

-- ---------------------------------------------------------------------------
-- M1 / L6: unchecked / legacy RPCs are not executable by authenticated.
-- ---------------------------------------------------------------------------
select ok(
  not has_function_privilege(
    'authenticated',
    'public.save_floor_layout(uuid, uuid, jsonb, jsonb, uuid[])',
    'execute'
  ),
  'authenticated cannot execute unchecked save_floor_layout'
);
select ok(
  has_function_privilege(
    'authenticated',
    'public.save_floor_layout_checked(uuid, uuid, jsonb, jsonb, uuid[], jsonb)',
    'execute'
  ),
  'authenticated can still execute save_floor_layout_checked'
);
select ok(
  has_function_privilege(
    'authenticated',
    'public.inventory_start_count(uuid, text, uuid, uuid, uuid, text)',
    'execute'
  ) and not has_function_privilege(
    'anon',
    'public.inventory_start_count(uuid, text, uuid, uuid, uuid, text)',
    'execute'
  ),
  'published builds before 1.13.1 (10) can still start a count; anonymous callers cannot'
);

-- ---------------------------------------------------------------------------
-- M2: floor status / assign / merge integrity.
-- ---------------------------------------------------------------------------
insert into public.floor_plans (id, organization_id, venue_id, name)
values ('a9000000-0000-4000-8000-0000000000a1', 'a2000000-0000-4000-8000-0000000000a1', 'a3000000-0000-4000-8000-0000000000a1', 'A3 Plan');
insert into public.floor_tables (id, organization_id, venue_id, floor_plan_id, label, capacity, status, is_reservable, x, y, width, height)
values
  ('aa000000-0000-4000-8000-000000000001', 'a2000000-0000-4000-8000-0000000000a1', 'a3000000-0000-4000-8000-0000000000a1', 'a9000000-0000-4000-8000-0000000000a1', 'T1', 4, 'available', true, 0, 0, 1, 1),
  ('aa000000-0000-4000-8000-000000000002', 'a2000000-0000-4000-8000-0000000000a1', 'a3000000-0000-4000-8000-0000000000a1', 'a9000000-0000-4000-8000-0000000000a1', 'T2', 4, 'available', true, 2, 0, 1, 1),
  ('aa000000-0000-4000-8000-000000000003', 'a2000000-0000-4000-8000-0000000000a1', 'a3000000-0000-4000-8000-0000000000a1', 'a9000000-0000-4000-8000-0000000000a1', 'T3', 4, 'seated', true, 4, 0, 1, 1),
  ('aa000000-0000-4000-8000-000000000004', 'a2000000-0000-4000-8000-0000000000a1', 'a3000000-0000-4000-8000-0000000000a1', 'a9000000-0000-4000-8000-0000000000a1', 'T4', 4, 'dirty', true, 6, 0, 1, 1);

insert into public.reservations (id, organization_id, venue_id, guest_name, party_size, status, reservation_time)
values
  ('ab000000-0000-4000-8000-000000000001', 'a2000000-0000-4000-8000-0000000000a1', 'a3000000-0000-4000-8000-0000000000a1', 'Live Guest', 2, 'confirmed', now() + interval '1 hour'),
  ('ab000000-0000-4000-8000-000000000002', 'a2000000-0000-4000-8000-0000000000a1', 'a3000000-0000-4000-8000-0000000000a1', 'Walk-in', 2, 'confirmed', now());

set local role authenticated;
set local "request.jwt.claim.sub" to 'a1000000-0000-4000-8000-0000000000a3';

select throws_ok(
  $$ select public.update_floor_table_status(
       'a3000000-0000-4000-8000-0000000000a1',
       'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
       'available'
     ) $$,
  'P0002',
  null,
  'update_floor_table_status rejects an unknown table id'
);

select lives_ok(
  $$ select public.assign_tables_to_reservation(
       'a3000000-0000-4000-8000-0000000000a1',
       array['aa000000-0000-4000-8000-000000000001']::uuid[],
       'ab000000-0000-4000-8000-000000000001',
       'reserved'
     ) $$,
  'assign succeeds on an available table'
);

select throws_ok(
  $$ select public.assign_tables_to_reservation(
       'a3000000-0000-4000-8000-0000000000a1',
       array['aa000000-0000-4000-8000-000000000003']::uuid[],
       'ab000000-0000-4000-8000-000000000002',
       'seated'
     ) $$,
  '22023',
  null,
  'assign rejects a seated table'
);

-- Active hold must be released when clearing to available.
select lives_ok(
  $$ select public.update_floor_table_status(
       'a3000000-0000-4000-8000-0000000000a1',
       'aa000000-0000-4000-8000-000000000001',
       'available'
     ) $$,
  'clearing a table to available succeeds'
);
select ok(
  exists (
    select 1 from public.floor_table_assignments
    where reservation_id = 'ab000000-0000-4000-8000-000000000001'
      and released_at is not null
  ),
  'available status releases live (non-terminal) reservation assignments'
);

select throws_ok(
  $$ select public.merge_floor_tables(
       'a3000000-0000-4000-8000-0000000000a1',
       array['aa000000-0000-4000-8000-000000000002', 'aa000000-0000-4000-8000-000000000004']::uuid[]
     ) $$,
  '22023',
  null,
  'merge rejects a dirty table'
);

select throws_ok(
  $$ select public.merge_floor_tables(
       'a3000000-0000-4000-8000-0000000000a1',
       array['aa000000-0000-4000-8000-000000000002', 'aa000000-0000-4000-8000-000000000003']::uuid[]
     ) $$,
  '22023',
  null,
  'merge rejects a seated table'
);

select lives_ok(
  $$ select public.merge_floor_tables(
       'a3000000-0000-4000-8000-0000000000a1',
       array['aa000000-0000-4000-8000-000000000001', 'aa000000-0000-4000-8000-000000000002']::uuid[]
     ) $$,
  'merge succeeds for available tables'
);
reset role;

-- ---------------------------------------------------------------------------
-- M7: uniform forbidden messages (no in-venue role/membership oracle).
-- ---------------------------------------------------------------------------
set local role authenticated;
set local "request.jwt.claim.sub" to 'a1000000-0000-4000-8000-0000000000a3';
select throws_ok(
  $$ select public.reset_staff_login_pin(
       'a3000000-0000-4000-8000-0000000000a1',
       'a1000000-0000-4000-8000-0000000000a6'
     ) $$,
  '42501',
  'forbidden',
  'multi-org target gets uniform forbidden'
);
select throws_ok(
  $$ select public.reset_staff_login_pin(
       'a3000000-0000-4000-8000-0000000000a1',
       'a1000000-0000-4000-8000-0000000000a5'
     ) $$,
  '42501',
  'forbidden',
  'peer manager target gets uniform forbidden'
);
select throws_ok(
  $$ select public.reset_staff_login_pin(
       'a3000000-0000-4000-8000-0000000000a1',
       'a1000000-0000-4000-8000-0000000000a1'
     ) $$,
  '42501',
  'forbidden',
  'owner target gets uniform forbidden'
);
select ok(
  public.reset_staff_login_pin(
    'a3000000-0000-4000-8000-0000000000a1',
    'a1000000-0000-4000-8000-0000000000a4'
  ) ~ '^[0-9]{4}$',
  'eligible staff still receives a PIN'
);
reset role;

-- L5: newly issued hashes use cost 10; cost-8 verify path still works.
select ok(
  (select pin_hash like '$2a$10$%' from public.staff_login_pins
    where user_id = 'a1000000-0000-4000-8000-0000000000a4'),
  'new PIN hashes use bcrypt cost 10'
);

update public.staff_login_pins
   set pin_hash = extensions.crypt('4829', extensions.gen_salt('bf', 8))
 where user_id = 'a1000000-0000-4000-8000-0000000000a4';
select is(
  (select outcome from public.verify_staff_login_pin('a3-staff@example.com', '4829')),
  'ok',
  'verify still accepts legacy cost-8 PIN hashes'
);

-- ---------------------------------------------------------------------------
-- M9: Dec 14/15 RPC coverage gaps.
-- ---------------------------------------------------------------------------
-- reconcile_stripe_subscription_state OCC
insert into public.subscriptions (
  organization_id, stripe_customer_id, stripe_subscription_id, stripe_price_id,
  status, last_event_id, last_event_created
) values (
  'a2000000-0000-4000-8000-0000000000a1', 'cus_a3', 'sub_a3', 'price_a3',
  'active', 'evt_a3_1', 100
);
select is(
  public.reconcile_stripe_subscription_state(
    'evt_a3_1', 'cus_a3', 'sub_a3', 'price_a3', 'active',
    null, false, 'evt_a3_1', 100
  ),
  false,
  'reconcile is a no-op when replaying the current event id'
);
select throws_ok(
  $$ select public.reconcile_stripe_subscription_state(
       'evt_stale', 'cus_a3', 'sub_a3', 'price_a3', 'past_due',
       null, false, 'evt_a3_2', 200
     ) $$,
  'PT409',
  null,
  'reconcile raises OCC when expected event id is stale'
);

-- save_floor_layout_checked OCC + checklist date guard + crm_stale_leads created_at fallback
set local role authenticated;
set local "request.jwt.claim.sub" to 'a1000000-0000-4000-8000-0000000000a3';

-- Split the merge so tables are available again for layout checks.
select public.split_floor_tables(
  'a3000000-0000-4000-8000-0000000000a1',
  (select merge_group_id from public.floor_tables
    where id = 'aa000000-0000-4000-8000-000000000001')
);

select throws_ok(
  $$ select public.save_floor_layout_checked(
       'a3000000-0000-4000-8000-0000000000a1',
       'a9000000-0000-4000-8000-0000000000a1',
       '[]'::jsonb,
       jsonb_build_array(jsonb_build_object(
         'id', 'aa000000-0000-4000-8000-000000000001',
         'label', 'T1x', 'shape', 'square', 'capacity', 4,
         'x', 0, 'y', 0, 'width', 1, 'height', 1, 'rotation', 0, 'section', 'main'
       )),
       '{}'::uuid[],
       jsonb_build_array(jsonb_build_object(
         'id', 'aa000000-0000-4000-8000-000000000001',
         'label', 'WRONG', 'shape', 'square', 'capacity', 4,
         'x', 0, 'y', 0, 'width', 1, 'height', 1, 'rotation', 0, 'section', 'main'
       ))
     ) $$,
  'PT409',
  null,
  'save_floor_layout_checked rejects a stale expected snapshot'
);

insert into public.checklist_templates (id, organization_id, venue_id, title, per_person)
values ('ac000000-0000-4000-8000-0000000000c1', 'a2000000-0000-4000-8000-0000000000a1', 'a3000000-0000-4000-8000-0000000000a1', 'A3 Close', false);
insert into public.checklist_template_items (id, template_id, venue_id, label, position)
values ('ac000000-0000-4000-8000-000000000001', 'ac000000-0000-4000-8000-0000000000c1', 'a3000000-0000-4000-8000-0000000000a1', 'Wipe', 1);

select lives_ok(
  format(
    $$ select public.set_checklist_item_check_for_date(
         'ac000000-0000-4000-8000-000000000001',
         true,
         %L::date
       ) $$,
    public.checklist_business_date('ac000000-0000-4000-8000-0000000000c1')
  ),
  'set_checklist_item_check_for_date accepts the current business date'
);
select throws_ok(
  $$ select public.set_checklist_item_check_for_date(
       'ac000000-0000-4000-8000-000000000001',
       true,
       current_date - 3
     ) $$,
  'PT409',
  null,
  'set_checklist_item_check_for_date rejects a stale business date'
);
reset role;

insert into public.crm_leads (id, organization_id, venue_id, full_name, status, last_activity_at)
values (
  'ad000000-0000-4000-8000-000000000001',
  'a2000000-0000-4000-8000-0000000000a1',
  'a3000000-0000-4000-8000-0000000000a1',
  'Stale Lead',
  'new',
  null
);
-- Trigger forces created_at=now() on insert; backdate as a privileged role for the fallback test.
update public.crm_leads
   set created_at = now() - interval '10 days'
 where id = 'ad000000-0000-4000-8000-000000000001';
set local role authenticated;
set local "request.jwt.claim.sub" to 'a1000000-0000-4000-8000-0000000000a3';
select ok(
  exists (
    select 1 from public.crm_stale_leads('a3000000-0000-4000-8000-0000000000a1', 5)
    where id = 'ad000000-0000-4000-8000-000000000001'
  ),
  'crm_stale_leads falls back to created_at when last_activity_at is null'
);
reset role;

select * from finish();
rollback;
