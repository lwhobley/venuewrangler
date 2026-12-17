-- pgTAP for 20261221100000_toast_sales_tips_wages: managers-only sales, tips and wages. The
-- money columns are not selectable by anyone but service_role; the summary functions check the
-- caller is a venue manager; tip shares add up.

begin;
select plan(17);

insert into auth.users (id, email, email_confirmed_at) values
  ('d1000000-0000-4000-8000-0000000000e1', 'sales-mgr@example.com', now()),
  ('d1000000-0000-4000-8000-0000000000e2', 'sales-ada@example.com', now()),
  ('d1000000-0000-4000-8000-0000000000e3', 'sales-bob@example.com', now());
insert into public.organizations (id, name) values ('d2000000-0000-4000-8000-0000000000e1', 'Sales Org');
insert into public.venues (id, organization_id, name, timezone) values
  ('d3000000-0000-4000-8000-0000000000e1', 'd2000000-0000-4000-8000-0000000000e1', 'Sales Venue', 'America/Chicago');
insert into public.memberships (id, user_id, organization_id, venue_id, role) values
  ('d4000000-0000-4000-8000-0000000000e1', 'd1000000-0000-4000-8000-0000000000e1', 'd2000000-0000-4000-8000-0000000000e1', 'd3000000-0000-4000-8000-0000000000e1', 'venue_manager'),
  ('d4000000-0000-4000-8000-0000000000e2', 'd1000000-0000-4000-8000-0000000000e2', 'd2000000-0000-4000-8000-0000000000e1', 'd3000000-0000-4000-8000-0000000000e1', 'staff'),
  ('d4000000-0000-4000-8000-0000000000e3', 'd1000000-0000-4000-8000-0000000000e3', 'd2000000-0000-4000-8000-0000000000e1', 'd3000000-0000-4000-8000-0000000000e1', 'staff');
insert into public.toast_connections (id, venue_id, api_hostname, client_id, user_access_type, restaurant_guid, encrypted_client_secret)
values ('d5000000-0000-4000-8000-0000000000e1', 'd3000000-0000-4000-8000-0000000000e1', 'ws-api.toasttab.com', 'c', 'TOAST_MACHINE_CLIENT',
        'a1b2c3d4-0000-4000-8000-000000000001', 'v1.iv.ct');
insert into public.toast_employees (connection_id, employee_guid, first_name, last_name) values
  ('d5000000-0000-4000-8000-0000000000e1', 'emp-ada', 'Ada', 'Lovelace'),
  ('d5000000-0000-4000-8000-0000000000e1', 'emp-bob', 'Bob', 'Builder');
insert into public.toast_employee_mappings (connection_id, employee_guid, staff_id) values
  ('d5000000-0000-4000-8000-0000000000e1', 'emp-ada', 'd1000000-0000-4000-8000-0000000000e2'),
  ('d5000000-0000-4000-8000-0000000000e1', 'emp-bob', 'd1000000-0000-4000-8000-0000000000e3');

insert into public.toast_time_entries
  (connection_id, time_entry_guid, employee_guid, business_date, clock_in_at, clock_out_at,
   regular_hours, overtime_hours, hourly_wage, cash_sales, non_cash_sales, non_cash_tips,
   declared_cash_tips, cash_gratuity, non_cash_gratuity, tips_withheld)
values
  ('d5000000-0000-4000-8000-0000000000e1', 't1', 'emp-ada', '2026-12-10', '2026-12-10 17:00+00', '2026-12-10 21:00+00', 4, 0, 10, 100, 200, 30, 10, 0, 10, 0),
  ('d5000000-0000-4000-8000-0000000000e1', 't2', 'emp-ada', '2026-12-11', '2026-12-11 17:00+00', '2026-12-11 20:00+00', 2, 1, 10, 0, 0, 20, 0, 0, 0, 5),
  ('d5000000-0000-4000-8000-0000000000e1', 't3', 'emp-bob', '2026-12-11', '2026-12-11 17:00+00', '2026-12-11 22:00+00', 5, 0, null, 0, 50, 0, 0, 0, 35, 0);

set local role authenticated;
set local "request.jwt.claim.sub" to 'd1000000-0000-4000-8000-0000000000e1';

-- 1. A manager sees per-employee totals.
select is(
  (select total_tips from public.toast_sales_summary('d3000000-0000-4000-8000-0000000000e1', '2026-12-01', '2026-12-31') where employee_name = 'Ada Lovelace'),
  65.00::numeric, 'tips + gratuity - withheld, per employee'
);
select is(
  (select sales from public.toast_sales_summary('d3000000-0000-4000-8000-0000000000e1', '2026-12-01', '2026-12-31') where employee_name = 'Ada Lovelace'),
  300.00::numeric, 'cash and card sales add up'
);
select is(
  (select labor_cost_estimate from public.toast_sales_summary('d3000000-0000-4000-8000-0000000000e1', '2026-12-01', '2026-12-31') where employee_name = 'Ada Lovelace'),
  75.00::numeric, 'labor cost is wage x (regular + 1.5 x overtime)'
);
select is(
  (select average_wage from public.toast_sales_summary('d3000000-0000-4000-8000-0000000000e1', '2026-12-01', '2026-12-31') where employee_name = 'Ada Lovelace'),
  10.00::numeric, 'the average wage is weighted by hours'
);
select is(
  (select tip_share from public.toast_sales_summary('d3000000-0000-4000-8000-0000000000e1', '2026-12-01', '2026-12-31') where employee_name = 'Ada Lovelace'),
  0.65::numeric, 'tip share is the employee''s fraction of all tips'
);
select is(
  (select sum(tip_share) from public.toast_sales_summary('d3000000-0000-4000-8000-0000000000e1', '2026-12-01', '2026-12-31')),
  1.0000::numeric, 'tip shares add up to 100%'
);
select is(
  (select entries_without_wage from public.toast_sales_summary('d3000000-0000-4000-8000-0000000000e1', '2026-12-01', '2026-12-31') where employee_name = 'Bob Builder'),
  1, 'entries Toast reports without a wage are flagged, not guessed'
);
select is(
  (select labor_cost_estimate from public.toast_sales_summary('d3000000-0000-4000-8000-0000000000e1', '2026-12-01', '2026-12-31') where employee_name = 'Bob Builder'),
  0.00::numeric, 'and cost nothing in the estimate'
);

-- 2. The period filter and the daily totals.
select is(
  (select count(*) from public.toast_sales_summary('d3000000-0000-4000-8000-0000000000e1', '2026-12-11', '2026-12-11')),
  2::bigint, 'only entries in the period count'
);
select is(
  (select total_tips from public.toast_sales_daily('d3000000-0000-4000-8000-0000000000e1', '2026-12-01', '2026-12-31') where business_date = '2026-12-11'),
  50.00::numeric, 'daily total tips'
);
select throws_ok(
  $$ select * from public.toast_sales_summary('d3000000-0000-4000-8000-0000000000e1', '2026-01-01', '2026-12-31') $$,
  '22023', null, 'a period over 92 days is refused'
);

-- 3. Even a manager cannot read the money columns straight from the table.
select throws_ok(
  $$ select hourly_wage from public.toast_time_entries $$,
  '42501', null, 'wages are not selectable from the table'
);
select throws_ok(
  $$ select non_cash_tips from public.toast_time_entries $$,
  '42501', null, 'tips are not selectable from the table'
);
select is((select count(*) from public.toast_time_entries), 3::bigint, 'the hours columns stay readable to a manager');

-- 4. Staff get nothing.
set local "request.jwt.claim.sub" to 'd1000000-0000-4000-8000-0000000000e2';
select throws_ok(
  $$ select * from public.toast_sales_summary('d3000000-0000-4000-8000-0000000000e1', '2026-12-01', '2026-12-31') $$,
  '42501', null, 'staff cannot see the sales summary'
);
select throws_ok(
  $$ select * from public.toast_sales_daily('d3000000-0000-4000-8000-0000000000e1', '2026-12-01', '2026-12-31') $$,
  '42501', null, 'staff cannot see daily sales'
);
select is((select count(*) from public.toast_time_entries), 0::bigint, 'staff see no time entries at all');

select * from finish();
rollback;
