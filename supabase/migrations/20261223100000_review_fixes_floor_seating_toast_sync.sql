-- Review fixes for floor seating and the Toast sync.
--
-- Floor
-- 1. assign_tables_to_reservation: a booking that already holds a table can be seated at, or
--    moved to, a different one. Its open holds are released and replaced in the same
--    transaction; only a booking that is already seated is refused (23505). Before this a party
--    whose held table was still occupied could not be seated anywhere, and the app has no call
--    that releases a hold.
-- 2. assign_tables_to_reservation: the reservation is marked seated before any table lock is
--    taken. That update takes the venue's BEO lock (zz_reservations_beo_hold), and closing a
--    reservation takes the same locks as reservation -> venue -> tables; seating used to take
--    them as reservation -> tables -> venue, so the two could deadlock.
-- 3. update_floor_table_status: clearing a table no longer drops the hold of a booking whose
--    party has not arrived. A later hold may sit on a table a walk-in is using; when the
--    walk-in left after the hold's start time, clearing the table released the hold and the
--    booking silently lost its table.
--
-- Toast
-- 4. toast_apply_roster: a name match needs a first (or chosen) name and a last name. With no
--    chosen name, concat_ws(' ', chosen_name, last_name) was the last name alone, so a member
--    whose display name was just that word was linked to the wrong person.
-- 5. toast_apply_roster stores the archived flag the sync now sends, so someone archived in
--    Toast keeps the hours they worked inside the window.
-- 6. toast_apply_snapshot: an empty roster changes nothing. Toast answering with no clock-ins
--    used to delete every stored employee, manual link and hour.
-- 7. link_toast_employee waits for a running sync, so an unlink cannot be undone by the
--    snapshot that was being applied.
-- 8. Removing a team member removes their Toast record and hours at once, not at the next sync.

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

  for v_table_id in select distinct t.id from unnest(p_table_ids || v_held_ids) as t(id) order by 1 loop
    perform pg_advisory_xact_lock(hashtext('floor-table:' || p_venue_id::text || ':' || v_table_id::text));
  end loop;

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
  v_rows integer;
  v_current text;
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

  select t.status into v_current
  from public.floor_tables t
  where t.venue_id = p_venue_id and t.id = p_table_id;

  if p_status in ('available', 'dirty') then
    -- Clearing the table releases every assignment that has started, and the holds of
    -- reservations that are already over. Other holds that start later (tonight's 9pm booking)
    -- stay on the table. So does a started hold whose party has not arrived, unless the table
    -- was being kept for it (reserved or held): someone else was sitting here, and the table
    -- goes back to reserved for that booking once it is available.
    update public.floor_table_assignments as a
    set released_at = now(),
        released_reason = 'table_status'
    where a.venue_id = p_venue_id
      and a.table_id = p_table_id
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
            and v_current is distinct from 'reserved'
            and v_current is distinct from 'held'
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
  where venue_id = p_venue_id and id = p_table_id;
  get diagnostics v_rows = row_count;
  if v_rows = 0 then
    raise exception 'table does not belong to this venue' using errcode = 'P0002';
  end if;

  -- A table cleared with a booking due within the lead window stays reserved for it.
  if p_status = 'available' then
    perform app_hidden.promote_due_floor_holds(p_table_id);
  end if;
end;
$$;

-- Applies the roster the sync found: p_employees is the Toast employees who worked inside the
-- sync window (the caller already dropped the rest). Only those who match someone already in the
-- app are kept:
--   1. an existing link;
--   2. otherwise an exact email match, or an exact full-name match (first or chosen name, then
--      last name) against the member's display name, and only when exactly one Toast employee
--      and one member share it.
-- Everyone else, and anyone blocked, is not stored. Employees stored earlier who are no longer in
-- the kept set (stopped working, or no longer matching) are removed with their links and hours.
-- Returns the kept employee guids.
create or replace function public.toast_apply_roster(p_connection_id uuid, p_employees jsonb)
returns text[]
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_venue_id uuid;
  v_org_id uuid;
  v_kept text[];
begin
  select c.venue_id, c.organization_id into v_venue_id, v_org_id
  from public.toast_connections c where c.id = p_connection_id;
  if v_venue_id is null then
    return '{}';
  end if;

  drop table if exists toast_roster_candidates, toast_roster_members, toast_roster_pairs,
    toast_roster_matches, toast_roster_keep;

  create temporary table toast_roster_candidates on commit drop as
  select
    (e ->> 'guid') as guid,
    nullif(trim(e ->> 'first_name'), '') as first_name,
    nullif(trim(e ->> 'last_name'), '') as last_name,
    nullif(trim(e ->> 'chosen_name'), '') as chosen_name,
    nullif(lower(trim(e ->> 'email')), '') as email,
    coalesce((e ->> 'deleted')::boolean, false) as deleted
  from jsonb_array_elements(coalesce(p_employees, '[]'::jsonb)) e
  where nullif(trim(e ->> 'guid'), '') is not null
    and not exists (select 1 from public.toast_blocked_employees b
                    where b.connection_id = p_connection_id and b.employee_guid = (e ->> 'guid'));

  create temporary table toast_roster_members on commit drop as
  select distinct m.user_id,
         nullif(lower(u.email), '') as email,
         nullif(lower(trim(p.display_name)), '') as full_name
  from public.memberships m
  join auth.users u on u.id = m.user_id
  left join public.profiles p on p.id = m.user_id
  where m.organization_id = v_org_id
    and (m.venue_id = v_venue_id
         or (m.venue_id is null and m.role in ('organization_owner', 'organization_admin')));

  -- Candidate -> member pairs by email or full name. A name needs both of its parts: a last
  -- name alone is not a match.
  create temporary table toast_roster_pairs on commit drop as
  select distinct c.guid, mb.user_id
  from toast_roster_candidates c
  join toast_roster_members mb
    on (c.email is not null and mb.email = c.email)
    or (mb.full_name is not null and c.last_name is not null and (
          (c.first_name is not null and mb.full_name = lower(c.first_name || ' ' || c.last_name))
          or (c.chosen_name is not null and mb.full_name = lower(c.chosen_name || ' ' || c.last_name))));

  create temporary table toast_roster_matches on commit drop as
  select guid, user_id from toast_roster_pairs
  where guid in (select guid from toast_roster_pairs group by 1 having count(*) = 1)
    and user_id in (select user_id from toast_roster_pairs group by 1 having count(*) = 1);

  -- Keep: an existing link, or a new unique match. A member linked to a different employee keeps
  -- that link.
  create temporary table toast_roster_keep on commit drop as
  select c.guid, tm.staff_id as user_id, false as is_new
  from toast_roster_candidates c
  join public.toast_employee_mappings tm
    on tm.connection_id = p_connection_id and tm.employee_guid = c.guid
  union all
  select ma.guid, ma.user_id, true
  from toast_roster_matches ma
  where not exists (select 1 from public.toast_employee_mappings tm
                    where tm.connection_id = p_connection_id
                      and (tm.employee_guid = ma.guid or tm.staff_id = ma.user_id));

  select coalesce(array_agg(guid), '{}') into v_kept from toast_roster_keep;

  -- Remove everyone stored earlier who is not kept now (their mapping cascades) and their hours.
  delete from public.toast_time_entries te
  where te.connection_id = p_connection_id and te.employee_guid <> all (v_kept);
  delete from public.toast_employees e
  where e.connection_id = p_connection_id and e.employee_guid <> all (v_kept);

  insert into public.toast_employees (connection_id, employee_guid, first_name, last_name, chosen_name, email, deleted, synced_at)
  select p_connection_id, c.guid, c.first_name, c.last_name, c.chosen_name, c.email, c.deleted, now()
  from toast_roster_candidates c
  where c.guid = any (v_kept)
  on conflict (connection_id, employee_guid) do update
    set first_name = excluded.first_name,
        last_name = excluded.last_name,
        chosen_name = excluded.chosen_name,
        email = excluded.email,
        deleted = excluded.deleted,
        synced_at = excluded.synced_at;

  insert into public.toast_employee_mappings (connection_id, employee_guid, staff_id, linked_by, auto_linked, linked_at)
  select p_connection_id, k.guid, k.user_id, null, true, now()
  from toast_roster_keep k
  where k.is_new;

  return v_kept;
end;
$$;

create or replace function public.toast_apply_snapshot(
  p_connection_id uuid, p_lease_until timestamptz, p_from timestamptz, p_to timestamptz,
  p_employees jsonb, p_entries jsonb
) returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  kept text[];
  written integer := 0;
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

  if jsonb_array_length(p_employees) = 0 then
    -- Nobody clocked in inside the window (the venue was closed, or Toast answered with an empty
    -- list). Applying that would delete every stored employee, manual link and hour, so the
    -- stored data is left as it is.
    select coalesce(array_agg(e.employee_guid), '{}') into kept
    from public.toast_employees e where e.connection_id = p_connection_id;
  else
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
  end if;

  update public.toast_connections set status = 'connected', last_sync_status = 'succeeded',
    last_sync_at = clock_timestamp(), last_error = null, sync_lease_until = null
    where id = p_connection_id;
  return jsonb_build_object('employees', cardinality(kept), 'entries', written);
end;
$$;

-- Manager-reviewed link between a Toast employee and a venue team member. Null unlinks.
create or replace function public.link_toast_employee(
  p_connection_id uuid,
  p_employee_guid text,
  p_staff_id uuid
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_venue_id uuid;
  v_org_id uuid;
begin
  select c.venue_id, c.organization_id into v_venue_id, v_org_id
  from public.toast_connections c
  where c.id = p_connection_id;

  if auth.uid() is null or v_venue_id is null or not app_hidden.has_venue_role(
    v_venue_id,
    array['venue_manager', 'organization_owner', 'organization_admin']::public.app_role[]
  ) then
    raise exception 'Not allowed to manage this Toast connection' using errcode = '42501';
  end if;

  -- toast_apply_snapshot holds this row while it writes: wait for it, so a sync that is being
  -- applied cannot put back what an unlink removes.
  perform 1 from public.toast_connections c where c.id = p_connection_id for update;

  if not exists (
    select 1 from public.toast_employees e
    where e.connection_id = p_connection_id and e.employee_guid = p_employee_guid
  ) then
    raise exception 'Unknown Toast employee' using errcode = 'P0002';
  end if;

  if p_staff_id is null then
    -- Unlinking removes the Toast employee and their hours from the app and blocks them from
    -- syncing again.
    insert into public.toast_blocked_employees (connection_id, employee_guid, blocked_by)
    values (p_connection_id, p_employee_guid, auth.uid())
    on conflict (connection_id, employee_guid) do nothing;
    delete from public.toast_time_entries
    where connection_id = p_connection_id and employee_guid = p_employee_guid;
    delete from public.toast_employees
    where connection_id = p_connection_id and employee_guid = p_employee_guid;
    return;
  end if;

  if not exists (
    select 1 from public.memberships m
    where m.user_id = p_staff_id
      and m.organization_id = v_org_id
      and (m.venue_id = v_venue_id
           or (m.venue_id is null and m.role in ('organization_owner', 'organization_admin')))
  ) then
    raise exception 'That person is not a member of this venue' using errcode = '22023';
  end if;

  -- A team member maps to at most one Toast employee: moving a link replaces the old one.
  delete from public.toast_employee_mappings
  where connection_id = p_connection_id
    and staff_id = p_staff_id
    and employee_guid <> p_employee_guid;

  insert into public.toast_employee_mappings
    (connection_id, employee_guid, staff_id, linked_by, auto_linked, linked_at)
  values (p_connection_id, p_employee_guid, p_staff_id, auth.uid(), false, now())
  on conflict (connection_id, employee_guid) do update
    set staff_id = excluded.staff_id,
        linked_by = excluded.linked_by,
        auto_linked = false,
        linked_at = excluded.linked_at;
end;
$$;

-- A removed team member must not keep their Toast record: their hours, wage and tips would stay
-- stored (and keep showing in the sales totals) until someone ran the next sync.
create or replace function app_hidden.unlink_toast_on_membership_delete()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_gone record;
begin
  for v_gone in
    select tm.connection_id, tm.employee_guid
    from public.toast_employee_mappings tm
    join public.toast_connections c on c.id = tm.connection_id
    where tm.staff_id = old.user_id
      and c.organization_id = old.organization_id
      and (old.venue_id is null or c.venue_id = old.venue_id)
      and not exists (
        select 1 from public.memberships m
        where m.user_id = old.user_id
          and m.organization_id = c.organization_id
          and m.id <> old.id
          and (m.venue_id = c.venue_id
               or (m.venue_id is null and m.role in ('organization_owner', 'organization_admin')))
      )
  loop
    delete from public.toast_time_entries te
    where te.connection_id = v_gone.connection_id and te.employee_guid = v_gone.employee_guid;
    -- The mapping cascades from the employee row.
    delete from public.toast_employees e
    where e.connection_id = v_gone.connection_id and e.employee_guid = v_gone.employee_guid;
  end loop;
  return old;
end;
$$;
