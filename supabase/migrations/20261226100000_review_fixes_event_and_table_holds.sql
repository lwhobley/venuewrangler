-- Review fixes: private-event holds, rescheduled table holds, merged tables, bottle breakdowns.

-- ---------------------------------------------------------------------------
-- Changing the date of an amended event leaves its booking at the old time until the event is
-- confirmed again. Only the new date was protected, so the old one could be double-booked. The
-- booking's own window is now protected too, wherever the event order says it should be.
-- ---------------------------------------------------------------------------
create or replace function app_hidden.guard_reservation_against_confirmed_beos()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform pg_advisory_xact_lock(
    hashtextextended('beo-reservation:' || new.venue_id::text, 0)
  );

  if new.status not in ('cancelled', 'no_show') and (
    exists (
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
    ) or exists (
      select 1
      from public.reservations held
      join public.crm_beos b on b.id = held.beo_id
      where held.venue_id = new.venue_id
        and held.id <> new.id
        and held.status not in ('cancelled', 'no_show')
        and b.status in ('confirmed', 'amended')
        and new.beo_id is distinct from b.id
        and new.reservation_time < held.reservation_time + make_interval(mins => held.duration_minutes)
        and new.reservation_time + make_interval(mins => new.duration_minutes) > held.reservation_time
    )
  ) then
    raise exception 'reservation_hold_conflict: the requested time overlaps a confirmed event'
      using errcode = '23505';
  end if;
  return new;
end;
$$;

-- ---------------------------------------------------------------------------
-- Moving a booking moves the tables held for it. The holds used to stay at the old time.
-- ---------------------------------------------------------------------------
create function app_hidden.reschedule_reservation_holds()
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
    where a.table_id = any (v_ids) and a.released_at is null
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
revoke all on function app_hidden.reschedule_reservation_holds() from public, anon, authenticated;
create trigger reschedule_reservation_holds
  after update of reservation_time, duration_minutes on public.reservations
  for each row
  when (new.status in ('pending', 'confirmed') and (
    new.reservation_time is distinct from old.reservation_time
    or new.duration_minutes is distinct from old.duration_minutes
  ))
  execute function app_hidden.reschedule_reservation_holds();

-- ---------------------------------------------------------------------------
-- Seating a booking seats its whole merged group, so a hold on any table in the group counts.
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
  v_until timestamptz;
begin
  -- assign_tables_to_reservation marks the booking seated itself, then assigns the tables.
  if app_hidden.privilege_gate_is_open('floor_assignment') then
    return new;
  end if;

  select array_agg(distinct a.table_id), max(a.ends_at) into v_ids, v_until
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
-- A photo suggestion is a whole percent, like the confirmed level. The app cannot read others.
-- ---------------------------------------------------------------------------
create or replace function app_hidden.inventory_bottle_detail_quantity(p_detail jsonb)
returns numeric language plpgsql immutable set search_path = '' as $$
declare
  v_open jsonb;
  v_total numeric;
  v_percent numeric;
  v_suggested jsonb;
begin
  if jsonb_typeof(p_detail) is distinct from 'object'
     or p_detail - array['sealed', 'open'] <> '{}'::jsonb
     or jsonb_typeof(p_detail -> 'sealed') is distinct from 'number'
     or jsonb_typeof(p_detail -> 'open') is distinct from 'array' then
    raise exception 'Invalid bottle breakdown' using errcode = '22023';
  end if;
  v_total := (p_detail ->> 'sealed')::numeric;
  if v_total < 0 or v_total > 100000 or v_total <> trunc(v_total)
     or jsonb_array_length(p_detail -> 'open') > 100 then
    raise exception 'Invalid bottle breakdown' using errcode = '22023';
  end if;

  for v_open in select value from jsonb_array_elements(p_detail -> 'open') loop
    if jsonb_typeof(v_open) is distinct from 'object'
       or v_open - array['percent', 'source', 'suggested'] <> '{}'::jsonb
       or jsonb_typeof(v_open -> 'percent') is distinct from 'number'
       or coalesce(v_open ->> 'source', '') not in ('photo', 'manual') then
      raise exception 'Invalid bottle breakdown' using errcode = '22023';
    end if;
    v_percent := (v_open ->> 'percent')::numeric;
    if v_percent < 0 or v_percent > 100 or v_percent <> trunc(v_percent) then
      raise exception 'Invalid bottle breakdown' using errcode = '22023';
    end if;
    v_total := v_total + v_percent / 100;
    v_suggested := coalesce(v_open -> 'suggested', 'null'::jsonb);
    if v_suggested <> 'null'::jsonb then
      if jsonb_typeof(v_suggested) <> 'number' then
        raise exception 'Invalid bottle breakdown' using errcode = '22023';
      end if;
      v_percent := (v_suggested #>> '{}')::numeric;
      if v_percent < 0 or v_percent > 100 or v_percent <> trunc(v_percent) then
        raise exception 'Invalid bottle breakdown' using errcode = '22023';
      end if;
    end if;
  end loop;
  return v_total;
end;
$$;
