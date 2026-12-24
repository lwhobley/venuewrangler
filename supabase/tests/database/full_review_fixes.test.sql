-- pgTAP for 20270101100000_full_review_fixes.
begin;
select no_plan();

create function pg_temp.u(n int) returns uuid language sql as $$ select ('fa1000000000400080000000000000' || lpad(n::text, 2, '0'))::uuid $$;
create function pg_temp.t(n int) returns uuid language sql as $$ select ('fa6000000000400080000000000000' || lpad(n::text, 2, '0'))::uuid $$;
create function pg_temp.r(n int) returns uuid language sql as $$ select ('fa7000000000400080000000000000' || lpad(n::text, 2, '0'))::uuid $$;
create function pg_temp.venue() returns uuid language sql as $$ select 'fa300000-0000-4000-8000-000000000001'::uuid $$;
insert into auth.users (id, email, email_confirmed_at) select pg_temp.u(n), 'full-review-' || n || '@test.example', now() from generate_series(1, 6) n;
insert into public.organizations (id, name) values ('fa200000-0000-4000-8000-000000000001', 'Review Org');
insert into public.venues (id, organization_id, name, timezone) values (pg_temp.venue(), 'fa200000-0000-4000-8000-000000000001', 'Review Venue', 'America/Chicago');
-- 1 owner, 2 co-owner who is also this venue's manager, 3 to 5 staff, 6 manager
insert into public.memberships (id, user_id, organization_id, venue_id, role) values
  ('fa400000-0000-4000-8000-000000000001', pg_temp.u(1), 'fa200000-0000-4000-8000-000000000001', null, 'organization_owner'),
  ('fa400000-0000-4000-8000-000000000002', pg_temp.u(2), 'fa200000-0000-4000-8000-000000000001', null, 'organization_owner'),
  ('fa400000-0000-4000-8000-000000000012', pg_temp.u(2), 'fa200000-0000-4000-8000-000000000001', pg_temp.venue(), 'venue_manager'),
  ('fa400000-0000-4000-8000-000000000003', pg_temp.u(3), 'fa200000-0000-4000-8000-000000000001', pg_temp.venue(), 'staff'),
  ('fa400000-0000-4000-8000-000000000004', pg_temp.u(4), 'fa200000-0000-4000-8000-000000000001', pg_temp.venue(), 'staff'),
  ('fa400000-0000-4000-8000-000000000005', pg_temp.u(5), 'fa200000-0000-4000-8000-000000000001', pg_temp.venue(), 'staff'),
  ('fa400000-0000-4000-8000-000000000006', pg_temp.u(6), 'fa200000-0000-4000-8000-000000000001', pg_temp.venue(), 'venue_manager');
update public.profiles set display_name = 'Person ' || right(id::text, 1) where id in (select pg_temp.u(n) from generate_series(1, 6) n);
create function pg_temp.act_as(n int) returns void language sql as $$
  select set_config('role', 'authenticated', true), set_config('request.jwt.claim.sub', pg_temp.u(n)::text, true) $$;
grant execute on all functions in schema pg_temp to public;

-- ------------------------------------------------------------------ pay changes
select pg_temp.act_as(1);
insert into public.employee_hr_profiles (venue_id, user_id, preferred_name) values (pg_temp.venue(), pg_temp.u(4), 'Dee');
select is((select count(*)::int from public.audit_log where action like 'hr_profile%'), 0, 'a profile without pay details is not a pay change');
insert into public.employee_hr_profiles (venue_id, user_id, hourly_rate_cents) values (pg_temp.venue(), pg_temp.u(3), 1500);
select is((select metadata from public.audit_log where action = 'hr_profile.insert'),
  jsonb_build_object('user_id', pg_temp.u(3), 'hourly_rate_cents', '{"old": null, "new": 1500}'::jsonb), 'a first wage is recorded, with whose it is, and the owner can see it');
update public.employee_hr_profiles set hourly_rate_cents = 1800, pto_hours = 4 where user_id = pg_temp.u(3);
select is((select metadata from public.audit_log where action = 'hr_profile.update'),
  jsonb_build_object('user_id', pg_temp.u(3), 'hourly_rate_cents', '{"old": 1500, "new": 1800}'::jsonb, 'pto_hours', '{"old": 0, "new": 4}'::jsonb), 'so is a change');
update public.employee_hr_profiles set job_title = 'Bar' where user_id = pg_temp.u(3);
select is((select count(*)::int from public.audit_log where action = 'hr_profile.update'), 1, 'other details are not');

-- ------------------------------------------------------------------ hours and payroll
reset role;
alter table public.time_entries disable trigger user;
insert into public.time_entries (organization_id, venue_id, user_id, clock_in_at, clock_out_at, is_open, breaks, clock_in_lat, clock_in_lng, clock_in_accuracy_m) values
  ('fa200000-0000-4000-8000-000000000001', pg_temp.venue(), pg_temp.u(3), now() - interval '9 hours', now() - interval '1 hour', false, '[]', 1, 1, 5),
  ('fa200000-0000-4000-8000-000000000001', pg_temp.venue(), pg_temp.u(5), now() - interval '5 hours', null, true,
    jsonb_build_array(jsonb_build_object('type', 'unpaid', 'start_at', now() - interval '1 hour', 'end_at', null)), 1, 1, 5);
alter table public.time_entries enable trigger user;
update public.employee_hr_profiles set legal_name = 'Edward Example', hourly_rate_cents = 1600 where user_id = pg_temp.u(5);
insert into public.employee_hr_profiles (venue_id, user_id, legal_name, hourly_rate_cents) values (pg_temp.venue(), pg_temp.u(5), 'Edward Example', 1600)
  on conflict (venue_id, user_id) do nothing;
select pg_temp.act_as(6);
create function pg_temp.fix_punch(p_seen timestamptz) returns jsonb language sql as $$
  select breaks from public.correct_time_entry((select id from public.time_entries where user_id = pg_temp.u(3)), null,
    jsonb_build_array(jsonb_build_object('type', 'unpaid', 'start_at', now() - interval '4 hours', 'end_at', now() - interval '3 hours')), 'forgot to end it', p_seen) $$;
select throws_ok($$ select pg_temp.fix_punch(now() - interval '1 second') $$, 'PT409', null, 'a correction from an old screen is refused');
select is((select jsonb_array_length(pg_temp.fix_punch((select updated_at from public.time_entries where user_id = pg_temp.u(3))))), 1, 'a manager can correct a break on its own');
select pg_temp.act_as(1);
select public.remove_member('fa400000-0000-4000-8000-000000000003');
select pg_temp.act_as(5);
select lives_ok($$ select public.request_account_deletion('leaving') $$, 'an account can be deleted while clocked in');
select throws_ok($$ select * from public.retained_time_review(pg_temp.venue(), now() - interval '1 day', now()) $$, '42501', null, 'kept hours are not for staff');
select pg_temp.act_as(4);
select throws_ok($$ select * from public.time_review_people(pg_temp.venue(), now() - interval '1 day', now()) $$, '42501', null, 'nor is the list of who worked');
select pg_temp.act_as(6);
select results_eq($$ select user_id, display_name, is_member from public.time_review_people(pg_temp.venue(), now() - interval '1 day', now()) $$,
  $$ values (pg_temp.u(3), 'Person 3', false) $$, 'someone removed keeps their name on their hours');
select results_eq($$ select display_name, clock_out_at = now(), (breaks -> 0 ->> 'end_at')::timestamptz = now() from public.retained_time_review(pg_temp.venue(), now() - interval '1 day', now()) $$,
  $$ values ('Edward Example'::text, true, true) $$, 'a deleted account''s hours are listed, ended when it was deleted');
select is((select count(*)::int from public.retained_time_review(pg_temp.venue(), now() - interval '3 days', now() - interval '2 days')), 0, 'for the chosen period only');

-- ------------------------------------------------------------------ removing a co-owner
select pg_temp.act_as(1);
select public.remove_member('fa400000-0000-4000-8000-000000000002');
reset role;
select is((select count(*)::int from public.memberships where user_id = pg_temp.u(2)), 0, 'a removed co-owner keeps no role at a venue');

-- ------------------------------------------------------------------ seating
insert into public.floor_plans (id, organization_id, venue_id, name) values ('fa500000-0000-4000-8000-000000000001', 'fa200000-0000-4000-8000-000000000001', pg_temp.venue(), 'Main');
insert into public.floor_tables (id, organization_id, venue_id, floor_plan_id, label, capacity)
select pg_temp.t(n), 'fa200000-0000-4000-8000-000000000001', pg_temp.venue(), 'fa500000-0000-4000-8000-000000000001', 'T' || n, 4 from generate_series(1, 6) n;
create function pg_temp.book(n int, p_in interval, p_table int) returns void language sql security definer as $$
  insert into public.reservations (id, venue_id, guest_name, party_size, status, reservation_time, duration_minutes)
  values (pg_temp.r(n), pg_temp.venue(), 'G' || n, 2, 'confirmed', now() + p_in, 90);
  insert into public.floor_table_assignments (table_id, reservation_id, hold_type, starts_at, ends_at)
  select pg_temp.t(p_table), pg_temp.r(n), 'reserved', now() + p_in, now() + p_in + interval '90 minutes' where p_table is not null $$;
create function pg_temp.seat(n int, p_table int) returns void language sql as $$
  select public.assign_tables_to_reservation(pg_temp.venue(), array[pg_temp.t(p_table)], pg_temp.r(n), 'seated', now(), now() + interval '90 minutes') $$;
create function pg_temp.ends(n int) returns interval language sql security definer as $$
  select ends_at - now() from public.floor_table_assignments where reservation_id = pg_temp.r(n) and released_at is null $$;
create function pg_temp.st(n int) returns text language sql security definer as $$ select status from public.floor_tables where id = pg_temp.t(n) $$;
grant execute on all functions in schema pg_temp to public;
-- T1: party 1 is ten minutes late and party 2 follows. T2: party 3 is due in fifty minutes.
select pg_temp.book(1, '-10 minutes', 1), pg_temp.book(2, '80 minutes', 1), pg_temp.book(3, '50 minutes', 2), pg_temp.book(4, '-5 minutes', null);
select app_hidden.promote_due_floor_holds();
select pg_temp.act_as(4);
select lives_ok($$ select pg_temp.seat(1, 1) $$, 'a late party is seated at its own table with another booking behind it');
select is(pg_temp.ends(1), interval '80 minutes', 'until that booking');
select throws_ok($$ select pg_temp.seat(4, 2) $$, '23P01', null, 'someone else is still not seated over a coming booking');
select lives_ok($$ select pg_temp.seat(4, 3) $$, 'but can have a free table');

-- Seated by mistake.
update public.reservations set status = 'confirmed' where id = pg_temp.r(1);
select is(pg_temp.st(1), 'reserved', 'a party put back to confirmed keeps its table held');
select is(pg_temp.ends(1), interval '80 minutes', 'for its own time');
update public.reservations set status = 'confirmed' where id = pg_temp.r(4);
select is(pg_temp.st(3) || ' ' || (select status from public.reservations where id = pg_temp.r(4)), 'reserved confirmed', 'also when it had no table before');

-- An hour into a visit, a move needs the time that is left, not another ninety minutes.
reset role;
select pg_temp.book(5, '-60 minutes', 4), pg_temp.book(6, '65 minutes', 5);
update public.reservations set status = 'seated', seated_at = now() - interval '60 minutes' where id = pg_temp.r(5);
select pg_temp.act_as(4);
select lives_ok($$ select public.move_seated_reservation(pg_temp.venue(), array[pg_temp.t(5)], pg_temp.r(5)) $$, 'a party moves to a table booked after it will have left');
select is(pg_temp.ends(5), interval '30 minutes', 'with the rest of its visit');

-- ------------------------------------------------------------------ events and contracts
reset role;
insert into public.crm_beos (id, venue_id, event_name, event_date, guest_count, status) values
  ('fa800000-0000-4000-8000-000000000001', pg_temp.venue(), 'Lunch', now() + interval '10 days', 20, 'confirmed');
select pg_temp.act_as(6);
select throws_ok($$ insert into public.reservations (venue_id, guest_name, party_size, reservation_time, duration_minutes)
  values (pg_temp.venue(), 'Next', 2, now() + interval '10 days 3 hours', 60) $$, '23505', null, 'an event holds its four hours');
update public.reservations set status = 'completed' where beo_id = 'fa800000-0000-4000-8000-000000000001';
select lives_ok($$ insert into public.reservations (venue_id, guest_name, party_size, reservation_time, duration_minutes)
  values (pg_temp.venue(), 'Next', 2, now() + interval '10 days 3 hours', 60) $$, 'until it is marked complete');

insert into public.crm_beos (id, venue_id, event_name, event_date, guest_count, status) values
  ('fa800000-0000-4000-8000-000000000002', pg_temp.venue(), 'Gala', now() + interval '20 days', 80, 'confirmed');
select public.convert_beo_to_contract('fa800000-0000-4000-8000-000000000002');
update public.crm_beos set guest_count = 100, event_date = now() + interval '21 days' where id = 'fa800000-0000-4000-8000-000000000002';
select is((select guest_count || ' ' || (event_date = now() + interval '21 days') from public.crm_contracts where beo_id = 'fa800000-0000-4000-8000-000000000002'), '100 true', 'a draft contract follows its event order');
update public.crm_contracts set status = 'sent' where beo_id = 'fa800000-0000-4000-8000-000000000002';
update public.crm_beos set guest_count = 120 where id = 'fa800000-0000-4000-8000-000000000002';
select is((select guest_count from public.crm_contracts where beo_id = 'fa800000-0000-4000-8000-000000000002'), 100, 'one already sent does not');
insert into public.crm_beos (id, venue_id, event_name, status) values ('fa800000-0000-4000-8000-000000000003', pg_temp.venue(), 'Off', 'cancelled');
select throws_ok($$ select public.convert_beo_to_contract('fa800000-0000-4000-8000-000000000003') $$, '22023', null, 'a cancelled event gets no contract');

-- ------------------------------------------------------------------ inventory count
insert into public.inventory_items (id, venue_id, name, quantity, count_unit) values ('fa900000-0000-4000-8000-000000000001', pg_temp.venue(), 'Old Gin', 1, 'Bottle');
select set_config('test.count', public.inventory_start_count_once(gen_random_uuid(), pg_temp.venue(), 'full')::text, true);
select public.inventory_save_count(current_setting('test.count')::uuid,
  (select jsonb_agg(jsonb_build_object('id', id, 'quantity', 1)) from public.inventory_count_items where count_id = current_setting('test.count')::uuid));
update public.inventory_items set is_active = false where name = 'Old Gin';
select throws_ok($$ select public.inventory_save_count(current_setting('test.count')::uuid, '[]', true) $$, '22023',
  'These items or their locations were made inactive during the count: Old Gin. Make them active again to finish.', 'an inactive item is named');
update public.inventory_items set is_active = true where name = 'Old Gin';
select lives_ok($$ select public.inventory_save_count(current_setting('test.count')::uuid, '[]', true) $$, 'and making it active again is enough');

select * from finish();
rollback;
