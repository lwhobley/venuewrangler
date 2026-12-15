-- Code review fixes for the audit-3 floor rules and BrightHR disconnect.
--
-- 1. assign_tables_to_reservation: a hold that starts later can go on a table that is busy now
--    (seated, dirty, reserved for an earlier slot). Audit 3 required status 'available' for
--    every assignment, so a table could hold only one booking and an occupied table could not
--    be pre-assigned for later in the evening. Seating and holds starting now still need a
--    free table; the overlap trigger (guard_floor_assignment_overlap) rejects clashing windows.
-- 2. update_floor_table_status: clearing a table (available/dirty) releases only assignments
--    that have started. Audit 3 released every live assignment, silently dropping later
--    bookings when a table was turned.
-- 3. disconnect_brighthr_if_idle: the BrightHR disconnect fence compares the sync lease with the
--    database clock in one statement instead of the Edge Function's clock.

create or replace function public.update_floor_table_status(
  p_venue_id uuid,
  p_table_id uuid,
  p_status text
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_rows integer;
begin
  if not app_hidden.has_venue_role(
    p_venue_id,
    array['staff', 'supervisor', 'venue_manager', 'organization_owner', 'organization_admin']::public.app_role[]
  ) then
    raise exception 'forbidden: insufficient venue permissions' using errcode = '42501';
  end if;

  if p_status not in ('available', 'seated', 'dirty', 'reserved', 'held', 'out_of_service') then
    raise exception 'invalid_table_status' using errcode = '22023';
  end if;

  perform pg_advisory_xact_lock(hashtext('floor-table:' || p_venue_id::text || ':' || p_table_id::text));

  if p_status in ('available', 'dirty') then
    -- Clearing the table releases every assignment that has started, not only terminal
    -- reservations. Holds that start later (tonight's 9pm booking) stay on the table.
    update public.floor_table_assignments as a
    set released_at = now(),
        released_reason = 'table_status'
    where a.venue_id = p_venue_id
      and a.table_id = p_table_id
      and a.released_at is null
      and a.starts_at <= now();
  end if;

  update public.floor_tables
  set
    status = p_status,
    seated_at = case when p_status = 'seated' then coalesce(seated_at, now()) else null end,
    last_activity_at = now(),
    updated_at = now()
  where venue_id = p_venue_id and id = p_table_id;
  get diagnostics v_rows = row_count;
  if v_rows = 0 then
    raise exception 'table does not belong to this venue' using errcode = 'P0002';
  end if;
end;
$$;

create or replace function public.assign_tables_to_reservation(
  p_venue_id uuid,
  p_table_ids uuid[],
  p_reservation_id uuid,
  p_hold_type text default 'reserved',
  p_starts_at timestamptz default now(),
  p_ends_at timestamptz default now() + interval '90 minutes'
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_table_id uuid;
  v_party_size integer;
  v_res_status text;
  v_table_count integer;
  v_total_capacity integer;
begin
  if not app_hidden.has_venue_role(
    p_venue_id,
    array['staff', 'supervisor', 'venue_manager', 'organization_owner', 'organization_admin']::public.app_role[]
  ) then
    raise exception 'forbidden: insufficient venue permissions' using errcode = '42501';
  end if;
  if p_table_ids is null or cardinality(p_table_ids) = 0
     or cardinality(p_table_ids) <> (select count(distinct t.id) from unnest(p_table_ids) as t(id)) then
    raise exception 'select one or more distinct tables' using errcode = '22023';
  end if;
  if p_hold_type is null or p_hold_type not in ('reserved', 'held', 'seated')
     or p_starts_at is null or p_ends_at is null or p_ends_at <= p_starts_at then
    raise exception 'invalid assignment type or time range' using errcode = '22023';
  end if;

  select r.party_size, r.status into v_party_size, v_res_status
  from public.reservations r
  where r.id = p_reservation_id and r.venue_id = p_venue_id;
  if v_party_size is null then
    raise exception 'reservation does not belong to this venue' using errcode = '23503';
  end if;
  if v_res_status in ('cancelled', 'no_show', 'completed') then
    raise exception 'cannot assign tables to a closed reservation' using errcode = '23514';
  end if;

  for v_table_id in select unnest(p_table_ids) order by 1 loop
    perform pg_advisory_xact_lock(hashtext('floor-table:' || p_venue_id::text || ':' || v_table_id::text));
  end loop;

  -- Seating someone, or a hold that starts now, needs a free table. A hold that starts later
  -- may go on a table that is busy now (seated, dirty, or already holding another booking):
  -- the overlap trigger rejects any clash between the two holds' time windows. Out-of-service
  -- tables are never assignable.
  select count(*)::integer, coalesce(sum(t.capacity), 0)::integer
    into v_table_count, v_total_capacity
  from public.floor_tables t
  where t.venue_id = p_venue_id and t.id = any(p_table_ids)
    and (t.is_reservable or p_hold_type = 'seated')
    and (
      t.status = 'available'
      or (p_hold_type <> 'seated' and p_starts_at > now() and t.status <> 'out_of_service')
    );
  if v_table_count <> cardinality(p_table_ids) then
    raise exception 'one or more selected tables are unavailable at this venue'
      using errcode = '22023';
  end if;
  if v_total_capacity < v_party_size then
    raise exception 'selected table capacity is below the reservation party size'
      using errcode = '23514';
  end if;

  for v_table_id in select unnest(p_table_ids) loop
    insert into public.floor_table_assignments (
      table_id, reservation_id, hold_type, starts_at, ends_at
    ) values (
      v_table_id, p_reservation_id, p_hold_type, p_starts_at, p_ends_at
    );
  end loop;

  update public.floor_tables
  set status = case
        when p_hold_type = 'seated' then 'seated'
        when status = 'available' then 'reserved'
        else status
      end,
      seated_at = case when p_hold_type = 'seated' then p_starts_at else seated_at end,
      last_activity_at = now(),
      updated_at = now()
  where venue_id = p_venue_id and id = any(p_table_ids);
end;
$$;

create or replace function public.disconnect_brighthr_if_idle(p_venue_id uuid)
returns text
language plpgsql
security definer
set search_path = ''
as $$
begin
  delete from public.brighthr_connections
  where venue_id = p_venue_id
    and (sync_lease_until is null or sync_lease_until <= now());
  if found then
    return 'deleted';
  end if;
  if exists (select 1 from public.brighthr_connections where venue_id = p_venue_id) then
    return 'busy';
  end if;
  return 'none';
end;
$$;

revoke all on function public.disconnect_brighthr_if_idle(uuid) from public, anon, authenticated;
grant execute on function public.disconnect_brighthr_if_idle(uuid) to service_role;
