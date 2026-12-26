-- pgTAP for 20270103100000_overlapping_breaks.
begin;
select no_plan();

create function pg_temp.breaks(p int[]) returns jsonb language sql as $$
  -- Pairs of start and end, in minutes after noon. A null end was never tapped.
  select coalesce(jsonb_agg(jsonb_build_object('type', 'unpaid',
    'start_at', timestamptz '2026-10-20 12:00+00' + make_interval(mins => p[i]),
    'end_at', timestamptz '2026-10-20 12:00+00' + make_interval(mins => p[i + 1])) order by i), '[]')
  from generate_series(1, coalesce(array_length(p, 1), 0), 2) i $$;
select results_eq($$ select app_hidden.time_breaks_overlap(pg_temp.breaks(b)) from (values
    (1, '{}'::int[]), (2, '{0,30}'), (3, '{0,30,30,60}'), (4, '{0,75,60,90}'), (5, '{60,90,0,75}'), (6, '{0,90,20,30}'), (7, '{0,null,60,90}'), (8, '{0,30,60,null}'), (9, '{0,30,0,0}')
  ) t(n, b) order by n $$,
  $$ values (false), (false), (false), (true), (true), (true), (true), (false), (false) $$, 'breaks overlap only when they share time');

insert into auth.users (id, email, email_confirmed_at) values
  ('fb100000-0000-4000-8000-000000000001', 'overlap-manager@test.example', now()), ('fb100000-0000-4000-8000-000000000002', 'overlap-staff@test.example', now());
insert into public.organizations (id, name) values ('fb200000-0000-4000-8000-000000000001', 'Overlap Org');
insert into public.venues (id, organization_id, name, timezone) values ('fb300000-0000-4000-8000-000000000001', 'fb200000-0000-4000-8000-000000000001', 'Overlap Venue', 'America/Chicago');
insert into public.memberships (user_id, organization_id, venue_id, role) values
  ('fb100000-0000-4000-8000-000000000001', 'fb200000-0000-4000-8000-000000000001', 'fb300000-0000-4000-8000-000000000001', 'venue_manager'),
  ('fb100000-0000-4000-8000-000000000002', 'fb200000-0000-4000-8000-000000000001', 'fb300000-0000-4000-8000-000000000001', 'staff');
alter table public.time_entries disable trigger user;
insert into public.time_entries (id, organization_id, venue_id, user_id, clock_in_at, clock_out_at, is_open, breaks, clock_in_lat, clock_in_lng, clock_in_accuracy_m)
values ('fb400000-0000-4000-8000-000000000001', 'fb200000-0000-4000-8000-000000000001', 'fb300000-0000-4000-8000-000000000001', 'fb100000-0000-4000-8000-000000000002',
  '2026-10-20 08:00+00', '2026-10-20 16:00+00', false, pg_temp.breaks('{0,75,60,90}'), 1, 1, 5);
alter table public.time_entries enable trigger user;
grant execute on all functions in schema pg_temp to public;
select set_config('role', 'authenticated', true), set_config('request.jwt.claim.sub', 'fb100000-0000-4000-8000-000000000001', true);
create function pg_temp.fix(p int[], p_out timestamptz default null) returns int language sql as $$
  select jsonb_array_length(breaks) from public.correct_time_entry('fb400000-0000-4000-8000-000000000001', p_out, case when p is not null then pg_temp.breaks(p) end, 'test') $$;
select throws_ok($$ select pg_temp.fix('{0,75,60,95}') $$, '22023', 'breaks overlap', 'a correction cannot leave breaks overlapping');
select is(pg_temp.fix(null, '2026-10-20 15:00+00'), 2, 'the clock-out can still be corrected on its own');
select is(pg_temp.fix('{0,60,60,90}'), 2, 'breaks that meet are fine');
select throws_ok($$ select * from public.correct_time_entry('fb400000-0000-4000-8000-000000000001', null, '[{"type": "nap"}]', 'test') $$, '23514', null, 'malformed breaks are refused as before');

select * from finish();
rollback;
