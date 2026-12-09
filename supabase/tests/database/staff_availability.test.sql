-- pgTAP tests for supabase/migrations/20261209190000_staff_availability.sql
begin;
select plan(12);

insert into auth.users (id, email) values
  ('00000000-0000-0000-0000-0000000000e1', 'avail-manager-a@example.com'),
  ('00000000-0000-0000-0000-0000000000e2', 'avail-staff-a1@example.com'),
  ('00000000-0000-0000-0000-0000000000e3', 'avail-staff-a2@example.com'),
  ('00000000-0000-0000-0000-0000000000e4', 'avail-manager-b@example.com');

insert into public.organizations (id, name) values
  ('10000000-0000-0000-0000-0000000000e1', 'Org A'),
  ('10000000-0000-0000-0000-0000000000e2', 'Org B');

insert into public.venues (id, organization_id, name) values
  ('20000000-0000-0000-0000-0000000000e1', '10000000-0000-0000-0000-0000000000e1', 'Venue A'),
  ('20000000-0000-0000-0000-0000000000e2', '10000000-0000-0000-0000-0000000000e2', 'Venue B');

insert into public.memberships (user_id, organization_id, venue_id, role) values
  ('00000000-0000-0000-0000-0000000000e1', '10000000-0000-0000-0000-0000000000e1', '20000000-0000-0000-0000-0000000000e1', 'venue_manager'),
  ('00000000-0000-0000-0000-0000000000e2', '10000000-0000-0000-0000-0000000000e1', '20000000-0000-0000-0000-0000000000e1', 'staff'),
  ('00000000-0000-0000-0000-0000000000e3', '10000000-0000-0000-0000-0000000000e1', '20000000-0000-0000-0000-0000000000e1', 'staff'),
  ('00000000-0000-0000-0000-0000000000e4', '10000000-0000-0000-0000-0000000000e2', '20000000-0000-0000-0000-0000000000e2', 'venue_manager');

-- Staff A1 inserts availability; organization_id is derived and user_id is forced to auth.uid().
set local role authenticated;
set local "request.jwt.claim.sub" to '00000000-0000-0000-0000-0000000000e2';

select lives_ok(
  $$ insert into public.staff_availability
       (venue_id, availability_date, status, start_minute, end_minute, notes)
     values
       ('20000000-0000-0000-0000-0000000000e1', '2026-12-14', 'available', 540, 1020, '  Can open  ') $$,
  'staff member can insert own availability'
);

select is(
  (select organization_id from public.staff_availability
    where venue_id = '20000000-0000-0000-0000-0000000000e1' and availability_date = '2026-12-14'),
  '10000000-0000-0000-0000-0000000000e1'::uuid,
  'organization_id is derived from venue_id'
);

select is(
  (select notes from public.staff_availability
    where venue_id = '20000000-0000-0000-0000-0000000000e1' and availability_date = '2026-12-14'),
  'Can open',
  'notes are trimmed on insert'
);

-- Invalid time window (end_minute <= start_minute) is rejected.
select throws_ok(
  $$ insert into public.staff_availability
       (venue_id, availability_date, status, start_minute, end_minute)
     values
       ('20000000-0000-0000-0000-0000000000e1', '2026-12-15', 'available', 1020, 540) $$,
  '23514', null,
  'reversed time window violates check constraint'
);

-- Upsert updates own row in place.
select lives_ok(
  $$ insert into public.staff_availability
       (venue_id, availability_date, status, notes)
     values
       ('20000000-0000-0000-0000-0000000000e1', '2026-12-14', 'unavailable', 'Exam')
     on conflict (venue_id, user_id, availability_date) do update
       set status = excluded.status,
           start_minute = excluded.start_minute,
           end_minute = excluded.end_minute,
           notes = excluded.notes $$,
  'staff member can upsert own availability'
);

select results_eq(
  $$ select status, start_minute, end_minute from public.staff_availability
     where venue_id = '20000000-0000-0000-0000-0000000000e1' and availability_date = '2026-12-14' $$,
  $$ values ('unavailable'::text, null::smallint, null::smallint) $$,
  'setting unavailable clears start_minute and end_minute'
);

-- Another staff member in the same venue cannot see or modify Staff A1's availability.
set local "request.jwt.claim.sub" to '00000000-0000-0000-0000-0000000000e3';

select is(
  (select count(*)::int from public.staff_availability
    where venue_id = '20000000-0000-0000-0000-0000000000e1'),
  0,
  'peer staff cannot read another employee''s availability'
);

-- Manager of Venue A can read Staff A1's availability, but cannot overwrite it.
set local "request.jwt.claim.sub" to '00000000-0000-0000-0000-0000000000e1';

select is(
  (select count(*)::int from public.staff_availability
    where venue_id = '20000000-0000-0000-0000-0000000000e1'),
  1,
  'venue manager can read staff availability for their venue'
);

update public.staff_availability
   set notes = 'Forged'
 where venue_id = '20000000-0000-0000-0000-0000000000e1'
   and user_id = '00000000-0000-0000-0000-0000000000e2';

select is(
  (select notes from public.staff_availability
    where venue_id = '20000000-0000-0000-0000-0000000000e1'
      and user_id = '00000000-0000-0000-0000-0000000000e2'),
  'Exam',
  'venue manager cannot update another employee''s availability'
);

-- Cross-tenant manager (Org B) cannot read or insert into Venue A.
set local "request.jwt.claim.sub" to '00000000-0000-0000-0000-0000000000e4';

select is(
  (select count(*)::int from public.staff_availability
    where venue_id = '20000000-0000-0000-0000-0000000000e1'),
  0,
  'cross-tenant manager cannot read another org''s availability'
);

select throws_ok(
  $$ insert into public.staff_availability (venue_id, availability_date, status)
     values ('20000000-0000-0000-0000-0000000000e1', '2026-12-16', 'available') $$,
  '42501', null,
  'non-member cannot insert availability for another venue'
);

-- Staff A1 can clear (delete) own availability.
set local "request.jwt.claim.sub" to '00000000-0000-0000-0000-0000000000e2';
delete from public.staff_availability
 where venue_id = '20000000-0000-0000-0000-0000000000e1'
   and availability_date = '2026-12-14';

select is(
  (select count(*)::int from public.staff_availability
    where venue_id = '20000000-0000-0000-0000-0000000000e1'),
  0,
  'staff member can delete own availability'
);

reset role;
select * from finish();
rollback;
