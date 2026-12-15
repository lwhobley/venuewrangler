-- pgTAP tests for supabase/migrations/20261215100000_owner_lock_pin_order_chat_org.sql
begin;
select plan(8);

insert into auth.users (id, email) values
  ('00000000-0000-0000-0000-0000000005a1', 'olc-manager@example.com'),
  ('00000000-0000-0000-0000-0000000005a2', 'olc-two-orgs@example.com'),
  ('00000000-0000-0000-0000-0000000005a3', 'olc-staff@example.com');

insert into public.organizations (id, name) values
  ('10000000-0000-0000-0000-0000000005a1', 'OLC Org A'),
  ('10000000-0000-0000-0000-0000000005b1', 'OLC Org B');

insert into public.venues (id, organization_id, name) values
  ('20000000-0000-0000-0000-0000000005a1', '10000000-0000-0000-0000-0000000005a1', 'OLC Venue A'),
  ('20000000-0000-0000-0000-0000000005b1', '10000000-0000-0000-0000-0000000005b1', 'OLC Venue B');

insert into public.memberships (user_id, organization_id, venue_id, role) values
  ('00000000-0000-0000-0000-0000000005a1', '10000000-0000-0000-0000-0000000005a1', '20000000-0000-0000-0000-0000000005a1', 'venue_manager'),
  ('00000000-0000-0000-0000-0000000005a2', '10000000-0000-0000-0000-0000000005a1', '20000000-0000-0000-0000-0000000005a1', 'staff'),
  ('00000000-0000-0000-0000-0000000005a2', '10000000-0000-0000-0000-0000000005b1', '20000000-0000-0000-0000-0000000005b1', 'venue_manager'),
  ('00000000-0000-0000-0000-0000000005a3', '10000000-0000-0000-0000-0000000005a1', '20000000-0000-0000-0000-0000000005a1', 'staff');

-- 1. Owner changes take the per-organization lock (the race itself needs two sessions).
select ok(
  pg_get_functiondef('public.change_member_role(uuid, public.app_role)'::regprocedure)
    ~ 'pg_advisory_xact_lock\(hashtextextended\(''org-owners:''',
  'change_member_role serializes owner changes per organization'
);
select ok(
  pg_get_functiondef('public.remove_member(uuid)'::regprocedure)
    ~ 'pg_advisory_xact_lock\(hashtextextended\(''org-owners:''',
  'remove_member serializes owner changes per organization'
);
select ok(
  pg_get_functiondef('public.request_account_deletion(text)'::regprocedure)
    ~ 'pg_advisory_xact_lock\(hashtextextended\(''org-owners:''',
  'request_account_deletion shares the org-owners lock'
);

-- 2. A multi-organization target is uniformly forbidden (no distinct oracle message).
set local role authenticated;
set local "request.jwt.claim.sub" to '00000000-0000-0000-0000-0000000005a1';
select throws_ok(
  $$ select public.reset_staff_login_pin('20000000-0000-0000-0000-0000000005a1', '00000000-0000-0000-0000-0000000005a2') $$,
  '42501', 'forbidden',
  'a PIN reset for someone in another organization is uniformly forbidden'
);
select ok(
  public.reset_staff_login_pin('20000000-0000-0000-0000-0000000005a1', '00000000-0000-0000-0000-0000000005a3') ~ '^[0-9]{4}$',
  'a single-organization staff member still gets a PIN'
);
reset role;

-- 3. Chat uploads must use the venue's own organization in the path, and a real file name.
select id as all_staff_id from public.conversations
 where venue_id = '20000000-0000-0000-0000-0000000005a1' and type = 'all_staff' \gset

set local role authenticated;
set local "request.jwt.claim.sub" to '00000000-0000-0000-0000-0000000005a3';
select lives_ok(
  format($$ insert into storage.objects (bucket_id, name) values
       ('chat', '10000000-0000-0000-0000-0000000005a1/20000000-0000-0000-0000-0000000005a1/%s/menu.pdf') $$, :'all_staff_id'),
  'an upload under the venue''s own organization is allowed'
);
select throws_ok(
  format($$ insert into storage.objects (bucket_id, name) values
       ('chat', '10000000-0000-0000-0000-0000000005b1/20000000-0000-0000-0000-0000000005a1/%s/menu2.pdf') $$, :'all_staff_id'),
  '42501', null,
  'an upload claiming another organization in the path is refused'
);
select throws_ok(
  format($$ insert into storage.objects (bucket_id, name) values
       ('chat', '10000000-0000-0000-0000-0000000005a1/20000000-0000-0000-0000-0000000005a1/%s/..') $$, :'all_staff_id'),
  '42501', null,
  'a ".." file name is refused'
);
reset role;

select * from finish();
rollback;
