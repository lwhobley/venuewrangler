-- pgTAP for 20261218100000_floor_near_term_hold_promotion: a hold due within 30 minutes marks
-- its table reserved, and clearing a table keeps that marker.

begin;
select plan(13);

insert into auth.users (id, email, email_confirmed_at) values
  ('d1000000-0000-4000-8000-0000000000b1', 'promote-mgr@example.com', now());
insert into public.organizations (id, name) values
  ('d2000000-0000-4000-8000-0000000000b1', 'Promote Org');
insert into public.venues (id, organization_id, name, timezone) values
  ('d3000000-0000-4000-8000-0000000000b1', 'd2000000-0000-4000-8000-0000000000b1', 'Promote Venue', 'America/Chicago');
insert into public.memberships (id, user_id, organization_id, venue_id, role) values
  ('d4000000-0000-4000-8000-0000000000b1', 'd1000000-0000-4000-8000-0000000000b1', 'd2000000-0000-4000-8000-0000000000b1', 'd3000000-0000-4000-8000-0000000000b1', 'venue_manager');
insert into public.floor_plans (id, organization_id, venue_id, name)
values ('d5000000-0000-4000-8000-0000000000b1', 'd2000000-0000-4000-8000-0000000000b1', 'd3000000-0000-4000-8000-0000000000b1', 'Main');

insert into public.floor_tables (id, organization_id, venue_id, floor_plan_id, label, capacity, status, is_reservable, x, y, width, height)
values
  ('d6000000-0000-4000-8000-0000000000b1', 'd2000000-0000-4000-8000-0000000000b1', 'd3000000-0000-4000-8000-0000000000b1', 'd5000000-0000-4000-8000-0000000000b1', 'S1', 4, 'available', true, 0, 0, 1, 1),
  ('d6000000-0000-4000-8000-0000000000b2', 'd2000000-0000-4000-8000-0000000000b1', 'd3000000-0000-4000-8000-0000000000b1', 'd5000000-0000-4000-8000-0000000000b1', 'S2', 4, 'reserved', true, 2, 0, 1, 1),
  ('d6000000-0000-4000-8000-0000000000b3', 'd2000000-0000-4000-8000-0000000000b1', 'd3000000-0000-4000-8000-0000000000b1', 'd5000000-0000-4000-8000-0000000000b1', 'S3', 4, 'available', true, 4, 0, 1, 1);

insert into public.reservations (id, organization_id, venue_id, guest_name, party_size, status, reservation_time)
values
  ('d7000000-0000-4000-8000-0000000000b1', 'd2000000-0000-4000-8000-0000000000b1', 'd3000000-0000-4000-8000-0000000000b1', 'Soon', 2, 'confirmed', now() + interval '10 minutes'),
  ('d7000000-0000-4000-8000-0000000000b2', 'd2000000-0000-4000-8000-0000000000b1', 'd3000000-0000-4000-8000-0000000000b1', 'Soon too', 2, 'confirmed', now() + interval '10 minutes'),
  ('d7000000-0000-4000-8000-0000000000b3', 'd2000000-0000-4000-8000-0000000000b1', 'd3000000-0000-4000-8000-0000000000b1', 'Late', 2, 'confirmed', now() + interval '4 hours');

insert into public.floor_table_assignments (table_id, reservation_id, hold_type, starts_at, ends_at) values
  ('d6000000-0000-4000-8000-0000000000b1', 'd7000000-0000-4000-8000-0000000000b1', 'reserved', now() + interval '10 minutes', now() + interval '100 minutes'),
  ('d6000000-0000-4000-8000-0000000000b2', 'd7000000-0000-4000-8000-0000000000b2', 'reserved', now() + interval '10 minutes', now() + interval '100 minutes'),
  ('d6000000-0000-4000-8000-0000000000b3', 'd7000000-0000-4000-8000-0000000000b3', 'reserved', now() + interval '4 hours', now() + interval '330 minutes');

-- Simulate the same SQLSTATE as statement_timeout during the update.
-- Catch it outside the promoter so we can inspect this same session.
create function pg_temp.cancel_promotion() returns trigger language plpgsql as $$
begin
  raise exception 'cancel promotion' using errcode = '57014';
end;
$$;
create trigger cancel_promotion before update on public.floor_tables
  for each row execute function pg_temp.cancel_promotion();
do $$
begin
  perform app_hidden.promote_due_floor_holds();
  raise exception 'the promotion should have been cancelled';
exception when query_canceled then
  null;
end;
$$;
drop trigger cancel_promotion on public.floor_tables;
select ok((select status = 'available' from public.floor_tables where id='d6000000-0000-4000-8000-0000000000b1'),
  'cancellation rolls back the promotion');
-- Only a leaked session lock could be unlocked here. Transaction locks
-- from the assignment fixture do not count.
select ok(not pg_advisory_unlock(hashtext('floor-table:d3000000-0000-4000-8000-0000000000b1:d6000000-0000-4000-8000-0000000000b1')),
  'cancelled promotion leaves no session lock');

-- 1. The promoter marks only the table whose hold is due within the lead window.
select is(app_hidden.promote_due_floor_holds(), 1, 'one available table has a hold due soon');
select is(
  (select status from public.floor_tables where id = 'd6000000-0000-4000-8000-0000000000b1'),
  'reserved',
  'a hold due in 10 minutes marks its table reserved'
);
select is(
  (select status from public.floor_tables where id = 'd6000000-0000-4000-8000-0000000000b3'),
  'available',
  'a hold 4 hours out leaves its table available'
);

-- 2. Clearing a table keeps the reserved marker while a booking is due.
set local role authenticated;
set local "request.jwt.claim.sub" to 'd1000000-0000-4000-8000-0000000000b1';

select lives_ok(
  $$ select public.update_floor_table_status(
       'd3000000-0000-4000-8000-0000000000b1',
       'd6000000-0000-4000-8000-0000000000b2', 'available') $$,
  'staff can clear a table with a booking due soon'
);
select is(
  (select status from public.floor_tables where id = 'd6000000-0000-4000-8000-0000000000b2'),
  'reserved',
  'the table stays reserved for the booking due in 10 minutes'
);

select lives_ok(
  $$ select public.update_floor_table_status(
       'd3000000-0000-4000-8000-0000000000b1',
       'd6000000-0000-4000-8000-0000000000b3', 'available') $$,
  'clearing a table with only a distant booking works'
);

-- Convert a promoted hold and update the booking in one transaction.
select public.assign_tables_to_reservation(
  'd3000000-0000-4000-8000-0000000000b1',array['d6000000-0000-4000-8000-0000000000b2']::uuid[],
  'd7000000-0000-4000-8000-0000000000b2','seated');
reset role;
select ok((select status = 'seated' from public.reservations where id = 'd7000000-0000-4000-8000-0000000000b2'),
  'seating a held table also seats the reservation');
update public.reservations set status = 'completed' where id = 'd7000000-0000-4000-8000-0000000000b2';
select ok((select status = 'available' from public.floor_tables where id = 'd6000000-0000-4000-8000-0000000000b2'),
  'completing a seating frees the table');

insert into public.floor_table_assignments(table_id,hold_type,starts_at,ends_at)
values ('d6000000-0000-4000-8000-0000000000b1','held',now()-interval '2 hours',now()-interval '1 hour');
update public.reservations set status = 'cancelled' where id = 'd7000000-0000-4000-8000-0000000000b1';
select ok((select status = 'available' from public.floor_tables where id = 'd6000000-0000-4000-8000-0000000000b1'),
  'an expired hold does not keep a cancelled booking reserved');
select ok(not exists(select 1 from public.floor_table_assignments
  where reservation_id = 'd7000000-0000-4000-8000-0000000000b1' and released_at is null),
  'cancellation immediately releases future holds');
-- A hold that is still open for the cancelled booking: only the promoter's own check on the
-- reservation's status keeps the table free.
insert into public.floor_table_assignments(table_id,reservation_id,hold_type,starts_at,ends_at)
values ('d6000000-0000-4000-8000-0000000000b1','d7000000-0000-4000-8000-0000000000b1','reserved',
  now()+interval '10 minutes',now()+interval '100 minutes');
select ok(app_hidden.promote_due_floor_holds('d6000000-0000-4000-8000-0000000000b1') = 0,
  'promotion cannot reinstate a cancelled booking');
select * from finish();
rollback;
