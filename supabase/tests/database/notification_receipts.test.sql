begin;
select plan(7);

insert into auth.users(id,email) values
  ('00000000-0000-0000-0000-000000000011','manager-receipts@example.com'),
  ('00000000-0000-0000-0000-000000000012','staff-receipts@example.com');
insert into public.organizations(id,name) values
  ('10000000-0000-0000-0000-000000000011','Receipt Org');
insert into public.venues(id,organization_id,name) values
  ('20000000-0000-0000-0000-000000000011',
   '10000000-0000-0000-0000-000000000011','Receipt Venue');
insert into public.memberships(user_id,organization_id,venue_id,role) values
  ('00000000-0000-0000-0000-000000000011',
   '10000000-0000-0000-0000-000000000011',
   '20000000-0000-0000-0000-000000000011','venue_manager'),
  ('00000000-0000-0000-0000-000000000012',
   '10000000-0000-0000-0000-000000000011',
   '20000000-0000-0000-0000-000000000011','staff');
insert into public.notification_events(id,venue_id,audience,kind,title,body) values
  ('30000000-0000-0000-0000-000000000011',
   '20000000-0000-0000-0000-000000000011','venue_staff','general','Team','Update');

set local role authenticated;
set local "request.jwt.claim.sub" to '00000000-0000-0000-0000-000000000011';
select lives_ok(
  $$ select public.mark_notification_read_for_me('30000000-0000-0000-0000-000000000011') $$,
  'manager can read a broadcast for themselves'
);
select ok(
  (select read_at is not null from public.notification_feed_for_me(
    '20000000-0000-0000-0000-000000000011') limit 1),
  'manager feed marks the broadcast read'
);

set local "request.jwt.claim.sub" to '00000000-0000-0000-0000-000000000012';
select ok(
  (select read_at is null from public.notification_feed_for_me(
    '20000000-0000-0000-0000-000000000011') limit 1),
  'staff feed remains unread after manager reads the broadcast'
);
select lives_ok(
  $$ select public.mark_notification_read_for_me('30000000-0000-0000-0000-000000000011') $$,
  'staff can read the broadcast for themselves'
);
select ok(
  (select read_at is not null from public.notification_feed_for_me(
    '20000000-0000-0000-0000-000000000011') limit 1),
  'staff feed now marks the broadcast read'
);

reset role;
insert into public.notification_events(venue_id,audience,kind,title,body)
select '20000000-0000-0000-0000-000000000011','venue_staff','general','Broadcast','Update'
from generate_series(1,61);
set local role authenticated;
select is(public.unread_notification_count_for_me('20000000-0000-0000-0000-000000000011'),
  61::bigint, 'counts unread broadcasts beyond the first page and excludes the read one');
set local "request.jwt.claim.sub" to '00000000-0000-0000-0000-000000000013';
select is(public.unread_notification_count_for_me('20000000-0000-0000-0000-000000000011'),
  0::bigint, 'an outsider cannot count venue broadcasts');
select * from finish();
rollback;
