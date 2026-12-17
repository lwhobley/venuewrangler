-- Toast sales, tips and wages per time entry, for the managers-only Sales page.
--
-- 20261220100000 deliberately did not store these. They are payroll and financial data, so this
-- migration keeps them behind two layers instead of in the ordinary hours columns:
--  1. The money columns are not selectable by `authenticated` at all (column grants below). Only
--     the hours columns stay readable, and only by a venue's manager tier (the RLS policy).
--  2. The Sales page reads them through toast_sales_summary / toast_sales_daily, SECURITY DEFINER
--     functions that check the caller is a venue manager (venue_manager, organization_owner or
--     organization_admin) before returning anything. A staff member gets 42501.
-- Only people the sync keeps (already in the app, worked in the last 21 days) have rows at all.

alter table public.toast_time_entries
  add column hourly_wage numeric check (hourly_wage is null or hourly_wage >= 0),
  add column cash_sales numeric not null default 0 check (cash_sales >= 0),
  add column non_cash_sales numeric not null default 0 check (non_cash_sales >= 0),
  add column non_cash_tips numeric not null default 0 check (non_cash_tips >= 0),
  add column declared_cash_tips numeric not null default 0 check (declared_cash_tips >= 0),
  add column cash_gratuity numeric not null default 0 check (cash_gratuity >= 0),
  add column non_cash_gratuity numeric not null default 0 check (non_cash_gratuity >= 0),
  add column tips_withheld numeric not null default 0 check (tips_withheld >= 0);

-- Column-level read: hours and times only. The money columns are reachable only through the
-- manager-checked functions below (and by service_role, which the sync uses).
revoke select on public.toast_time_entries from authenticated;
grant select (
  connection_id, time_entry_guid, employee_guid, business_date, clock_in_at, clock_out_at,
  regular_hours, overtime_hours, break_minutes, auto_clocked_out, synced_at
) on public.toast_time_entries to authenticated;

-- Per-employee totals for a period. Tips are what Toast attributes to the employee on their
-- entries: card tips + declared cash tips + automatic gratuity (cash and card) - tips withheld.
-- tip_share is the employee's fraction of everyone's total tips in the period (0 to 1).
-- labor_cost_estimate is wage x (regular hours + 1.5 x overtime hours), an estimate: it assumes
-- time and a half for overtime and ignores entries Toast reports without a wage.
create or replace function public.toast_sales_summary(p_venue_id uuid, p_from date, p_to date)
returns table (
  employee_guid text,
  staff_id uuid,
  employee_name text,
  entries integer,
  regular_hours numeric,
  overtime_hours numeric,
  average_wage numeric,
  labor_cost_estimate numeric,
  entries_without_wage integer,
  sales numeric,
  tips numeric,
  gratuity numeric,
  tips_withheld numeric,
  total_tips numeric,
  tip_share numeric
)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_connection_id uuid;
begin
  if auth.uid() is null or not app_hidden.has_venue_role(
    p_venue_id,
    array['venue_manager', 'organization_owner', 'organization_admin']::public.app_role[]
  ) then
    raise exception 'Only a venue manager can see sales, tips and wages' using errcode = '42501';
  end if;
  if p_from is null or p_to is null or p_to < p_from or p_to - p_from > 92 then
    raise exception 'Choose a period of at most 92 days' using errcode = '22023';
  end if;

  select c.id into v_connection_id from public.toast_connections c where c.venue_id = p_venue_id;
  if v_connection_id is null then
    return;
  end if;

  return query
  with per_employee as (
    select
      te.employee_guid,
      count(*)::integer as entries,
      sum(te.regular_hours) as regular_hours,
      sum(te.overtime_hours) as overtime_hours,
      coalesce(sum(te.hourly_wage * (te.regular_hours + te.overtime_hours))
        filter (where te.hourly_wage is not null), 0)
        / nullif(sum(te.regular_hours + te.overtime_hours) filter (where te.hourly_wage is not null), 0)
        as average_wage,
      coalesce(sum(te.hourly_wage * (te.regular_hours + 1.5 * te.overtime_hours))
        filter (where te.hourly_wage is not null), 0) as labor_cost_estimate,
      count(*) filter (where te.hourly_wage is null)::integer as entries_without_wage,
      sum(te.cash_sales + te.non_cash_sales) as sales,
      sum(te.non_cash_tips + te.declared_cash_tips) as tips,
      sum(te.cash_gratuity + te.non_cash_gratuity) as gratuity,
      sum(te.tips_withheld) as tips_withheld
    from public.toast_time_entries te
    where te.connection_id = v_connection_id
      and te.business_date between p_from and p_to
    group by te.employee_guid
  ),
  totals as (
    select coalesce(sum(pe.tips + pe.gratuity - pe.tips_withheld), 0) as all_tips from per_employee pe
  )
  select
    pe.employee_guid,
    tm.staff_id,
    coalesce(
      nullif(trim(concat_ws(' ', coalesce(e.chosen_name, e.first_name), e.last_name)), ''),
      'Unnamed employee'
    ),
    pe.entries,
    pe.regular_hours,
    pe.overtime_hours,
    round(pe.average_wage, 2),
    round(pe.labor_cost_estimate, 2),
    pe.entries_without_wage,
    round(pe.sales, 2),
    round(pe.tips, 2),
    round(pe.gratuity, 2),
    round(pe.tips_withheld, 2),
    round(pe.tips + pe.gratuity - pe.tips_withheld, 2),
    case when t.all_tips > 0
      then round((pe.tips + pe.gratuity - pe.tips_withheld) / t.all_tips, 4)
      else 0 end
  from per_employee pe
  cross join totals t
  left join public.toast_employees e
    on e.connection_id = v_connection_id and e.employee_guid = pe.employee_guid
  left join public.toast_employee_mappings tm
    on tm.connection_id = v_connection_id and tm.employee_guid = pe.employee_guid
  order by (pe.tips + pe.gratuity - pe.tips_withheld) desc, 3;
end;
$$;

revoke all on function public.toast_sales_summary(uuid, date, date) from public, anon;
grant execute on function public.toast_sales_summary(uuid, date, date) to authenticated;

-- Per-day totals for the same period, for the page's header and daily list.
create or replace function public.toast_sales_daily(p_venue_id uuid, p_from date, p_to date)
returns table (
  business_date date,
  hours numeric,
  labor_cost_estimate numeric,
  sales numeric,
  total_tips numeric
)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_connection_id uuid;
begin
  if auth.uid() is null or not app_hidden.has_venue_role(
    p_venue_id,
    array['venue_manager', 'organization_owner', 'organization_admin']::public.app_role[]
  ) then
    raise exception 'Only a venue manager can see sales, tips and wages' using errcode = '42501';
  end if;
  if p_from is null or p_to is null or p_to < p_from or p_to - p_from > 92 then
    raise exception 'Choose a period of at most 92 days' using errcode = '22023';
  end if;

  select c.id into v_connection_id from public.toast_connections c where c.venue_id = p_venue_id;
  if v_connection_id is null then
    return;
  end if;

  return query
  select
    te.business_date,
    sum(te.regular_hours + te.overtime_hours),
    round(coalesce(sum(te.hourly_wage * (te.regular_hours + 1.5 * te.overtime_hours))
      filter (where te.hourly_wage is not null), 0), 2),
    round(sum(te.cash_sales + te.non_cash_sales), 2),
    round(sum(te.non_cash_tips + te.declared_cash_tips + te.cash_gratuity + te.non_cash_gratuity
              - te.tips_withheld), 2)
  from public.toast_time_entries te
  where te.connection_id = v_connection_id
    and te.business_date between p_from and p_to
  group by te.business_date
  order by te.business_date desc;
end;
$$;

revoke all on function public.toast_sales_daily(uuid, date, date) from public, anon;
grant execute on function public.toast_sales_daily(uuid, date, date) to authenticated;
