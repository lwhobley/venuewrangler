-- Resolve physical tables from the current group, always scoped to this venue.
create or replace function app_hidden.floor_group_ids(p_venue_id uuid, p_ids uuid[])
returns uuid[] language sql stable set search_path = '' as $$
  select coalesce(array_agg(distinct member.id order by member.id), '{}'::uuid[])
  from public.floor_tables anchor
  join public.floor_tables member on member.venue_id = anchor.venue_id
    and (member.id = anchor.id or member.merge_group_id = anchor.merge_group_id)
  where anchor.venue_id = p_venue_id and anchor.id = any(p_ids);
$$;
revoke all on function app_hidden.floor_group_ids(uuid,uuid[]) from public, anon, authenticated;

create or replace function app_hidden.promote_due_floor_holds(p_table_id uuid default null)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_rows integer;
begin
  update public.floor_tables as t
  set status = 'reserved',
      last_activity_at = now(),
      updated_at = now()
  where t.status = 'available'
    and (p_table_id is null or t.id = p_table_id or exists (
      select 1 from public.floor_tables anchor where anchor.id = p_table_id
        and anchor.venue_id = t.venue_id and anchor.merge_group_id = t.merge_group_id
    ))
    and exists (
      select 1 from public.floor_table_assignments a
      join public.floor_tables owner_table on owner_table.id = a.table_id
      where owner_table.venue_id = t.venue_id
        and (owner_table.id = t.id or owner_table.merge_group_id = t.merge_group_id)
        and a.released_at is null
        and (a.reservation_id is null or exists (
          select 1 from public.reservations r
          where r.id = a.reservation_id and r.venue_id = t.venue_id
            and r.status not in ('completed','cancelled','no_show')
        ))
        and a.ends_at > now()
        and a.starts_at <= now() + interval '30 minutes'
    );
  get diagnostics v_rows = row_count;
  return v_rows;
end;
$$;

revoke all on function app_hidden.promote_due_floor_holds(uuid) from public, anon, authenticated;

create or replace function app_hidden.release_floor_assignments(
  p_venue_id uuid,
  p_table_ids uuid[],
  p_reservation_id uuid default null
)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_table_id uuid;
  v_released integer;
  v_seated_ids uuid[];
  v_held_ids uuid[];
begin
  -- Future holds can predate a merge. Expand both the lock set and the status change.
  p_table_ids := app_hidden.floor_group_ids(p_venue_id, p_table_ids);
  foreach v_table_id in array p_table_ids loop
    perform pg_advisory_xact_lock(hashtext('floor-table:' || p_venue_id::text || ':' || v_table_id::text));
  end loop;

  with released as (
    update public.floor_table_assignments as a
    set released_at = now(),
        released_reason = 'released'
    where a.venue_id = p_venue_id
      and a.table_id = any(p_table_ids)
      and a.released_at is null
      and (p_reservation_id is null or a.reservation_id = p_reservation_id)
    returning a.table_id, a.hold_type
  )
  select
    count(*)::integer,
    coalesce(array_agg(r.table_id) filter (where r.hold_type = 'seated'), '{}'::uuid[]),
    coalesce(array_agg(r.table_id) filter (where r.hold_type <> 'seated'), '{}'::uuid[])
  into v_released, v_seated_ids, v_held_ids
  from released r;

  v_held_ids := app_hidden.floor_group_ids(p_venue_id, v_held_ids);
  v_seated_ids := app_hidden.floor_group_ids(p_venue_id, v_seated_ids);

  -- Free a table only when this call released the kind of hold that set its status: a seated
  -- hold for a seated table, a reserved/held hold for a reserved/held one. A walk-in is seated
  -- with no assignment row, so releasing a booking from that table must not unseat it. A hold
  -- that has started, or starts within the later-hold lead time (30 minutes, see
  -- assign_tables_to_reservation), still keeps the table as it is; a later booking does not.
  update public.floor_tables t
  set status = 'available',
      seated_at = null,
      last_activity_at = now(),
      updated_at = now()
  where t.venue_id = p_venue_id
    and (
      (t.status = 'seated' and t.id = any(v_seated_ids))
      or (t.status in ('reserved', 'held') and t.id = any(v_held_ids))
    )
    and (t.status = 'seated' or not exists (
      select 1 from public.floor_table_assignments a
      where a.venue_id = p_venue_id
        and a.table_id = any(app_hidden.floor_group_ids(p_venue_id, array[t.id]))
        and a.released_at is null
        and a.ends_at > now()
        and a.starts_at <= now() + interval '30 minutes'
    ));

  -- A released seating can be followed immediately by a different booking.
  foreach v_table_id in array v_seated_ids loop
    perform app_hidden.promote_due_floor_holds(v_table_id);
  end loop;
  return v_released;
end;
$$;

revoke all on function app_hidden.release_floor_assignments(uuid,uuid[],uuid) from public, anon, authenticated;

-- Keep group transitions atomic and prevent a second seating after the hold expires.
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
  v_held_ids uuid[];
  -- A hold starting further ahead than this is a later booking: it may go on a table that is busy
  -- now, and it does not mark the table reserved yet.
  c_later_hold_lead constant interval := interval '30 minutes';
  v_later_hold boolean;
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
  where r.id = p_reservation_id and r.venue_id = p_venue_id for update;
  if v_party_size is null then
    raise exception 'reservation does not belong to this venue' using errcode = '23503';
  end if;
  if v_res_status in ('cancelled', 'no_show', 'completed') then
    raise exception 'cannot assign tables to a closed reservation' using errcode = '23514';
  end if;

  -- Assignment expiry is not a checkout. A seated booking stays seated until closed.
  if v_res_status = 'seated' then
    raise exception 'reservation already assigned' using errcode = '23505';
  end if;

  -- Before the table locks: this update takes the venue's BEO lock, and every other writer
  -- takes that lock before a table lock.
  if p_hold_type = 'seated' then
    update public.reservations set status = 'seated', seated_at = coalesce(seated_at, now())
    where id = p_reservation_id and venue_id = p_venue_id;
  end if;

  -- The reservation row is locked first so a concurrent cancellation cannot leave a hold.
  select coalesce(array_agg(distinct a.table_id), '{}'::uuid[]) into v_held_ids
  from public.floor_table_assignments a
  where a.reservation_id = p_reservation_id and a.venue_id = p_venue_id and a.released_at is null;

  v_held_ids := app_hidden.floor_group_ids(p_venue_id, v_held_ids);
  for v_table_id in select distinct t.id from unnest(p_table_ids || v_held_ids) as t(id) order by 1 loop
    perform pg_advisory_xact_lock(hashtext('floor-table:' || p_venue_id::text || ':' || v_table_id::text));
  end loop;

  -- Refuse a stale selection if another device merged tables after the picker opened.
  perform 1 from public.floor_tables t
    where t.venue_id = p_venue_id and t.id = any(p_table_ids) order by t.id for update;
  if exists (
    select 1 from public.floor_tables t
    join public.floor_tables sibling on sibling.venue_id = t.venue_id
      and sibling.merge_group_id = t.merge_group_id
    where t.venue_id = p_venue_id and t.id = any(p_table_ids)
      and not (sibling.id = any(p_table_ids))
  ) then
    raise exception 'select the entire merged table' using errcode = '22023';
  end if;

  if exists (
    select 1 from public.floor_table_assignments a
    where a.reservation_id = p_reservation_id and a.released_at is null and a.ends_at > now()
      and a.hold_type = 'seated'
  ) then
    raise exception 'reservation already assigned' using errcode = '23505';
  end if;
  -- This booking's open holds, on these tables or any other, are replaced by this assignment.
  if cardinality(v_held_ids) > 0 then
    perform app_hidden.release_floor_assignments(p_venue_id, v_held_ids, p_reservation_id);
  end if;

  -- Seating someone, or a hold that starts now or soon, needs a free table. A hold that starts
  -- at least c_later_hold_lead ahead may go on a table that is busy now (seated, dirty, or
  -- already holding another booking): the overlap trigger rejects any clash between the two
  -- holds' windows. The lead time stops a hold timed a second ahead from double-booking a table
  -- someone is sitting at. Out-of-service tables are never assignable.
  v_later_hold := p_hold_type <> 'seated' and p_starts_at > now() + c_later_hold_lead;
  select count(*)::integer, coalesce(sum(t.capacity), 0)::integer
    into v_table_count, v_total_capacity
  from public.floor_tables t
  where t.venue_id = p_venue_id and t.id = any(p_table_ids)
    and (t.is_reservable or p_hold_type = 'seated')
    and (
      t.status = 'available'
      or (v_later_hold and t.status <> 'out_of_service')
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
        -- A later booking leaves a free table free until its hold is near.
        when status = 'available' and not v_later_hold then 'reserved'
        else status
      end,
      seated_at = case when p_hold_type = 'seated' then p_starts_at else seated_at end,
      last_activity_at = now(),
      updated_at = now()
  where venue_id = p_venue_id and id = any(p_table_ids);
end;
$$;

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
                and r.status in ('pending', 'confirmed')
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
