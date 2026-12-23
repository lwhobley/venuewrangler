-- pgTAP for 20261227110000_review_fixes_toast_sync_and_ai_limits.
begin;
select no_plan();

insert into auth.users (id, email, email_confirmed_at) values
  ('e1100000-0000-4000-8000-000000000001', 'ts-ann@test.example', now()),
  ('e1100000-0000-4000-8000-000000000002', 'ts-bo@test.example', now());
insert into public.organizations (id, name) values ('e1200000-0000-4000-8000-000000000001', 'Sync Org');
insert into public.venues (id, organization_id, name, timezone) values
  ('e1300000-0000-4000-8000-000000000001', 'e1200000-0000-4000-8000-000000000001', 'Sync Venue', 'America/Chicago'),
  ('e1300000-0000-4000-8000-000000000002', 'e1200000-0000-4000-8000-000000000001', 'New Venue', 'America/Chicago');
insert into public.memberships (user_id, organization_id, venue_id, role) values
  ('e1100000-0000-4000-8000-000000000001', 'e1200000-0000-4000-8000-000000000001', 'e1300000-0000-4000-8000-000000000001', 'staff'),
  ('e1100000-0000-4000-8000-000000000002', 'e1200000-0000-4000-8000-000000000001', 'e1300000-0000-4000-8000-000000000001', 'staff');
insert into public.toast_connections (id, venue_id, api_hostname, client_id, user_access_type, restaurant_guid, encrypted_client_secret)
select ('e1400000-0000-4000-8000-00000000000' || n)::uuid, ('e1300000-0000-4000-8000-00000000000' || n)::uuid,
       'ws-api.toasttab.com', 'c', 'TOAST_MACHINE_CLIENT', ('a1b2c3d4-0000-4000-8000-0000000000e' || n)::uuid, 'v1.iv.ct'
from generate_series(1, 2) n;

-- One sync of connection [n]: entries are "guid employee", or "guid -" for a deletion.
create function pg_temp.sync(n int, p_people text[], p_entries text[]) returns jsonb language plpgsql as $$
declare
  v_id uuid := ('e1400000-0000-4000-8000-00000000000' || n)::uuid;
begin
  update public.toast_connections set sync_lease_until = now() + interval '10 minutes' where id = v_id;
  return public.toast_apply_snapshot(v_id, now() + interval '10 minutes', now() - interval '30 days', now(),
    (select coalesce(jsonb_agg(jsonb_build_object('guid', p, 'email', 'ts-' || p || '@test.example')), '[]') from unnest(p_people) p),
    (select coalesce(jsonb_agg(case when split_part(e, ' ', 2) = '-'
        then jsonb_build_object('time_entry_guid', split_part(e, ' ', 1), 'deleted', true)
        else jsonb_build_object('time_entry_guid', split_part(e, ' ', 1), 'employee_guid', split_part(e, ' ', 2),
          'business_date', (now() - interval '2 days')::date, 'clock_in_at', now() - interval '2 days', 'regular_hours', 4,
          'overtime_hours', 0, 'break_minutes', 0, 'auto_clocked_out', false, 'cash_sales', 0, 'non_cash_sales', 0,
          'non_cash_tips', 0, 'declared_cash_tips', 0, 'cash_gratuity', 0, 'non_cash_gratuity', 0, 'tips_withheld', 0)
        end), '[]') from unnest(p_entries) e));
end;
$$;
create function pg_temp.stored(n int) returns text language sql as $$
  select coalesce(string_agg(time_entry_guid || ' ' || employee_guid, ', ' order by time_entry_guid), 'none')
  from public.toast_time_entries where connection_id = ('e1400000-0000-4000-8000-00000000000' || n)::uuid;
$$;

select is(pg_temp.sync(1, '{ann,bo}', '{"t1 ann","t2 ann","t3 bo"}')->>'warning', null, 'a first sync succeeds');
select is(pg_temp.stored(1), 't1 ann, t2 ann, t3 bo', 'and stores every entry');

select is(pg_temp.sync(1, '{ann,bo}', '{"t1 ann","t3 bo"}')->>'warning', 'incomplete_snapshot', 'an entry missing without a reason stops the sync');
select is(pg_temp.stored(1), 't1 ann, t2 ann, t3 bo', 'and nothing changes');
select is(pg_temp.sync(1, '{ann,bo}', '{"t1 ann","t2 -","t3 bo"}')->>'warning', null, 'an entry deleted in Toast does not');
select is(pg_temp.stored(1), 't1 ann, t3 bo', 'and its hours are gone');

select is(pg_temp.sync(1, '{ann,bo}', '{"t1 ann","t3 bo","t4 bo"}')->>'warning', null, 'new entries arrive');
select is(pg_temp.sync(1, '{ann,bo}', '{"t1 ann","t3 bo","t4 ann"}')->>'warning', null, 'an entry moved to someone else does not stop the sync');
select is(pg_temp.stored(1), 't1 ann, t3 bo, t4 ann', 'and follows them');

select is(pg_temp.sync(1, '{ann}', '{"t1 ann","t3 bo","t4 ann"}')->>'warning', 'incomplete_snapshot', 'an entry whose employee is missing stops the sync');
select is(pg_temp.sync(1, '{}', '{"t1 ann","t3 bo","t4 ann"}')->>'warning', 'incomplete_snapshot', 'an empty directory is incomplete data, not "no shifts"');
select is(pg_temp.sync(1, '{}', '{}')->>'warning', 'empty_snapshot', 'an empty answer that contradicts stored hours is kept out');
select is(pg_temp.stored(1), 't1 ann, t3 bo, t4 ann', 'nothing was lost');

-- Closed for a month: the stored entries have aged out of the window.
update public.toast_time_entries set clock_in_at = now() - interval '40 days', clock_out_at = null;
select is(pg_temp.sync(1, '{}', '{}'), '{"employees": 2, "entries": 0}'::jsonb, 'a month with no clock-ins is a clean sync');
select is((select count(*)::int from public.toast_employees), 2, 'which keeps the roster');
select ok((select last_sync_status = 'succeeded' and last_error is null and sync_lease_until is null and last_successful_sync_at >= now()
  from public.toast_connections where id = 'e1400000-0000-4000-8000-000000000001'), 'and is recorded as one');
select is(pg_temp.sync(2, '{}', '{}'), '{"employees": 0, "entries": 0}'::jsonb, 'so is a new venue nobody has worked at yet');

-- Everything in the window was deleted in Toast.
update public.toast_time_entries set clock_in_at = now() - interval '2 days';
select is(pg_temp.sync(1, '{}', '{"t1 -","t3 -","t4 -"}')->>'warning', null, 'deleting every entry is explained too');
select is(pg_temp.stored(1), 'none', 'and removes them');

-- ------------------------------------------------------------------ AI limits
create function pg_temp.reserve(p_class text, p_max int) returns uuid language sql as $$
  select public.reserve_ai_budget('e1200000-0000-4000-8000-000000000001', 'e1100000-0000-4000-8000-000000000001',
    0.0001, 0, p_max, 10, 120, p_class);
$$;
select lives_ok($$ select pg_temp.reserve('photo', 90) from generate_series(1, 3) $$, 'photos are reserved');
select lives_ok($$ select pg_temp.reserve('text', 1) $$, 'and do not use up the text allowance');
select throws_ok($$ select pg_temp.reserve('text', 1) $$, 'P0001', 'rate_limited', 'which still has its own limit');
select throws_ok($$ select pg_temp.reserve('photo', 3) $$, 'P0001', 'rate_limited', 'as photos do');
select throws_ok($$ select pg_temp.reserve('other', 9) $$, '22023', null, 'an unknown kind is refused');
select throws_ok($$ select public.reserve_ai_budget('e1200000-0000-4000-8000-000000000001', 'e1100000-0000-4000-8000-000000000001',
  0.0001, 0, 1, 10, 120) $$, 'P0001', 'rate_limited', 'a call without a kind counts as text');
select ok(not has_function_privilege('authenticated', 'public.reserve_ai_budget(uuid, uuid, numeric, numeric, integer, integer, integer, text)', 'execute')
      and not has_function_privilege('anon', 'public.reserve_ai_budget(uuid, uuid, numeric, numeric, integer, integer, integer, text)', 'execute'),
  'only the server can reserve');

select * from finish();
rollback;
