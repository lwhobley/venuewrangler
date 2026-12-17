-- Keep attempt times separate from the last refresh that actually wrote data.
alter table public.toast_connections add column last_successful_sync_at timestamptz;
grant select (last_successful_sync_at) on public.toast_connections to authenticated;
update public.toast_connections c set last_successful_sync_at = (
  select max(t.synced_at) from public.toast_time_entries t where t.connection_id = c.id
);

-- The restaurant owns its roster, payroll history, opt-outs and lease.
-- A credential rotation for the same restaurant preserves all four.
create or replace function app_hidden.reset_toast_restaurant()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  delete from public.toast_time_entries where connection_id = old.id;
  delete from public.toast_employees where connection_id = old.id; -- cascades mappings
  delete from public.toast_blocked_employees where connection_id = old.id;
  new.sync_lease_until := null;
  new.last_sync_at := null;
  new.last_successful_sync_at := null;
  new.last_sync_status := null;
  new.last_error := null;
  return new;
end;
$$;
create or replace function public.toast_apply_snapshot(
  p_connection_id uuid, p_lease_until timestamptz, p_from timestamptz, p_to timestamptz,
  p_employees jsonb, p_entries jsonb
) returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  kept text[];
  written integer := 0;
  warning text;
  deleted_ids text[];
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
  -- Compare identifiers, not counts: a new hire can mask another missing employee.
  -- Entries that aged out of the rolling window do not block a refresh.
  if jsonb_array_length(p_employees) = 0 or jsonb_array_length(p_entries) = 0 then
    warning := 'empty_snapshot';
  elsif exists (
    select 1 from public.toast_time_entries old_entry
    where old_entry.connection_id = p_connection_id
      and old_entry.clock_in_at >= p_from and old_entry.clock_in_at < p_to
      and old_entry.time_entry_guid <> all(deleted_ids)
      and (old_entry.time_entry_guid, old_entry.employee_guid) not in (
        select coalesce(e->>'time_entry_guid',''), coalesce(e->>'employee_guid','')
        from jsonb_array_elements(p_entries) e
      )
  ) or exists (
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
