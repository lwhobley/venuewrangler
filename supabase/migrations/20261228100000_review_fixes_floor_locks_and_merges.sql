-- Review fixes: waiting parties, merged bookings, amended events and lock order on the floor.

-- ---------------------------------------------------------------------------
-- Clearing a table keeps it for a party already marked seated that is still waiting for it.
-- ---------------------------------------------------------------------------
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
  v_ids uuid[];
  v_id uuid;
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

  v_ids := app_hidden.floor_group_ids(p_venue_id, array[p_table_id]);
  if cardinality(v_ids) = 0 then
    raise exception 'table does not belong to this venue' using errcode = 'P0002';
  end if;

  -- Match the assignment and merge lock order. Recheck membership after waiting.
  foreach v_id in array v_ids loop
    perform pg_advisory_xact_lock(hashtext('floor-table:' || p_venue_id::text || ':' || v_id::text));
  end loop;
  perform 1 from public.floor_tables
    where venue_id = p_venue_id and id = any(v_ids) order by id for update;
  if app_hidden.floor_group_ids(p_venue_id, array[p_table_id]) is distinct from v_ids then
    raise exception 'table group changed, refresh the floor' using errcode = '40001';
  end if;

  if p_status in ('available', 'dirty') then
    -- Clearing the table releases every assignment that has started, and the holds of
    -- reservations that are already over. Other holds that start later (tonight's 9pm booking)
    -- stay on the table. So does a started hold whose party has not arrived, unless the table
    -- was being kept for it (reserved or held): someone else was sitting here, and the table
    -- goes back to reserved for that booking once it is available.
    update public.floor_table_assignments as a
    set released_at = now(),
        released_reason = 'table_status'
    from public.floor_tables t
    where a.venue_id = p_venue_id and t.venue_id = p_venue_id
      and a.table_id = t.id and t.id = any(v_ids)
      and a.released_at is null
      and (
        exists (
          select 1 from public.reservations r
          where r.id = a.reservation_id
            and r.status in ('completed', 'cancelled', 'no_show')
        )
        or (
          a.starts_at <= now()
          and not (
            a.hold_type <> 'seated'
            and t.status is distinct from 'reserved'
            and t.status is distinct from 'held'
            and exists (
              select 1 from public.reservations r
              where r.id = a.reservation_id
                -- Seated here means marked seated in the list while this table was still in use:
                -- the party is waiting for it.
                and r.status in ('pending', 'confirmed', 'seated')
            )
          )
        )
      );
  end if;

  update public.floor_tables
  set
    status = p_status,
    seated_at = case when p_status = 'seated' then coalesce(seated_at, now()) else null end,
    last_activity_at = now(),
    updated_at = now()
  where venue_id = p_venue_id and id = any(v_ids);

  -- A booking due on even one member reserves the whole joined table.
  if p_status = 'available' then
    perform app_hidden.promote_due_floor_holds(p_table_id);
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- Tables held for different bookings at the same time cannot be merged.
-- ---------------------------------------------------------------------------
create or replace function public.merge_floor_tables(
  p_venue_id uuid,
  p_table_ids uuid[],
  p_party_size integer default null
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_merge_group_id uuid;
  v_table_id uuid;
  v_table_count int;
begin
  if not app_hidden.has_venue_role(
    p_venue_id,
    array['supervisor', 'venue_manager', 'organization_owner', 'organization_admin']::public.app_role[]
  ) then
    raise exception 'forbidden: insufficient venue permissions' using errcode = '42501';
  end if;
  if array_length(p_table_ids, 1) is null or array_length(p_table_ids, 1) < 2 then
    raise exception 'invalid_tables: select at least two tables to merge' using errcode = '22023';
  end if;

  for v_table_id in
    select unnest(p_table_ids) order by 1
  loop
    perform pg_advisory_xact_lock(hashtext('floor-table:' || p_venue_id::text || ':' || v_table_id::text));
  end loop;

  select count(*) into v_table_count
  from public.floor_tables
  where venue_id = p_venue_id and id = any(p_table_ids);
  if v_table_count <> array_length(p_table_ids, 1) then
    raise exception 'invalid_table_selection: one or more tables do not belong to this venue'
      using errcode = '42501';
  end if;

  if exists (
    select 1 from public.floor_tables
    where venue_id = p_venue_id
      and id = any(p_table_ids)
      and (
        merge_group_id is not null
        or status in ('dirty', 'out_of_service', 'seated', 'reserved', 'held')
      )
  ) or (
    select count(distinct floor_plan_id) from public.floor_tables
    where venue_id = p_venue_id and id = any(p_table_ids)
  ) <> 1 then
    raise exception 'merge requires available unmerged tables from a single floor plan'
      using errcode = '22023';
  end if;

  -- One party's booking would lock the other out of the joined table, and neither could be seated.
  if exists (
    select 1
    from public.floor_table_assignments a
    join public.floor_table_assignments b
      on b.table_id <> a.table_id and b.reservation_id is distinct from a.reservation_id
    where a.table_id = any(p_table_ids) and b.table_id = any(p_table_ids)
      and a.released_at is null and b.released_at is null
      and a.ends_at > now() and b.ends_at > now()
      and a.starts_at < b.ends_at and b.starts_at < a.ends_at
  ) then
    raise exception 'merge_booking_conflict: these tables are held for different bookings at the same time'
      using errcode = '23P01';
  end if;

  v_merge_group_id := gen_random_uuid();
  update public.floor_tables
  set
    merge_group_id = v_merge_group_id,
    party_size = coalesce(p_party_size, party_size),
    last_activity_at = now(),
    updated_at = now()
  where venue_id = p_venue_id and id = any(p_table_ids);
  return v_merge_group_id;
end;
$$;

-- ---------------------------------------------------------------------------
-- An amended event cannot be moved onto bookings that already exist. They could not be seated or
-- completed afterwards.
-- ---------------------------------------------------------------------------
create or replace function app_hidden.crm_beos_sync_reservation()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_existing uuid;
  v_guest_name text;
  v_guest_phone text;
  v_guest_email text;
  v_sync boolean := false;
  v_moved boolean := false;
begin
  if new.status = 'confirmed' then
    if new.event_date is null then
      raise exception 'choose an event start time before confirming the BEO'
        using errcode = '22023';
    end if;
    if tg_op = 'INSERT' then
      v_sync := true;
    else
      v_sync := old.status is distinct from 'confirmed'
        or new.event_date is distinct from old.event_date
        or new.guest_count is distinct from old.guest_count
        or new.venue_space is distinct from old.venue_space
        or new.lead_id is distinct from old.lead_id;
    end if;
  end if;
  -- An amended event also holds its proposed time, so that time has to be free too.
  if tg_op = 'UPDATE' then
    v_moved := new.status = 'amended' and new.event_date is not null
      and new.event_date is distinct from old.event_date;
  end if;
  if v_sync or v_moved then
    perform pg_advisory_xact_lock(hashtextextended('beo:' || new.venue_id::text, 0));
    if exists (
      select 1 from public.reservations r
      where r.venue_id = new.venue_id
        and r.status not in ('cancelled', 'no_show')
        and r.beo_id is distinct from new.id
        and r.reservation_time < new.event_date + interval '240 minutes'
        and r.reservation_time + make_interval(mins => r.duration_minutes)
          > new.event_date
    ) then
      raise exception 'reservation_hold_conflict: the requested event window is already held'
        using errcode = '23505';
    end if;
  end if;
  if v_sync then
    select id into v_existing from public.reservations where beo_id = new.id;
    if new.lead_id is not null then
      select full_name, phone, email
        into v_guest_name, v_guest_phone, v_guest_email
        from public.crm_leads where id = new.lead_id and venue_id = new.venue_id;
    end if;
    if v_existing is null then
      insert into public.reservations (
        venue_id, beo_id, guest_name, guest_phone, guest_email, party_size,
        reservation_time, duration_minutes, source, status, notes
      ) values (
        new.venue_id, new.id, coalesce(v_guest_name, new.event_name),
        v_guest_phone, v_guest_email, coalesce(new.guest_count, 1),
        new.event_date, 240, 'private_event', 'confirmed',
        nullif(concat_ws(' / ', new.menu_appetizers, new.menu_entrees), '')
      );
    else
      update public.reservations set
        reservation_time = new.event_date, duration_minutes = 240,
        party_size = coalesce(new.guest_count, party_size),
        guest_name = coalesce(v_guest_name, guest_name),
        guest_phone = coalesce(v_guest_phone, guest_phone),
        guest_email = coalesce(v_guest_email, guest_email),
        -- Correcting details must not reopen an event that is under way or finished.
        status = case
          when new.event_date is distinct from old.event_date
            or reservations.status not in ('seated', 'completed') then 'confirmed'
          else reservations.status
        end,
        notes = nullif(concat_ws(' / ', new.menu_appetizers, new.menu_entrees), ''),
        updated_at = now()
      where id = v_existing;
    end if;
  end if;
  -- A booking with no lead is listed under the event's name, so a rename follows it there.
  if tg_op = 'UPDATE' and new.lead_id is null
     and new.event_name is distinct from old.event_name then
    update public.reservations set guest_name = new.event_name, updated_at = now()
    where beo_id = new.id and guest_name = old.event_name;
  end if;
  if tg_op = 'UPDATE' then
    if new.status = 'cancelled' and old.status is distinct from 'cancelled' then
      update public.reservations set status = 'cancelled', updated_at = now()
        where beo_id = new.id;
    end if;
    if new.status is distinct from old.status then
      insert into public.crm_activity_log (venue_id, lead_id, actor_id, kind, detail)
        values (new.venue_id, new.lead_id, auth.uid(), 'beo_status_changed',
          old.status || ' -> ' || new.status);
    end if;
  end if;
  return new;
end;
$function$;

-- Seating an event's booking locks the booking, then the venue. An event edit took them the other
-- way round, so the two could deadlock.
create or replace function app_hidden.lock_beo_reservation_venue()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if tg_op = 'UPDATE' then
    perform 1 from public.reservations r where r.beo_id = new.id for update;
  end if;
  perform pg_advisory_xact_lock(
    hashtextextended('beo-reservation:' || new.venue_id::text, 0)
  );
  return new;
end;
$$;

-- ---------------------------------------------------------------------------
-- Seating from the list looks at the holds again once it has the table locks.
-- ---------------------------------------------------------------------------
create or replace function app_hidden.seat_reservation_holds()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_anchors uuid[];
  v_ids uuid[];
  v_id uuid;
  v_until timestamptz;
begin
  -- assign_tables_to_reservation marks the booking seated itself, then assigns the tables.
  if app_hidden.privilege_gate_is_open('floor_assignment') then
    return new;
  end if;

  select array_agg(distinct a.table_id), max(a.ends_at) into v_anchors, v_until
  from public.floor_table_assignments a
  where a.reservation_id = new.id and a.venue_id = new.venue_id
    and a.released_at is null and a.ends_at > now();
  if v_anchors is null then
    return new;
  end if;

  v_ids := app_hidden.floor_group_ids(new.venue_id, v_anchors);
  foreach v_id in array v_ids loop
    perform pg_advisory_xact_lock(hashtext('floor-table:' || new.venue_id::text || ':' || v_id::text));
  end loop;

  -- The holds may have been released, or the tables merged or split, while waiting for the locks.
  select array_agg(distinct a.table_id), max(a.ends_at) into v_anchors, v_until
  from public.floor_table_assignments a
  where a.reservation_id = new.id and a.venue_id = new.venue_id
    and a.released_at is null and a.ends_at > now();
  if v_anchors is null then
    return new;
  end if;
  if app_hidden.floor_group_ids(new.venue_id, v_anchors) is distinct from v_ids then
    raise exception 'table group changed, refresh the floor' using errcode = '40001';
  end if;

  -- Someone else is at one of the tables, or due there first: leave them alone. The party can be
  -- given another table with move_seated_reservation.
  if exists (
    select 1 from public.floor_tables t
    where t.venue_id = new.venue_id and t.id = any (v_ids)
      and t.status not in ('available', 'reserved', 'held')
  ) or exists (
    select 1
    from public.floor_table_assignments other
    where other.table_id = any (v_ids)
      and other.released_at is null
      and other.reservation_id is distinct from new.id
      and other.ends_at > now() and other.starts_at < v_until
  ) then
    return new;
  end if;

  update public.floor_table_assignments a
     set hold_type = 'seated', starts_at = least(a.starts_at, now())
   where a.reservation_id = new.id and a.venue_id = new.venue_id
     and a.released_at is null and a.ends_at > now();
  update public.floor_tables t
     set status = 'seated', seated_at = now(), last_activity_at = now(), updated_at = now()
   where t.venue_id = new.venue_id and t.id = any (v_ids);
  return new;
end;
$$;

-- ---------------------------------------------------------------------------
-- The every-minute job takes the table locks like every other writer, so it cannot reserve a table
-- for a hold being released at that moment. It skips tables that are busy and gets them next time.
-- ---------------------------------------------------------------------------
create index floor_table_assignments_live_idx
  on public.floor_table_assignments (table_id, starts_at) where released_at is null;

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
    where a.released_at is null and a.ends_at > now()
      and a.starts_at <= now() + interval '30 minutes'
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
