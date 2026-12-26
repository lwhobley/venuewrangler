-- pgTAP for 20270102100000_priority_review_fixes.
begin;
select no_plan();

create function pg_temp.u(n int) returns uuid language sql as $$ select ('fa1000000000400080000000000000' || lpad(n::text, 2, '0'))::uuid $$;
create function pg_temp.t(n int) returns uuid language sql as $$ select ('fa6000000000400080000000000000' || lpad(n::text, 2, '0'))::uuid $$;
create function pg_temp.r(n int) returns uuid language sql as $$ select ('fa7000000000400080000000000000' || lpad(n::text, 2, '0'))::uuid $$;
create function pg_temp.venue() returns uuid language sql as $$ select 'fa300000-0000-4000-8000-000000000001'::uuid $$;
insert into auth.users (id, email, email_confirmed_at) select pg_temp.u(n), 'priority-fix-' || n || '@test.example', now() from generate_series(1, 8) n;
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

-- ------------------------------------------------------------------ hours and payroll
reset role;
alter table public.time_entries disable trigger user;
insert into public.time_entries (organization_id, venue_id, user_id, clock_in_at, clock_out_at, is_open, breaks, clock_in_lat, clock_in_lng, clock_in_accuracy_m) values
  ('fa200000-0000-4000-8000-000000000001', pg_temp.venue(), pg_temp.u(3), now() - interval '9 hours', now() - interval '1 hour', false, '[]', 1, 1, 5),
  ('fa200000-0000-4000-8000-000000000001', pg_temp.venue(), pg_temp.u(5), now() - interval '5 hours', null, true,
    jsonb_build_array(jsonb_build_object('type', 'unpaid', 'start_at', now() - interval '1 hour', 'end_at', null)), 1, 1, 5);
alter table public.time_entries enable trigger user;
select pg_temp.act_as(1);
insert into public.employee_hr_profiles (venue_id, user_id, legal_name, hourly_rate_cents) values (pg_temp.venue(), pg_temp.u(5), 'Edward Example', 1600);
select pg_temp.act_as(6);
create function pg_temp.fix_punch(p_seen timestamptz) returns jsonb language sql as $$
  select breaks from public.correct_time_entry((select id from public.time_entries where user_id = pg_temp.u(3)), null,
    jsonb_build_array(jsonb_build_object('type', 'unpaid', 'start_at', now() - interval '4 hours', 'end_at', now() - interval '3 hours')), 'forgot to end it', p_seen) $$;
select throws_ok($$ select pg_temp.fix_punch(now() - interval '1 second') $$, 'PT409', null, 'a correction from an old screen is refused');
select is((select jsonb_array_length(pg_temp.fix_punch((select updated_at from public.time_entries where user_id = pg_temp.u(3))))), 1, 'a manager can correct a break on its own');
-- A waiting invitation would let someone who was removed straight back in.
select pg_temp.act_as(1);
insert into public.invites (venue_id, email, role) values
  (pg_temp.venue(), 'Priority-Fix-3@test.example', 'venue_manager'), (pg_temp.venue(), 'priority-fix-4@test.example', 'supervisor');
select pg_temp.act_as(6);
select throws_ok($$ update public.invites set status = 'revoked' where role = 'venue_manager' $$, '42501', null, 'a manager still cannot withdraw a manager invitation');
select lives_ok($$ select public.remove_member('fa400000-0000-4000-8000-000000000003') $$, 'but can remove a staff member who has one');
select results_eq($$ select email, status from public.invites order by email collate "C" $$,
  $$ values ('priority-fix-3@test.example'::text, 'revoked'::text), ('priority-fix-4@test.example', 'pending') $$,
  'removing someone withdraws their waiting invitation and no one else''s');
select pg_temp.act_as(5);
select lives_ok($$ select public.request_account_deletion('leaving') $$, 'an account can be deleted while clocked in');
select pg_temp.act_as(4);
select throws_ok($$ select * from public.retained_time_review(pg_temp.venue(), now() - interval '1 day', now()) $$, '42501', null, 'kept hours are not for staff');
select throws_ok($$ select * from public.time_review_people(pg_temp.venue(), now() - interval '1 day', now()) $$, '42501', null, 'nor is the list of who worked');
select pg_temp.act_as(6);
select results_eq($$ select user_id, display_name, is_member from public.time_review_people(pg_temp.venue(), now() - interval '1 day', now()) $$,
  $$ values (pg_temp.u(3), 'Person 3', false) $$, 'someone removed keeps their name on their hours');
select results_eq($$ select display_name, clock_out_at = now(), (breaks -> 0 ->> 'end_at')::timestamptz = now() from public.retained_time_review(pg_temp.venue(), now() - interval '1 day', now()) $$,
  $$ values (null::text, true, true) $$, 'a deleted account''s hours are listed, ended when it was deleted');
select pg_temp.act_as(1);
select is((select display_name from public.retained_time_review(pg_temp.venue(), now() - interval '1 day', now())), 'Edward Example', 'with the name for the owner only');
select pg_temp.act_as(6);
select is((select count(*)::int from public.retained_time_review(pg_temp.venue(), now() - interval '3 days', now() - interval '2 days')), 0, 'for the chosen period only');

-- ------------------------------------------------------------------ removing a co-owner
select pg_temp.act_as(1);
select public.remove_member('fa400000-0000-4000-8000-000000000002');
reset role;
select is((select count(*)::int from public.memberships where user_id = pg_temp.u(2)), 0, 'a removed co-owner keeps no role at a venue');

-- ------------------------------------------------------------------ seating
insert into public.floor_plans (id, organization_id, venue_id, name) values ('fa500000-0000-4000-8000-000000000001', 'fa200000-0000-4000-8000-000000000001', pg_temp.venue(), 'Main');
insert into public.floor_tables (id, organization_id, venue_id, floor_plan_id, label, capacity)
select pg_temp.t(n), 'fa200000-0000-4000-8000-000000000001', pg_temp.venue(), 'fa500000-0000-4000-8000-000000000001', 'T' || n, 4 from generate_series(1, 8) n;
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

-- T4: the next booking is only twenty minutes away. T5: someone is still sitting there.
reset role;
select pg_temp.book(5, '-40 minutes', 4), pg_temp.book(7, '-10 minutes', 5);
update public.reservations set duration_minutes = 60 where id = pg_temp.r(5);
update public.floor_table_assignments set ends_at = now() + interval '20 minutes' where reservation_id = pg_temp.r(5);
select pg_temp.book(6, '20 minutes', 4);
select app_hidden.promote_due_floor_holds();
update public.floor_tables set status = 'seated' where id = pg_temp.t(5);
select pg_temp.act_as(4);
select lives_ok($$ select pg_temp.seat(5, 4) $$, 'also when the next booking is close');
select is(pg_temp.ends(5) || ' ' || pg_temp.st(4), '00:20:00 seated', 'until it starts');
select throws_ok($$ select pg_temp.seat(7, 5) $$, '22023', null, 'but not on top of people who are still there');
-- T6 is due to party 8 in fifteen minutes and to party 9 in two hours; T7 to party 10 in an hour and party 11 in three.
reset role;
select pg_temp.book(8, '15 minutes', 6), pg_temp.book(9, '2 hours', 6), pg_temp.book(10, '1 hour', 7), pg_temp.book(11, '3 hours', 7);
select app_hidden.promote_due_floor_holds();
select pg_temp.act_as(4);
select throws_ok($$ select pg_temp.seat(9, 6) $$, '22023', null, 'nor early on a table someone else is due at first');
select throws_ok($$ select pg_temp.seat(11, 7) $$, '23P01', null, 'even while it still looks free');
select lives_ok($$ select pg_temp.seat(8, 6) $$, 'whoever is due first can come early');

-- ------------------------------------------------------------------ private events
reset role;
update public.reservations set status = 'completed';
insert into public.crm_beos (id, venue_id, event_name, event_date, guest_count, status) values
  ('fa800000-0000-4000-8000-000000000001', pg_temp.venue(), 'Lunch', now() + interval '10 days', 20, 'confirmed'),
  ('fa800000-0000-4000-8000-000000000002', pg_temp.venue(), 'Brunch', now() - interval '1 hour', 20, 'confirmed');
create function pg_temp.next_booking(p_at timestamptz) returns void language sql as $$
  insert into public.reservations (venue_id, guest_name, party_size, reservation_time, duration_minutes) values (pg_temp.venue(), 'Next', 2, p_at, 60) $$;
create function pg_temp.booking(p_event text) returns text language sql security definer as $$
  select r.status || ' ' || r.party_size from public.reservations r join public.crm_beos b on b.id = r.beo_id where b.event_name = p_event $$;
grant execute on all functions in schema pg_temp to public;
select pg_temp.act_as(4);
select throws_ok($$ update public.reservations set status = 'completed' where beo_id = 'fa800000-0000-4000-8000-000000000001' $$, '42501', null, 'staff cannot complete an event before it starts');
select throws_ok($$ select pg_temp.next_booking(now() + interval '2 hours') $$, '23505', null, 'an event holds its four hours');
select lives_ok($$ update public.reservations set status = 'completed' where beo_id = 'fa800000-0000-4000-8000-000000000002' $$, 'staff can complete one that has started');
select lives_ok($$ select pg_temp.next_booking(now() + interval '2 hours') $$, 'and its remaining time is free again');
select pg_temp.act_as(6);
select throws_ok($$ update public.reservations set status = 'seated' where beo_id = 'fa800000-0000-4000-8000-000000000002' $$, '23505', null, 'it cannot be reopened over the booking that followed');
select lives_ok($$ update public.crm_beos set guest_count = 25 where event_name = 'Brunch' $$, 'its details can be corrected after that time was booked');
select is(pg_temp.booking('Brunch'), 'completed 25', 'and it stays completed');
update public.crm_beos set status = 'cancelled' where event_name = 'Brunch';
select is(pg_temp.booking('Brunch'), 'completed 25', 'cancelling its event order does not rewrite what took place');
update public.crm_beos set status = 'draft' where event_name = 'Brunch';
update public.crm_beos set status = 'confirmed' where event_name = 'Brunch';
select is(pg_temp.booking('Brunch'), 'completed 25', 'nor does restoring it');
select lives_ok($$ update public.reservations set status = 'completed' where beo_id = 'fa800000-0000-4000-8000-000000000001' $$, 'a manager can complete one early');
select throws_ok($$ select pg_temp.next_booking(now() + interval '10 days 1 hour') $$, '23505', null, 'which does not give its time away before the day');
update public.crm_beos set status = 'cancelled' where event_name = 'Lunch';
select is(pg_temp.booking('Lunch'), 'cancelled 20', 'and it can still be cancelled');
update public.crm_beos set status = 'draft' where event_name = 'Lunch';
update public.crm_beos set status = 'confirmed' where event_name = 'Lunch';
select is(pg_temp.booking('Lunch'), 'confirmed 20', 'and restored');
update public.crm_beos set status = 'cancelled' where event_name = 'Lunch';
insert into public.crm_beos (id, venue_id, event_name, event_date, guest_count, status) values
  ('fa800000-0000-4000-8000-000000000003', pg_temp.venue(), 'Dinner', now() + interval '20 days', 20, 'confirmed');
update public.crm_beos set status = 'cancelled' where event_name = 'Dinner';
select is(pg_temp.booking('Dinner'), 'cancelled 20', 'one still to come is cancelled as before');
-- A finished event given a new date is a new visit, which holds its time again.
update public.crm_beos set status = 'amended', event_date = now() + interval '50 days' where event_name = 'Brunch';
update public.crm_beos set status = 'confirmed' where event_name = 'Brunch';
select is(pg_temp.booking('Brunch'), 'confirmed 25', 'one moved to a new date is on again');
select throws_ok($$ select pg_temp.next_booking(now() + interval '50 days 2 hours') $$, '23505', null, 'and holds that time');

-- ------------------------------------------------------------------ erasing a guest
reset role;
insert into public.guests (id, venue_id, full_name, phone, email) values
  ('fa810000-0000-4000-8000-000000000001', pg_temp.venue(), 'Ann Lee', '555-0100', 'ann@lee.example'),
  ('fa810000-0000-4000-8000-000000000002', pg_temp.venue(), 'Bob Lee', '555-0100', null),
  ('fa810000-0000-4000-8000-000000000003', pg_temp.venue(), 'Cy Day', '555-0199', 'Cy@day.example');
insert into public.reservations (venue_id, guest_id, guest_name, guest_phone, guest_email, party_size, reservation_time, status, notes) values
  (pg_temp.venue(), 'fa810000-0000-4000-8000-000000000001', 'Ann Lee', '555-0100', null, 2, now() + interval '30 days', 'confirmed', 'a1'),
  (pg_temp.venue(), null, 'ann lee ', '555-0100', null, 2, now() + interval '31 days', 'confirmed', 'a2'),
  (pg_temp.venue(), 'fa810000-0000-4000-8000-000000000002', 'Bob Lee', '555-0100', null, 2, now() + interval '32 days', 'confirmed', 'b1'),
  (pg_temp.venue(), null, 'Bob Lee', '555-0100', null, 2, now() + interval '33 days', 'confirmed', 'b2'),
  (pg_temp.venue(), null, 'C. Day', null, 'cy@day.example', 2, now() + interval '34 days', 'confirmed', 'c1'),
  (pg_temp.venue(), null, 'A. Lee', null, 'Ann@lee.example', 2, now() + interval '35 days', 'confirmed', 'a3');
insert into public.crm_leads (id, venue_id, guest_id, full_name, phone) values
  ('fa820000-0000-4000-8000-000000000001', pg_temp.venue(), 'fa810000-0000-4000-8000-000000000001', 'Ann M. Lee', '555-0100'),
  ('fa820000-0000-4000-8000-000000000002', pg_temp.venue(), 'fa810000-0000-4000-8000-000000000002', 'Bob Lee', '555-0100'),
  ('fa820000-0000-4000-8000-000000000003', pg_temp.venue(), null, 'Bob Lee', '555-0100');
insert into public.crm_beos (venue_id, lead_id, event_name, event_date, guest_count, status) values
  (pg_temp.venue(), 'fa820000-0000-4000-8000-000000000002', 'Bob''s party', now() + interval '40 days', 20, 'confirmed'),
  (pg_temp.venue(), 'fa820000-0000-4000-8000-000000000001', 'Ann''s party', now() + interval '41 days', 20, 'confirmed');
select pg_temp.act_as(6);
select public.erase_guest('fa810000-0000-4000-8000-000000000001');
select is((select string_agg(coalesce(notes, guest_name), ',' order by reservation_time) from public.reservations where reservation_time between now() + interval '29 days' and now() + interval '45 days'),
  'Erased guest,Erased guest,b1,b2,c1,Erased guest,Bob Lee,Erased guest', 'erasing a guest erases their bookings, linked or not, and not those of someone with the same phone');
select is((select string_agg(full_name, ',' order by id) from public.crm_leads where venue_id = pg_temp.venue()), 'Erased lead,Bob Lee,Bob Lee', 'the same for leads');
select is((select count(*)::int from public.crm_beos where event_name = 'Bob''s party'), 1, 'and for events');
select public.erase_guest('fa810000-0000-4000-8000-000000000003');
select is((select count(*)::int from public.reservations where notes = 'c1'), 0, 'with no one else using that contact, an unlinked booking is matched whatever name it has');

-- ------------------------------------------------------------------ one workspace per sign-up
select pg_temp.act_as(7);
create temp table made as select * from public.create_workspace('Riverside', 'Riverside', 'America/Chicago');
select is((select organization_id || ' ' || venue_id from public.create_workspace('Riverside', 'Riverside', 'America/Chicago')),
  (select organization_id || ' ' || venue_id from made), 'a second tab gets the workspace the first one made');
select isnt((select organization_id from public.create_workspace('Lakeside', 'Lakeside', 'America/Chicago')), (select organization_id from made), 'another name is another workspace');
reset role;
update public.organizations set created_at = now() - interval '1 hour' where id = (select organization_id from made);
select pg_temp.act_as(7);
select isnt((select organization_id from public.create_workspace('Riverside', 'Riverside', 'America/Chicago')), (select organization_id from made), 'and so is the same name later on');

-- ------------------------------------------------------------------ shift swaps
reset role;
insert into public.shifts (id, organization_id, venue_id, staff_id, role_label, start_time, end_time, status) values
  ('fa830000-0000-4000-8000-000000000001', 'fa200000-0000-4000-8000-000000000001', pg_temp.venue(), pg_temp.u(4), 'Bar', now() + interval '3 days', now() + interval '3 days 6 hours', 'scheduled');
insert into public.memberships (user_id, organization_id, venue_id, role) values (pg_temp.u(8), 'fa200000-0000-4000-8000-000000000001', pg_temp.venue(), 'staff');
select pg_temp.act_as(4);
insert into public.shift_swaps (id, venue_id, shift_id, requested_by) values ('fa840000-0000-4000-8000-000000000001', pg_temp.venue(), 'fa830000-0000-4000-8000-000000000001', pg_temp.u(4));
select pg_temp.act_as(8);
update public.shift_swaps set status = 'claimed', accepted_by = pg_temp.u(8);
select pg_temp.act_as(6);
select throws_ok($$ update public.shift_swaps set status = 'claimed', accepted_by = pg_temp.u(6) $$, '42501', 'someone has already offered to take this shift', 'a manager cannot take a shift someone else already offered to take');
select lives_ok($$ update public.shift_swaps set status = 'accepted' $$, 'but can approve that person');
reset role;
select is((select staff_id from public.shifts where id = 'fa830000-0000-4000-8000-000000000001'), pg_temp.u(8), 'who then has the shift');

-- ------------------------------------------------------------------ inventory count
select pg_temp.act_as(6);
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
