-- Review fixes: hourly Toast sync recovery, and holds on merged tables.

-- ---------------------------------------------------------------------------
-- One refused login used to stop the hourly sync until a manager stepped in, even when Toast was at
-- fault. A refused connection is now tried again every six hours: often enough to recover by
-- itself, rarely enough not to look like password guessing.
-- ---------------------------------------------------------------------------
create or replace function app_hidden.toast_sync_is_due(p_connection public.toast_connections)
returns boolean language sql stable set search_path = '' as $$
  select (p_connection.sync_lease_until is null or p_connection.sync_lease_until <= now())
    and (p_connection.last_sync_at is null
      or p_connection.last_sync_at <= now()
        - case when p_connection.status = 'connected' then interval '30 minutes' else interval '6 hours' end);
$$;

-- ---------------------------------------------------------------------------
-- Moving a booking checks the whole joined table for other bookings, as merging and seating do.
-- ---------------------------------------------------------------------------
create or replace function app_hidden.reschedule_reservation_holds()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_ids uuid[];
  v_id uuid;
  v_hold_type text;
  v_ends_at timestamptz := new.reservation_time + make_interval(mins => new.duration_minutes);
begin
  select array_agg(distinct a.table_id order by a.table_id),
         case when bool_or(a.hold_type = 'held') then 'held' else 'reserved' end
    into v_ids, v_hold_type
  from public.floor_table_assignments a
  where a.reservation_id = new.id and a.venue_id = new.venue_id and a.released_at is null;
  if v_ids is null then
    return new;
  end if;

  -- Also takes the table locks, so the checks below cannot race another hold.
  perform app_hidden.release_floor_assignments(new.venue_id, v_ids, new.id);

  -- All or nothing: if any table is taken at the new time the booking shows no table and staff
  -- choose again, rather than looking assigned with too few seats.
  if v_ends_at <= now() or exists (
    select 1 from public.floor_table_assignments a
    where a.table_id = any (app_hidden.floor_group_ids(new.venue_id, v_ids)) and a.released_at is null
      and a.starts_at < v_ends_at and a.ends_at > new.reservation_time
  ) or (
    -- Brought forward to now or soon: like any near-term hold, it needs free tables
    -- (30 minutes, see assign_tables_to_reservation).
    new.reservation_time < old.reservation_time
    and new.reservation_time <= now() + interval '30 minutes'
    and exists (
      select 1 from public.floor_tables t
      where t.venue_id = new.venue_id
        and t.id = any (app_hidden.floor_group_ids(new.venue_id, v_ids))
        and t.status <> 'available'
    )
  ) then
    return new;
  end if;

  foreach v_id in array v_ids loop
    insert into public.floor_table_assignments (table_id, reservation_id, hold_type, starts_at, ends_at)
    values (v_id, new.id, v_hold_type, new.reservation_time, v_ends_at);
    perform app_hidden.promote_due_floor_holds(v_id);
  end loop;
  return new;
end;
$$;

-- ---------------------------------------------------------------------------
-- The every-minute job no longer locks tables it has nothing to change on.
-- ---------------------------------------------------------------------------
create or replace function app_hidden.promote_due_floor_holds(p_table_id uuid default null)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_hold record;
  v_ids uuid[];
  v_only uuid[];
  v_locked boolean;
  v_rows integer;
  v_total integer := 0;
begin
  if p_table_id is not null then
    select app_hidden.floor_group_ids(t.venue_id, array[t.id]) into v_only
    from public.floor_tables t where t.id = p_table_id;
    if v_only is null then
      return 0;
    end if;
  end if;

  for v_hold in
    select distinct a.table_id, a.venue_id
    from public.floor_table_assignments a
    join public.floor_tables t on t.id = a.table_id
    where a.released_at is null and a.ends_at > now()
      and a.starts_at <= now() + interval '30 minutes'
      -- Only tables with something to change are locked.
      and (t.status = 'available' or exists (
        select 1 from public.floor_tables member
        where member.venue_id = t.venue_id and member.merge_group_id = t.merge_group_id
          and member.status = 'available'
      ))
      and (v_only is null or a.table_id = any (v_only))
    order by a.table_id
  loop
    v_ids := app_hidden.floor_group_ids(v_hold.venue_id, array[v_hold.table_id]);
    -- Granted at once when the caller already holds these locks.
    select bool_and(pg_try_advisory_xact_lock(
      hashtext('floor-table:' || v_hold.venue_id::text || ':' || m.id::text))) into v_locked
    from unnest(v_ids) as m(id);
    continue when v_locked is not true;

    -- A booking due on one member reserves the whole joined table.
    update public.floor_tables t
    set status = 'reserved', last_activity_at = now(), updated_at = now()
    where t.venue_id = v_hold.venue_id and t.id = any (v_ids) and t.status = 'available'
      and exists (
        select 1 from public.floor_table_assignments a
        where a.table_id = any (v_ids)
          and a.released_at is null and a.ends_at > now()
          and a.starts_at <= now() + interval '30 minutes'
          and (a.reservation_id is null or exists (
            select 1 from public.reservations r
            where r.id = a.reservation_id and r.venue_id = t.venue_id
              and r.status not in ('completed', 'cancelled', 'no_show')
          ))
      );
    get diagnostics v_rows = row_count;
    v_total := v_total + v_rows;
  end loop;
  return v_total;
end;
$$;
