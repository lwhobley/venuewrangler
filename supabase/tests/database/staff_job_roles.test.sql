-- pgTAP: staff job roles (20261209170000).
-- Venue A1: manager ...004, staff ...005 (bartender), staff ...008 (server, also listed as
-- bartender), staff ...009 (server only). Org B owner ...006 is an outsider.

begin;
select plan(8);

insert into auth.users (id, email) values
  ('00000000-0000-0000-0000-000000000004', 'manager@example.com'),
  ('00000000-0000-0000-0000-000000000005', 'bartender@example.com'),
  ('00000000-0000-0000-0000-000000000006', 'outsider@example.com'),
  ('00000000-0000-0000-0000-000000000008', 'server-bartender@example.com'),
  ('00000000-0000-0000-0000-000000000009', 'server@example.com');

insert into public.organizations (id, name) values
  ('10000000-0000-0000-0000-00000000000a', 'Org A'),
  ('10000000-0000-0000-0000-00000000000b', 'Org B');
insert into public.venues (id, organization_id, name) values
  ('20000000-0000-0000-0000-0000000000a1', '10000000-0000-0000-0000-00000000000a', 'Venue A1');
insert into public.memberships (user_id, organization_id, venue_id, role) values
  ('00000000-0000-0000-0000-000000000004', '10000000-0000-0000-0000-00000000000a', '20000000-0000-0000-0000-0000000000a1', 'venue_manager'),
  ('00000000-0000-0000-0000-000000000005', '10000000-0000-0000-0000-00000000000a', '20000000-0000-0000-0000-0000000000a1', 'staff'),
  ('00000000-0000-0000-0000-000000000008', '10000000-0000-0000-0000-00000000000a', '20000000-0000-0000-0000-0000000000a1', 'staff'),
  ('00000000-0000-0000-0000-000000000009', '10000000-0000-0000-0000-00000000000a', '20000000-0000-0000-0000-0000000000a1', 'staff'),
  ('00000000-0000-0000-0000-000000000006', '10000000-0000-0000-0000-00000000000b', null, 'organization_owner');

-- Staff cannot give themselves roles.
set local role authenticated;
set local "request.jwt.claim.sub" to '00000000-0000-0000-0000-000000000008';
select throws_ok(
  $$ insert into public.employee_hr_profiles (venue_id, user_id, job_roles)
     values ('20000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-000000000008', '{Bartender}') $$,
  '42501', null, 'staff cannot set their own job roles'
);

-- A manager can.
set local "request.jwt.claim.sub" to '00000000-0000-0000-0000-000000000004';
select lives_ok(
  $$ insert into public.employee_hr_profiles (venue_id, user_id, job_title, job_roles) values
       ('20000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-000000000008', 'Server', '{Server,Bartender}'),
       ('20000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-000000000009', 'Server', '{Server}') $$,
  'a manager can set several job roles'
);

select throws_ok(
  $$ update public.employee_hr_profiles set job_roles = array_fill('x'::text, array[11])
     where user_id = '00000000-0000-0000-0000-000000000009' $$,
  '23514', null, 'at most 10 job roles'
);

-- Any venue member can see who holds which roles; outsiders cannot.
set local "request.jwt.claim.sub" to '00000000-0000-0000-0000-000000000005';
select is(
  (select job_roles from public.venue_job_roles('20000000-0000-0000-0000-0000000000a1')
   where user_id = '00000000-0000-0000-0000-000000000008'),
  '{Server,Bartender}'::text[],
  'a staff member can read a teammate''s job roles'
);

set local "request.jwt.claim.sub" to '00000000-0000-0000-0000-000000000006';
select throws_ok(
  $$ select * from public.venue_job_roles('20000000-0000-0000-0000-0000000000a1') $$,
  '42501', null, 'an outsider cannot read the venue''s job roles'
);

-- A bartender shift swap reaches the listed bartender who has never worked one,
-- and not the server who neither holds nor has worked the role.
reset role;
insert into public.shifts (id, venue_id, staff_id, role_label, start_time, end_time) values
  ('30000000-0000-0000-0000-000000000001', '20000000-0000-0000-0000-0000000000a1',
   '00000000-0000-0000-0000-000000000005', 'Bartender', now() + interval '2 days', now() + interval '2 days 6 hours');

set local role authenticated;
set local "request.jwt.claim.sub" to '00000000-0000-0000-0000-000000000005';
insert into public.shift_swaps (id, shift_id) values
  ('50000000-0000-0000-0000-000000000001', '30000000-0000-0000-0000-000000000001');

reset role;
select ok(
  exists (select 1 from public.notification_events
          where data->>'shift_swap_id' = '50000000-0000-0000-0000-000000000001'
            and target_user_id = '00000000-0000-0000-0000-000000000008'),
  'the swap reaches a teammate listed as a bartender'
);
select ok(
  not exists (select 1 from public.notification_events
              where data->>'shift_swap_id' = '50000000-0000-0000-0000-000000000001'
                and target_user_id = '00000000-0000-0000-0000-000000000009'),
  'the swap does not reach a server-only teammate'
);

-- The listed bartender claims it: managers get no new-to-role warning.
set local role authenticated;
set local "request.jwt.claim.sub" to '00000000-0000-0000-0000-000000000008';
update public.shift_swaps set status = 'claimed', accepted_by = '00000000-0000-0000-0000-000000000008'
  where id = '50000000-0000-0000-0000-000000000001';
reset role;
select is(
  (select (data->>'taker_worked_role')::boolean from public.notification_events
   where data->>'shift_swap_id' = '50000000-0000-0000-0000-000000000001'
     and audience = 'venue_managers'),
  true,
  'holding the role counts as covering it for the managers'' warning'
);

select * from finish();
rollback;
