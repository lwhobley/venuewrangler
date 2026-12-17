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
  new.last_sync_status := null;
  new.last_error := null;
  return new;
end;
$$;
revoke all on function app_hidden.reset_toast_restaurant() from public, anon, authenticated;
create trigger reset_toast_restaurant before update on public.toast_connections
for each row when (old.restaurant_guid is distinct from new.restaurant_guid)
execute function app_hidden.reset_toast_restaurant();

create or replace function public.toast_apply_snapshot(
  p_connection_id uuid, p_lease_until timestamptz, p_from timestamptz, p_to timestamptz,
  p_employees jsonb, p_entries jsonb
) returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  kept text[];
  written integer;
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
    last_sync_at = clock_timestamp(), last_error = null, sync_lease_until = null
    where id = p_connection_id;
  return jsonb_build_object('employees', cardinality(kept), 'entries', written);
end;
$$;
revoke all on function public.toast_apply_snapshot(uuid,timestamptz,timestamptz,timestamptz,jsonb,jsonb)
  from public, anon, authenticated;
grant execute on function public.toast_apply_snapshot(uuid,timestamptz,timestamptz,timestamptz,jsonb,jsonb)
  to service_role;
