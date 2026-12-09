-- pgTAP: live shared checklist checks (20261209012943).
-- Venue A1: manager ...004, staff ...005, staff ...008. Org B owner ...006 is an outsider.

begin;
select plan(11);

insert into auth.users (id, email) values
  ('00000000-0000-0000-0000-000000000004', 'manager@example.com'),
  ('00000000-0000-0000-0000-000000000005', 'staff-1@example.com'),
  ('00000000-0000-0000-0000-000000000006', 'outsider@example.com'),
  ('00000000-0000-0000-0000-000000000008', 'staff-2@example.com');

insert into public.organizations (id, name) values
  ('10000000-0000-0000-0000-00000000000a', 'Org A'),
  ('10000000-0000-0000-0000-00000000000b', 'Org B');
insert into public.venues (id, organization_id, name) values
  ('20000000-0000-0000-0000-0000000000a1', '10000000-0000-0000-0000-00000000000a', 'Venue A1');
insert into public.memberships (user_id, organization_id, venue_id, role) values
  ('00000000-0000-0000-0000-000000000004', '10000000-0000-0000-0000-00000000000a', '20000000-0000-0000-0000-0000000000a1', 'venue_manager'),
  ('00000000-0000-0000-0000-000000000005', '10000000-0000-0000-0000-00000000000a', '20000000-0000-0000-0000-0000000000a1', 'staff'),
  ('00000000-0000-0000-0000-000000000008', '10000000-0000-0000-0000-00000000000a', '20000000-0000-0000-0000-0000000000a1', 'staff'),
  ('00000000-0000-0000-0000-000000000006', '10000000-0000-0000-0000-00000000000b', null, 'organization_owner');

insert into public.checklist_templates (id, organization_id, venue_id, title, per_person) values
  ('30000000-0000-0000-0000-000000000001', '10000000-0000-0000-0000-00000000000a', '20000000-0000-0000-0000-0000000000a1', 'Closing', false),
  ('30000000-0000-0000-0000-000000000002', '10000000-0000-0000-0000-00000000000a', '20000000-0000-0000-0000-0000000000a1', 'Silverware', true);
insert into public.checklist_template_items (id, template_id, venue_id, label, position) values
  ('40000000-0000-0000-0000-000000000001', '30000000-0000-0000-0000-000000000001', '20000000-0000-0000-0000-0000000000a1', 'Wipe tables', 1),
  ('40000000-0000-0000-0000-000000000002', '30000000-0000-0000-0000-000000000002', '20000000-0000-0000-0000-0000000000a1', 'Roll 25', 1);

-- Shared: staff 1 checks, staff 2 sees it and can uncheck it.
set local role authenticated;
set local "request.jwt.claim.sub" to '00000000-0000-0000-0000-000000000005';
select lives_ok(
  $$ select public.set_checklist_item_check('40000000-0000-0000-0000-000000000001', true) $$,
  'staff can check a shared item'
);
select lives_ok(
  $$ select public.set_checklist_item_check('40000000-0000-0000-0000-000000000001', true) $$,
  'checking twice is idempotent'
);

set local "request.jwt.claim.sub" to '00000000-0000-0000-0000-000000000008';
select is(
  (select count(*)::int from public.checklist_item_checks
   where item_id = '40000000-0000-0000-0000-000000000001'),
  1, 'a coworker sees the shared check'
);
select is(
  (select checked_by from public.checklist_item_checks
   where item_id = '40000000-0000-0000-0000-000000000001'),
  '00000000-0000-0000-0000-000000000005'::uuid, 'the check records who ticked it'
);
select lives_ok(
  $$ select public.set_checklist_item_check('40000000-0000-0000-0000-000000000001', false) $$,
  'a coworker can uncheck a shared item'
);
select is(
  (select count(*)::int from public.checklist_item_checks
   where item_id = '40000000-0000-0000-0000-000000000001'),
  0, 'the uncheck is shared too'
);

-- Per-person: each server's check is their own.
select lives_ok(
  $$ select public.set_checklist_item_check('40000000-0000-0000-0000-000000000002', true) $$,
  'staff 2 checks their own silverware'
);
set local "request.jwt.claim.sub" to '00000000-0000-0000-0000-000000000005';
select is(
  (select count(*)::int from public.checklist_item_checks
   where item_id = '40000000-0000-0000-0000-000000000002'),
  0, 'staff 1 does not see staff 2''s per-person check'
);

set local "request.jwt.claim.sub" to '00000000-0000-0000-0000-000000000004';
select is(
  (select count(*)::int from public.checklist_item_checks
   where item_id = '40000000-0000-0000-0000-000000000002'),
  1, 'a manager sees every server''s per-person check'
);

-- No direct writes, and outsiders are refused.
set local "request.jwt.claim.sub" to '00000000-0000-0000-0000-000000000005';
select throws_ok(
  $$ insert into public.checklist_item_checks
       (organization_id, venue_id, template_id, item_id, business_date)
     values ('10000000-0000-0000-0000-00000000000a', '20000000-0000-0000-0000-0000000000a1',
             '30000000-0000-0000-0000-000000000001', '40000000-0000-0000-0000-000000000001',
             current_date) $$,
  '42501', null, 'checks cannot be written directly'
);

set local "request.jwt.claim.sub" to '00000000-0000-0000-0000-000000000006';
select throws_ok(
  $$ select public.set_checklist_item_check('40000000-0000-0000-0000-000000000001', true) $$,
  '42501', null, 'a non-member cannot check an item'
);

select * from finish();
rollback;
