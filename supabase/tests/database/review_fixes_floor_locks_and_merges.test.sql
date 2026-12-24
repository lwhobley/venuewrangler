-- pgTAP for 20261228100000_review_fixes_floor_locks_and_merges.
begin;
select no_plan();

insert into auth.users (id, email, email_confirmed_at)
values ('f2100000-0000-4000-8000-000000000001', 'floor-locks@test.example', now());
insert into public.organizations (id, name) values ('f2200000-0000-4000-8000-000000000001', 'Locks Org');
insert into public.venues (id, organization_id, name, timezone) values
  ('f2300000-0000-4000-8000-000000000001', 'f2200000-0000-4000-8000-000000000001', 'Locks Venue', 'America/Chicago');
insert into public.memberships (user_id, organization_id, venue_id, role) values
  ('f2100000-0000-4000-8000-000000000001', 'f2200000-0000-4000-8000-000000000001', 'f2300000-0000-4000-8000-000000000001', 'venue_manager');
insert into public.floor_plans (id, organization_id, venue_id, name) values
  ('f2500000-0000-4000-8000-000000000001', 'f2200000-0000-4000-8000-000000000001', 'f2300000-0000-4000-8000-000000000001', 'Main');
insert into public.floor_tables (id, organization_id, venue_id, floor_plan_id, label, capacity)
select ('f2600000-0000-4000-8000-00000000000' || n)::uuid, 'f2200000-0000-4000-8000-000000000001',
       'f2300000-0000-4000-8000-000000000001', 'f2500000-0000-4000-8000-000000000001', 'T' || n, 4
from generate_series(1, 9) n;

create function pg_temp.t(n int) returns uuid language sql as $$ select ('f2600000-0000-4000-8000-00000000000' || n)::uuid $$;
create function pg_temp.r(n int) returns uuid language sql as $$ select ('f2700000-0000-4000-8000-00000000000' || n)::uuid $$;
create function pg_temp.st(n int) returns text language sql as $$ select status from public.floor_tables where id = pg_temp.t(n) $$;
create function pg_temp.held(n int) returns int language sql as $$
  select count(*)::int from public.floor_table_assignments where reservation_id = pg_temp.r(n) and released_at is null $$;
-- Books party [n] and holds tables for it.
create function pg_temp.book(n int, p_in interval, p_tables int[]) returns void language plpgsql as $$
begin
  insert into public.reservations (id, venue_id, guest_name, party_size, status, reservation_time, duration_minutes)
  values (pg_temp.r(n), 'f2300000-0000-4000-8000-000000000001', 'G' || n, 2, 'confirmed', now() + p_in, 90);
  if cardinality(p_tables) > 0 then
    perform public.assign_tables_to_reservation('f2300000-0000-4000-8000-000000000001',
      array(select pg_temp.t(x) from unnest(p_tables) x), pg_temp.r(n), 'reserved', now() + p_in, now() + p_in + interval '90 minutes');
  end if;
end;
$$;
create function pg_temp.set_table(n int, p_status text) returns void language sql as $$
  select public.update_floor_table_status('f2300000-0000-4000-8000-000000000001', pg_temp.t(n), p_status) $$;
-- As if this much time had passed for the booking and its hold.
create function pg_temp.earlier(n int, p_by interval) returns void language sql security definer as $$
  update public.floor_table_assignments set starts_at = starts_at - p_by, ends_at = ends_at - p_by where reservation_id = pg_temp.r(n) $$;
create function pg_temp.merge(a int, b int) returns uuid language sql as $$
  select public.merge_floor_tables('f2300000-0000-4000-8000-000000000001', array[pg_temp.t(a), pg_temp.t(b)], 4) $$;
grant execute on all functions in schema pg_temp to public;
select set_config('role', 'authenticated', true),
       set_config('request.jwt.claim.sub', 'f2100000-0000-4000-8000-000000000001', true);

-- ------------------------------------------------------------------ a party waiting for its table
select pg_temp.book(1, '45 minutes', '{1}');
select pg_temp.set_table(1, 'seated'); -- a walk-in
select pg_temp.earlier(1, '50 minutes');
update public.reservations set status = 'seated' where id = pg_temp.r(1);
select is(pg_temp.st(1) || pg_temp.held(1), 'seated1', 'a party marked seated waits while a walk-in has its table');
select pg_temp.set_table(1, 'dirty');
select is(pg_temp.held(1), 1, 'clearing the walk-in keeps the table for the party');
select pg_temp.set_table(1, 'available');
select is(pg_temp.st(1), 'reserved', 'and nobody else is given it');
select lives_ok($$ select public.move_seated_reservation('f2300000-0000-4000-8000-000000000001', array[pg_temp.t(1)], pg_temp.r(1)) $$,
  'the party can take it');
select is(pg_temp.st(1), 'seated', 'and is seated there');
select pg_temp.set_table(1, 'dirty');
select is(pg_temp.held(1), 0, 'clearing the table they sat at still releases it');

-- ------------------------------------------------------------------ merging booked tables
select pg_temp.book(2, '3 hours', '{2}'), pg_temp.book(3, '4 hours', '{3}'), pg_temp.book(4, '8 hours', '{4}');
select throws_ok($$ select pg_temp.merge(2, 3) $$, '23P01', null, 'tables booked by two parties at once cannot be merged');
select lives_ok($$ select pg_temp.merge(2, 4) $$, 'tables booked at different times can');
select lives_ok($$ select pg_temp.merge(3, 5) $$, 'so can a booked and a free table');

-- ------------------------------------------------------------------ moving a booking on a merged table
update public.reservations set reservation_time = now() + interval '5 hours' where id = pg_temp.r(2);
select is(pg_temp.held(2), 1, 'a booking keeps its merged table at a free time');
update public.reservations set reservation_time = now() + interval '7 hours' where id = pg_temp.r(2);
select is(pg_temp.held(2) || ' ' || pg_temp.held(4), '0 1', 'but not over another party''s booking of the other half');

-- ------------------------------------------------------------------ the every-minute job
reset role;
select is(app_hidden.promote_due_floor_holds(), 0, 'nothing is due yet');
select pg_temp.earlier(3, '3 hours 45 minutes');
select is(app_hidden.promote_due_floor_holds(), 2, 'a booking due soon reserves its whole joined table');
select is(pg_temp.st(3) || ' ' || pg_temp.st(5) || ' ' || pg_temp.st(2), 'reserved reserved available', 'and no other');
select is(app_hidden.promote_due_floor_holds(), 0, 'once');
set local role authenticated;

-- ------------------------------------------------------------------ amended events
insert into public.crm_beos (id, venue_id, event_name, event_date, guest_count, status) values
  ('f2800000-0000-4000-8000-000000000001', 'f2300000-0000-4000-8000-000000000001', 'Gala', now() + interval '10 days', 20, 'confirmed');
select pg_temp.book(6, '12 days', '{}');
select throws_ok($$ update public.crm_beos set status = 'amended', event_date = now() + interval '12 days'
  where id = 'f2800000-0000-4000-8000-000000000001' $$, '23505', null, 'an amended event cannot move onto an existing booking');
select lives_ok($$ update public.crm_beos set status = 'amended', event_date = now() + interval '14 days'
  where id = 'f2800000-0000-4000-8000-000000000001' $$, 'but can move to a free time');
select lives_ok($$ update public.reservations set status = 'seated' where id = pg_temp.r(6) $$, 'and the booking can still be seated');

select * from finish();
rollback;
