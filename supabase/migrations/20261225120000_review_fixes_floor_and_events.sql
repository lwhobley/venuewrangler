-- Review fixes: floor, reservations, private events and live lists.

-- Realtime can only match a DELETE to a filtered stream when the old row carries the filter
-- column. Without this, unticking a checklist item or deleting a table never reached other phones.
alter table public.checklist_item_checks replica identity full;
alter table public.floor_tables replica identity full;

-- ---------------------------------------------------------------------------
-- Marking a booking seated (reservations list) seats it at the table held for it. The table used
-- to stay "reserved", and the party could then never be given a table.
-- ---------------------------------------------------------------------------
create or replace function app_hidden.seat_reservation_holds()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_ids uuid[];
  v_id uuid;
begin
  -- assign_tables_to_reservation marks the booking seated itself, then assigns the tables.
  if app_hidden.privilege_gate_is_open('floor_assignment') then
    return new;
  end if;

  select array_agg(distinct a.table_id) into v_ids
  from public.floor_table_assignments a
  where a.reservation_id = new.id and a.venue_id = new.venue_id
    and a.released_at is null and a.ends_at > now();
  if v_ids is null then
    return new;
  end if;

  v_ids := app_hidden.floor_group_ids(new.venue_id, v_ids);
  foreach v_id in array v_ids loop
    perform pg_advisory_xact_lock(hashtext('floor-table:' || new.venue_id::text || ':' || v_id::text));
  end loop;

  -- Someone else is at the table, or due there first: leave it alone. The party can be given
  -- another table with move_seated_reservation.
  if exists (
    select 1 from public.floor_tables t
    where t.venue_id = new.venue_id and t.id = any (v_ids)
      and t.status not in ('available', 'reserved', 'held')
  ) or exists (
    select 1
    from public.floor_table_assignments mine
    join public.floor_table_assignments other
      on other.table_id = mine.table_id and other.id <> mine.id
    where mine.reservation_id = new.id and mine.released_at is null and mine.ends_at > now()
      and other.released_at is null
      and other.reservation_id is distinct from new.id
      and other.ends_at > now() and other.starts_at < mine.ends_at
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
revoke all on function app_hidden.seat_reservation_holds() from public, anon, authenticated;
create trigger seat_reservation_holds
  after update of status on public.reservations
  for each row
  when (new.status = 'seated' and old.status in ('pending', 'confirmed'))
  execute function app_hidden.seat_reservation_holds();


CREATE OR REPLACE FUNCTION public.assign_tables_to_reservation(p_venue_id uuid, p_table_ids uuid[], p_reservation_id uuid, p_hold_type text DEFAULT 'reserved'::text, p_starts_at timestamp with time zone DEFAULT now(), p_ends_at timestamp with time zone DEFAULT (now() + '01:30:00'::interval))
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
    perform app_hidden.open_privilege_gate('floor_assignment');
    update public.reservations set status = 'seated', seated_at = coalesce(seated_at, now())
    where id = p_reservation_id and venue_id = p_venue_id;
    perform app_hidden.close_privilege_gate('floor_assignment');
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
$function$;


-- Moves a party that is already seated, with or without a table, to these tables. Separate from
-- assign_tables_to_reservation so a stale screen cannot move a seated party by accident.
create or replace function public.move_seated_reservation(
  p_venue_id uuid,
  p_table_ids uuid[],
  p_reservation_id uuid
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_res public.reservations;
  v_table_id uuid;
  v_current_ids uuid[];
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

  select * into v_res from public.reservations r
  where r.id = p_reservation_id and r.venue_id = p_venue_id for update;
  if not found then
    raise exception 'reservation does not belong to this venue' using errcode = '23503';
  end if;
  if v_res.status in ('cancelled', 'no_show', 'completed') then
    raise exception 'cannot assign tables to a closed reservation' using errcode = '23514';
  end if;
  if v_res.status <> 'seated' then
    raise exception 'only a seated party can be moved' using errcode = '22023';
  end if;

  -- Same lock order as assign_tables_to_reservation: reservation row, then tables by id.
  select coalesce(array_agg(distinct a.table_id), '{}'::uuid[]) into v_current_ids
  from public.floor_table_assignments a
  where a.reservation_id = p_reservation_id and a.venue_id = p_venue_id and a.released_at is null;
  v_current_ids := app_hidden.floor_group_ids(p_venue_id, v_current_ids);
  for v_table_id in select distinct t.id from unnest(p_table_ids || v_current_ids) as t(id) order by 1 loop
    perform pg_advisory_xact_lock(hashtext('floor-table:' || p_venue_id::text || ':' || v_table_id::text));
  end loop;
  perform 1 from public.floor_tables t
    where t.venue_id = p_venue_id and t.id = any (p_table_ids) order by t.id for update;
  if exists (
    select 1 from public.floor_tables t
    join public.floor_tables sibling on sibling.venue_id = t.venue_id
      and sibling.merge_group_id = t.merge_group_id
    where t.venue_id = p_venue_id and t.id = any (p_table_ids)
      and not (sibling.id = any (p_table_ids))
  ) then
    raise exception 'select the entire merged table' using errcode = '22023';
  end if;

  -- Already sitting at exactly these tables (a double tap).
  if v_current_ids @> p_table_ids and p_table_ids @> v_current_ids and not exists (
    select 1 from public.floor_tables t
    where t.venue_id = p_venue_id and t.id = any (p_table_ids) and t.status <> 'seated'
  ) then
    raise exception 'reservation already assigned' using errcode = '23505';
  end if;

  if cardinality(v_current_ids) > 0 then
    perform app_hidden.release_floor_assignments(p_venue_id, v_current_ids, p_reservation_id);
  end if;

  select count(*)::integer, coalesce(sum(t.capacity), 0)::integer
    into v_table_count, v_total_capacity
  from public.floor_tables t
  where t.venue_id = p_venue_id and t.id = any (p_table_ids) and t.status = 'available';
  if v_table_count <> cardinality(p_table_ids) then
    raise exception 'one or more selected tables are unavailable at this venue'
      using errcode = '22023';
  end if;
  if v_total_capacity < v_res.party_size then
    raise exception 'selected table capacity is below the reservation party size'
      using errcode = '23514';
  end if;

  insert into public.floor_table_assignments (table_id, reservation_id, hold_type, starts_at, ends_at)
  select t.id, p_reservation_id, 'seated', now(),
         now() + make_interval(mins => v_res.duration_minutes)
  from unnest(p_table_ids) as t(id);

  update public.floor_tables
     set status = 'seated', seated_at = now(), last_activity_at = now(), updated_at = now()
   where venue_id = p_venue_id and id = any (p_table_ids);
end;
$$;
revoke all on function public.move_seated_reservation(uuid, uuid[], uuid) from public, anon;
grant execute on function public.move_seated_reservation(uuid, uuid[], uuid) to authenticated;

-- Deleting a booking frees the table it held; the hold used to outlive it with no owner.
create or replace function app_hidden.release_deleted_reservation()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_ids uuid[];
begin
  select array_agg(distinct a.table_id order by a.table_id) into v_ids
  from public.floor_table_assignments a
  where a.reservation_id = old.id and a.venue_id = old.venue_id and a.released_at is null;
  -- When the venue itself is being deleted its tables go with it.
  if v_ids is not null and exists (select 1 from public.venues v where v.id = old.venue_id) then
    perform app_hidden.release_floor_assignments(old.venue_id, v_ids, old.id);
  end if;
  return old;
end;
$$;
revoke all on function app_hidden.release_deleted_reservation() from public, anon, authenticated;
create trigger release_deleted_reservation
  before delete on public.reservations
  for each row execute function app_hidden.release_deleted_reservation();

-- ---------------------------------------------------------------------------
-- Private events. The event order (BEO) is the source of truth for date and size; staff may seat
-- and complete the booking, and nobody may revive the booking of a cancelled event.
-- ---------------------------------------------------------------------------
create or replace function app_hidden.guard_private_event_reservation()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_beo_status text;
begin
  if old.beo_id is null or auth.uid() is null or app_hidden.account_deletion_in_progress() then
    return new;
  end if;
  select b.status into v_beo_status from public.crm_beos b where b.id = old.beo_id;

  if v_beo_status = 'cancelled' and new.status is distinct from old.status
     and new.status not in ('cancelled', 'no_show') then
    raise exception 'This event was cancelled. Confirm its event order again first.'
      using errcode = '42501';
  end if;

  if app_hidden.has_venue_role(
    old.venue_id,
    array['venue_manager', 'organization_owner', 'organization_admin']::public.app_role[]
  ) then
    return new;
  end if;

  if new.beo_id is distinct from old.beo_id and v_beo_status is not null then
    raise exception 'Only managers may detach a private event from its reservation'
      using errcode = '42501';
  end if;
  if new.status = 'cancelled' and old.status is distinct from 'cancelled' then
    raise exception 'Only managers may cancel a private event' using errcode = '42501';
  end if;
  if (new.status is distinct from old.status and new.status not in ('seated', 'completed'))
     or new.reservation_time is distinct from old.reservation_time
     or new.duration_minutes is distinct from old.duration_minutes
     or new.party_size is distinct from old.party_size then
    raise exception 'Only managers may change a private event' using errcode = '42501';
  end if;
  return new;
end;
$$;


CREATE OR REPLACE FUNCTION app_hidden.crm_beos_sync_reservation()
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
  if v_sync then
    perform pg_advisory_xact_lock(hashtextextended('beo:' || new.venue_id::text, 0));
    select id into v_existing from public.reservations where beo_id = new.id;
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


-- An amended event still has its booking, so it still holds the room.

CREATE OR REPLACE FUNCTION app_hidden.guard_reservation_against_confirmed_beos()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  perform pg_advisory_xact_lock(
    hashtextextended('beo-reservation:' || new.venue_id::text, 0)
  );

  if new.status not in ('cancelled', 'no_show') and exists (
    select 1
    from public.crm_beos b
    where b.venue_id = new.venue_id
      and (b.status = 'confirmed' or (b.status = 'amended' and exists (
        select 1 from public.reservations held
        where held.beo_id = b.id and held.status not in ('cancelled', 'no_show')
      )))
      and b.event_date is not null
      and new.beo_id is distinct from b.id
      and new.reservation_time < b.event_date + interval '240 minutes'
      and new.reservation_time + make_interval(mins => new.duration_minutes) > b.event_date
  ) then
    raise exception 'reservation_hold_conflict: the requested time overlaps a confirmed event'
      using errcode = '23505';
  end if;
  return new;
end;
$function$;
