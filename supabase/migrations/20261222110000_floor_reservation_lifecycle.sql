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
    and (p_table_id is null or t.id = p_table_id)
    and exists (
      select 1 from public.floor_table_assignments a
      where a.table_id = t.id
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
  for v_table_id in select distinct unnest(p_table_ids) order by 1 loop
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
        and a.table_id = t.id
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

create or replace function public.release_table_assignments(
  p_venue_id uuid,
  p_table_ids uuid[],
  p_reservation_id uuid default null
)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not app_hidden.has_venue_role(
    p_venue_id,
    array['staff', 'supervisor', 'venue_manager', 'organization_owner', 'organization_admin']::public.app_role[]
  ) then
    raise exception 'forbidden: insufficient venue permissions' using errcode = '42501';
  end if;
  if p_table_ids is null or cardinality(p_table_ids) = 0 then
    raise exception 'select one or more tables' using errcode = '22023';
  end if;

  return app_hidden.release_floor_assignments(p_venue_id, p_table_ids, p_reservation_id);
end;
$$;

-- Reuse the same locked release path for status changes, including service jobs.
create or replace function app_hidden.release_closed_reservation()
returns trigger language plpgsql security definer set search_path = '' as $$
declare
  ids uuid[];
begin
  select array_agg(distinct table_id order by table_id) into ids
  from public.floor_table_assignments
  where reservation_id = new.id and venue_id = new.venue_id and released_at is null;
  if ids is not null then
    perform app_hidden.release_floor_assignments(new.venue_id, ids, new.id);
  end if;
  return new;
end;
$$;
revoke all on function app_hidden.release_closed_reservation() from public, anon, authenticated;
create trigger release_closed_reservation after update of status on public.reservations
for each row when (new.status in ('completed','cancelled','no_show') and old.status is distinct from new.status)
execute function app_hidden.release_closed_reservation();

-- Repair existing closed bookings without freeing unrelated walk-ins.
do $$
declare
  booking record;
begin
  for booking in
    select r.venue_id, r.id, array_agg(distinct a.table_id order by a.table_id) as ids
    from public.reservations r join public.floor_table_assignments a on a.reservation_id = r.id
    where r.status in ('completed','cancelled','no_show') and a.released_at is null
    group by r.venue_id, r.id
  loop
    perform app_hidden.release_floor_assignments(booking.venue_id, booking.ids, booking.id);
  end loop;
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

  for v_table_id in select unnest(p_table_ids) order by 1 loop
    perform pg_advisory_xact_lock(hashtext('floor-table:' || p_venue_id::text || ':' || v_table_id::text));
  end loop;

  -- Lock the reservation before its tables so a concurrent cancellation cannot leave a hold.
  -- Convert this booking's own hold into a seating in the same transaction.
  if exists (
    select 1 from public.floor_table_assignments a
    where a.reservation_id = p_reservation_id and a.released_at is null and a.ends_at > now()
      and (p_hold_type <> 'seated' or a.hold_type = 'seated' or not (a.table_id = any(p_table_ids)))
  ) then
    raise exception 'reservation already assigned' using errcode = '23505';
  end if;
  if p_hold_type = 'seated' then
    perform app_hidden.release_floor_assignments(p_venue_id, p_table_ids, p_reservation_id);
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
  if p_hold_type = 'seated' then
    update public.reservations set status = 'seated', seated_at = coalesce(seated_at, now())
    where id = p_reservation_id and venue_id = p_venue_id;
  end if;
end;
$$;
