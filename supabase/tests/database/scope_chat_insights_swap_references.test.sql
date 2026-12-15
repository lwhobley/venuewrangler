-- pgTAP tests for the chat attachment policies in
-- supabase/migrations/20261214103000_scope_chat_insights_swap_references.sql.
-- The legacy 3-segment rules are covered by review_fixes_db_part3.test.sql (L9); this file covers
-- the all_staff branch, which only works once storage paths are qualified as objects.name.

begin;
select plan(6);

insert into auth.users (id, email) values
  ('00000000-0000-0000-0000-0000000004a1', 'cs-staff1@example.com'),
  ('00000000-0000-0000-0000-0000000004a2', 'cs-staff2@example.com'),
  ('00000000-0000-0000-0000-0000000004b1', 'cs-other-venue@example.com');

insert into public.organizations (id, name) values
  ('10000000-0000-0000-0000-0000000004a1', 'CS Org A'),
  ('10000000-0000-0000-0000-0000000004b1', 'CS Org B');

insert into public.venues (id, organization_id, name) values
  ('20000000-0000-0000-0000-0000000004a1', '10000000-0000-0000-0000-0000000004a1', 'CS Venue A'),
  ('20000000-0000-0000-0000-0000000004b1', '10000000-0000-0000-0000-0000000004b1', 'CS Venue B');

insert into public.memberships (user_id, organization_id, venue_id, role) values
  ('00000000-0000-0000-0000-0000000004a1', '10000000-0000-0000-0000-0000000004a1', '20000000-0000-0000-0000-0000000004a1', 'staff'),
  ('00000000-0000-0000-0000-0000000004a2', '10000000-0000-0000-0000-0000000004a1', '20000000-0000-0000-0000-0000000004a1', 'staff'),
  ('00000000-0000-0000-0000-0000000004b1', '10000000-0000-0000-0000-0000000004b1', '20000000-0000-0000-0000-0000000004b1', 'staff');

-- Every venue gets an All Staff conversation automatically, with no member rows needed: access
-- comes from the venue role. Use Venue A's.
select id as all_staff_id from public.conversations
 where venue_id = '20000000-0000-0000-0000-0000000004a1' and type = 'all_staff' \gset

insert into storage.objects (bucket_id, name) values
  ('chat', '10000000-0000-0000-0000-0000000004a1/20000000-0000-0000-0000-0000000004a1/' || :'all_staff_id' || '/menu.pdf'),
  -- Same conversation, but the path claims Venue B: must not be readable (no cross-venue aliasing).
  ('chat', '10000000-0000-0000-0000-0000000004b1/20000000-0000-0000-0000-0000000004b1/' || :'all_staff_id' || '/alias.pdf');

set local role authenticated;
set local "request.jwt.claim.sub" to '00000000-0000-0000-0000-0000000004a1';

select is(
  (select count(*)::int from storage.objects
    where bucket_id = 'chat' and name like '%/' || :'all_staff_id' || '/menu.pdf'),
  1,
  'venue staff can read an All Staff attachment without a conversation member row'
);

select is(
  (select count(*)::int from storage.objects
    where bucket_id = 'chat' and name like '%/' || :'all_staff_id' || '/alias.pdf'),
  0,
  'an attachment whose path venue differs from the conversation venue is not readable'
);

select lives_ok(
  format($$ insert into storage.objects (bucket_id, name) values
       ('chat', '10000000-0000-0000-0000-0000000004a1/20000000-0000-0000-0000-0000000004a1/%s/photo.jpg') $$, :'all_staff_id'),
  'venue staff can upload to the All Staff conversation'
);

select throws_ok(
  format($$ insert into storage.objects (bucket_id, name) values
       ('chat', '10000000-0000-0000-0000-0000000004b1/20000000-0000-0000-0000-0000000004b1/%s/alias2.jpg') $$, :'all_staff_id'),
  '42501', null,
  'an upload whose path venue differs from the conversation venue is refused'
);

set local "request.jwt.claim.sub" to '00000000-0000-0000-0000-0000000004b1';

select is(
  (select count(*)::int from storage.objects
    where bucket_id = 'chat' and name like '%/' || :'all_staff_id' || '/menu.pdf'),
  0,
  'staff of another organization cannot read the All Staff attachment'
);

select throws_ok(
  format($$ insert into storage.objects (bucket_id, name) values
       ('chat', '10000000-0000-0000-0000-0000000004a1/20000000-0000-0000-0000-0000000004a1/%s/intruder.jpg') $$, :'all_staff_id'),
  '42501', null,
  'staff of another organization cannot upload to the All Staff conversation'
);

reset role;
select * from finish();
rollback;
