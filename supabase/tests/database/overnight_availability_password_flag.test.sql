-- pgTAP tests for supabase/migrations/20261210100000_overnight_availability_password_flag.sql
begin;
select plan(9);

insert into auth.users (id, email, encrypted_password, raw_app_meta_data, raw_user_meta_data) values
  ('00000000-0000-0000-0000-0000000000d1', 'overnight-staff@example.com', 'hash-1', '{}', '{}'),
  ('00000000-0000-0000-0000-0000000000d2', 'flagged-staff@example.com', 'hash-start',
   '{"provider": "email", "must_change_password": true}', '{"must_change_password": true}');

insert into public.organizations (id, name) values
  ('10000000-0000-0000-0000-0000000000d1', 'Org Overnight');
insert into public.venues (id, organization_id, name) values
  ('20000000-0000-0000-0000-0000000000d1', '10000000-0000-0000-0000-0000000000d1', 'Late Venue');
insert into public.memberships (user_id, organization_id, venue_id, role) values
  ('00000000-0000-0000-0000-0000000000d1', '10000000-0000-0000-0000-0000000000d1',
   '20000000-0000-0000-0000-0000000000d1', 'staff');

set local role authenticated;
set local "request.jwt.claim.sub" to '00000000-0000-0000-0000-0000000000d1';

select lives_ok(
  $$ insert into public.staff_availability
       (venue_id, availability_date, status, start_minute, end_minute)
     values ('20000000-0000-0000-0000-0000000000d1', '2026-12-18', 'available', 1380, 1470) $$,
  'an overnight window (11 PM - 12:30 AM) is accepted'
);

select throws_ok(
  $$ insert into public.staff_availability
       (venue_id, availability_date, status, start_minute, end_minute)
     values ('20000000-0000-0000-0000-0000000000d1', '2026-12-19', 'available', 600, 2100) $$,
  '23514', null,
  'a window longer than 24 hours is rejected'
);

select throws_ok(
  $$ insert into public.staff_availability
       (venue_id, availability_date, status, start_minute, end_minute)
     values ('20000000-0000-0000-0000-0000000000d1', '2026-12-20', 'available', 1380, 2881) $$,
  '23514', null,
  'an end past midnight of the next day is rejected'
);

select throws_ok(
  $$ insert into public.staff_availability
       (venue_id, availability_date, status, start_minute, end_minute)
     values ('20000000-0000-0000-0000-0000000000d1', '2026-12-21', 'available', 1020, 540) $$,
  '23514', null,
  'a reversed window is still rejected'
);

reset role;

select hasnt_index(
  'public', 'staff_availability', 'staff_availability_venue_user_date_idx',
  'the duplicate (venue_id, user_id, availability_date) index is gone'
);

-- Changing something other than the password keeps the flag.
update auth.users set email = 'flagged-staff+1@example.com'
 where id = '00000000-0000-0000-0000-0000000000d2';
select is(
  (select (raw_app_meta_data ->> 'must_change_password')::boolean from auth.users
    where id = '00000000-0000-0000-0000-0000000000d2'),
  true,
  'the flag survives updates that do not change the password'
);

update auth.users set encrypted_password = 'hash-chosen'
 where id = '00000000-0000-0000-0000-0000000000d2';
select ok(
  (select not (raw_app_meta_data ? 'must_change_password') from auth.users
    where id = '00000000-0000-0000-0000-0000000000d2'),
  'changing the password clears the app_metadata flag'
);
select ok(
  (select not (raw_user_meta_data ? 'must_change_password') from auth.users
    where id = '00000000-0000-0000-0000-0000000000d2'),
  'changing the password clears the legacy user_metadata flag'
);
select is(
  (select raw_app_meta_data ->> 'provider' from auth.users
    where id = '00000000-0000-0000-0000-0000000000d2'),
  'email',
  'other app_metadata is left alone'
);

select * from finish();
rollback;
