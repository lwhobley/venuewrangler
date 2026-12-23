-- Review fixes: Toast syncs that could never succeed, and separate AI limits for photos.

-- ---------------------------------------------------------------------------
-- Toast: an entry moved to another employee, or a month with no clock-ins, no longer blocks a sync.
-- ---------------------------------------------------------------------------
create or replace function public.toast_apply_snapshot(
  p_connection_id uuid, p_lease_until timestamptz, p_from timestamptz, p_to timestamptz,
  p_employees jsonb, p_entries jsonb
) returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  kept text[];
  written integer := 0;
  warning text;
  deleted_ids text[];
  unexplained boolean;
begin
  perform 1 from public.toast_connections
    where id = p_connection_id and sync_lease_until = p_lease_until
    for update;
  if not found or p_lease_until <= clock_timestamp() then
    raise exception 'Toast sync lease expired' using errcode = '55000';
  end if;
  if p_from is null or p_to is null or p_from >= p_to
     or jsonb_typeof(p_employees) is distinct from 'array'
     or jsonb_typeof(p_entries) is distinct from 'array' then
    raise exception 'Invalid Toast snapshot' using errcode = '22023';
  end if;

  -- Explicitly deleted Toast IDs explain removals. They never become payroll rows.
  select coalesce(array_agg(e->>'time_entry_guid') filter (where e->>'time_entry_guid' is not null), '{}')
    into deleted_ids from jsonb_array_elements(p_entries) e where e->'deleted' = 'true'::jsonb;
  if cardinality(deleted_ids) > 0 then
    select coalesce(jsonb_agg(e), '[]'::jsonb) into p_entries
    from jsonb_array_elements(p_entries) e where e->'deleted' is distinct from 'true'::jsonb;
  end if;

  -- Neither a missing interval nor an incomplete directory is evidence of deletion.
  -- Compare identifiers, not counts: a new hire can mask another missing employee. An entry that
  -- moved to another employee is still there, so only its own id is compared.
  -- Entries that aged out of the rolling window do not block a refresh.
  unexplained := exists (
    select 1 from public.toast_time_entries old_entry
    where old_entry.connection_id = p_connection_id
      and old_entry.clock_in_at >= p_from and old_entry.clock_in_at < p_to
      and old_entry.time_entry_guid <> all(deleted_ids)
      and not exists (
        select 1 from jsonb_array_elements(p_entries) e
        where e->>'time_entry_guid' = old_entry.time_entry_guid
      )
  );

  -- Nobody clocked in, and nothing stored says otherwise: a closed season or a new venue. That is
  -- a clean sync, but it says nothing about who works here, so the roster stays as it is.
  if jsonb_array_length(p_employees) = 0 and jsonb_array_length(p_entries) = 0 and not unexplained then
    delete from public.toast_time_entries
      where connection_id = p_connection_id and time_entry_guid = any(deleted_ids);
    update public.toast_connections set status = 'connected', last_sync_status = 'succeeded',
      last_sync_at = statement_timestamp(), last_successful_sync_at = statement_timestamp(),
      last_error = null, sync_lease_until = null
      where id = p_connection_id;
    return jsonb_build_object('employees', (select count(*) from public.toast_employees
      where connection_id = p_connection_id), 'entries', 0);
  end if;

  if jsonb_array_length(p_entries) = 0 then
    warning := 'empty_snapshot';
  elsif unexplained or exists (
    select e->>'employee_guid' from jsonb_array_elements(p_entries) e
    except select employee->>'guid' from jsonb_array_elements(p_employees) employee
  ) or exists (
    select employee->>'guid' from jsonb_array_elements(p_employees) employee
    except select e->>'employee_guid' from jsonb_array_elements(p_entries) e
  ) then
    warning := 'incomplete_snapshot';
  end if;

  if warning is not null then
    update public.toast_connections set last_sync_status = 'partial', last_sync_at = clock_timestamp(),
      sync_lease_until = null, last_error = case when warning = 'empty_snapshot'
        then 'Toast returned no shifts. Previous data was kept.'
        else 'Toast returned incomplete data. Previous data was kept.' end
    where id = p_connection_id;
    return jsonb_build_object('employees', (select count(*) from public.toast_employees
      where connection_id = p_connection_id), 'entries', 0, 'warning', warning);
  end if;

  kept := public.toast_apply_roster(p_connection_id, p_employees);
  -- Replace the half-open interval, including entries edited into it from outside.
  delete from public.toast_time_entries t
    where t.connection_id = p_connection_id and (
      (t.clock_in_at >= p_from and t.clock_in_at < p_to)
      or t.time_entry_guid in (select e->>'time_entry_guid' from jsonb_array_elements(p_entries) e)
    );

  insert into public.toast_time_entries (
    connection_id, time_entry_guid, employee_guid, business_date, clock_in_at, clock_out_at,
    regular_hours, overtime_hours, break_minutes, auto_clocked_out, hourly_wage, cash_sales,
    non_cash_sales, non_cash_tips, declared_cash_tips, cash_gratuity, non_cash_gratuity, tips_withheld
  )
  select p_connection_id, e.time_entry_guid, e.employee_guid, e.business_date, e.clock_in_at, e.clock_out_at,
    e.regular_hours, e.overtime_hours, e.break_minutes, e.auto_clocked_out, e.hourly_wage, e.cash_sales,
    e.non_cash_sales, e.non_cash_tips, e.declared_cash_tips, e.cash_gratuity, e.non_cash_gratuity, e.tips_withheld
  from jsonb_populate_recordset(null::public.toast_time_entries, p_entries) e
  where e.employee_guid = any(kept);
  get diagnostics written = row_count;

  update public.toast_connections set status = 'connected', last_sync_status = 'succeeded',
    last_sync_at = statement_timestamp(), last_successful_sync_at = statement_timestamp(), last_error = null, sync_lease_until = null
    where id = p_connection_id;
  return jsonb_build_object('employees', cardinality(kept), 'entries', written);
end;
$$;

-- ---------------------------------------------------------------------------
-- AI: bottle photos and text requests are counted apart, so photographing a bar does not lock a
-- manager out of the other AI tools. Budgets are still shared.
-- ---------------------------------------------------------------------------
alter table public.ai_budget_reservations
  add column rate_class text not null default 'text' check (rate_class in ('text', 'photo'));

-- Dropped, not overloaded: two versions would make the call without p_rate_class ambiguous.
drop function public.reserve_ai_budget(uuid, uuid, numeric, numeric, integer, integer, integer);
create function public.reserve_ai_budget(
  p_org_id uuid,
  p_user_id uuid,
  p_estimated_usd numeric,
  p_monthly_budget_usd numeric,
  p_rate_limit_max integer default 20,
  p_rate_limit_window_minutes integer default 10,
  p_ttl_seconds integer default 120,
  p_rate_class text default 'text'
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_reservation_id uuid;
  v_spend numeric;
  v_user_spend numeric;
  v_recent integer;
  v_monthly_budget numeric;
  v_monthly_user_budget numeric;
begin
  if p_org_id is null or p_user_id is null then
    raise exception 'organization and user are required' using errcode = '22023';
  end if;
  if p_estimated_usd is null or p_estimated_usd < 0 then
    raise exception 'invalid AI estimate' using errcode = '22023';
  end if;
  if p_rate_limit_max is null or p_rate_limit_max < 1
     or p_rate_limit_window_minutes is null or p_rate_limit_window_minutes < 1
     or p_ttl_seconds is null or p_ttl_seconds < 1
     or p_rate_class is null or p_rate_class not in ('text', 'photo') then
    raise exception 'invalid AI rate-limit parameters' using errcode = '22023';
  end if;

  -- Paywall (M6): billable AI spend requires entitlement when enforcement is on.
  if not public.org_is_entitled(p_org_id) then
    raise exception 'subscription_required' using errcode = 'P0001';
  end if;

  select s.ai_monthly_org_budget_usd, s.ai_monthly_user_budget_usd
    into v_monthly_budget, v_monthly_user_budget
  from app_hidden.platform_settings s;
  if v_monthly_budget is null or v_monthly_budget <= 0
     or v_monthly_user_budget is null or v_monthly_user_budget <= 0 then
    raise exception 'ai_budget_misconfigured' using errcode = 'P0001';
  end if;
  -- p_monthly_budget_usd is retained only for Edge signature compatibility (H9).

  perform pg_advisory_xact_lock(hashtext('ai_budget:' || p_org_id::text));

  select public.ai_org_spend_this_month(p_org_id) into v_spend;
  if coalesce(v_spend, 0) + p_estimated_usd > v_monthly_budget then
    raise exception 'monthly_budget_exceeded' using errcode = 'P0001';
  end if;

  -- Per-user monthly cap (AI-04): includes committed spend and live in-flight reservations
  -- under the same advisory lock so concurrent requests by one user cannot race past the cap.
  select public.ai_user_spend_this_month(p_org_id, p_user_id) into v_user_spend;
  if coalesce(v_user_spend, 0) + p_estimated_usd > v_monthly_user_budget then
    raise exception 'monthly_user_budget_exceeded' using errcode = 'P0001';
  end if;

  select (select count(*) from public.ai_budget_reservations r
          where r.user_id = p_user_id and r.rate_class = p_rate_class
            and r.created_at >= now() - make_interval(mins => p_rate_limit_window_minutes))
       + (select count(*) from public.ai_usage_events e
          where e.user_id = p_user_id and e.reservation_id is null
            and (e.task = 'bottle_photo') = (p_rate_class = 'photo')
            and e.created_at >= now() - make_interval(mins => p_rate_limit_window_minutes))
    into v_recent;

  if v_recent >= p_rate_limit_max then
    raise exception 'rate_limited' using errcode = 'P0001';
  end if;

  insert into public.ai_budget_reservations (organization_id, user_id, reserved_usd, status, expires_at, rate_class)
  values (
    p_org_id,
    p_user_id,
    p_estimated_usd,
    'pending',
    now() + make_interval(secs => p_ttl_seconds),
    p_rate_class
  )
  returning id into v_reservation_id;

  return v_reservation_id;
end;
$$;
revoke all on function public.reserve_ai_budget(uuid, uuid, numeric, numeric, integer, integer, integer, text)
  from public, anon, authenticated;
grant execute on function public.reserve_ai_budget(uuid, uuid, numeric, numeric, integer, integer, integer, text)
  to service_role;
