-- Review fixes for later table bookings (20261216100000/20261216110000) and staff login PINs.
--
-- Floor
-- 1. save_floor_layout: a later booking leaves its table 'available', so the removal guard
--    (status only) let a layout publish delete a table that still held a booking; the
--    assignment row was cascade-deleted with it. Removal now also refuses a table with a live
--    hold.
-- 2. release_table_assignments: it reset any reserved/held/seated table with no live
--    assignment left to 'available'. A walk-in has no assignment row, so releasing a later
--    booking from a table a walk-in was sitting at freed the occupied table. It now resets a
--    table only when it released the kind of hold that set the table's status, and a later
--    booking still on the table no longer keeps the table stuck.
-- 3. update_floor_table_status: clearing a table again releases the holds of reservations that
--    are already completed, cancelled or no-show, even when they start later, so a cancelled
--    9pm booking stops blocking its window.
--
-- Staff login PINs
-- 4. Platform admins are never PIN-eligible. They are not in memberships, so the owner/admin
--    exclusion did not cover a platform admin who also holds a staff-tier membership.
-- 5. reset_staff_login_pin: a PIN signs its holder in everywhere, so a venue manager may only
--    issue one to someone whose memberships are all at venues that manager manages.
-- 6. A PIN issued by a venue manager is removed when its holder becomes a venue manager or
--    joins another venue: the issuer could no longer have issued it.

create or replace function public.save_floor_layout(
  p_venue_id uuid,
  p_floor_plan_id uuid,
  p_created jsonb default '[]'::jsonb,
  p_updated jsonb default '[]'::jsonb,
  p_removed uuid[] default '{}'::uuid[]
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_table_id uuid;
  v_row jsonb;
  v_rows integer;
  v_in_use text;
  v_duplicate text;
begin
  if not app_hidden.has_venue_role(
    p_venue_id,
    array['venue_manager', 'organization_owner', 'organization_admin']::public.app_role[]
  ) then
    raise exception 'forbidden: only managers can edit the floor layout' using errcode = '42501';
  end if;

  perform 1 from public.floor_plans where id = p_floor_plan_id and venue_id = p_venue_id;
  if not found then
    raise exception 'invalid_floor_plan: floor plan does not belong to this venue' using errcode = '42501';
  end if;

  -- One layout publish per plan at a time.
  perform pg_advisory_xact_lock(hashtext('floor-layout:' || p_floor_plan_id::text));

  -- Lock every existing table this publish touches, sorted to avoid deadlocks, using the same
  -- key as merge/split/assign/update_status.
  for v_table_id in
    select distinct t.id
    from (
      select unnest(coalesce(p_removed, '{}'::uuid[])) as id
      union all
      select (e ->> 'id')::uuid from jsonb_array_elements(coalesce(p_updated, '[]'::jsonb)) e
    ) t
    order by 1
  loop
    perform pg_advisory_xact_lock(hashtext('floor-table:' || p_venue_id::text || ':' || v_table_id::text));
  end loop;

  -- Removals: only tables that are free, not part of a merged group, and not holding a
  -- booking. A later booking leaves its table 'available', so status alone does not show it.
  if coalesce(array_length(p_removed, 1), 0) > 0 then
    select string_agg(t.label, ', ' order by t.label) into v_in_use
    from public.floor_tables t
    where t.venue_id = p_venue_id
      and t.floor_plan_id = p_floor_plan_id
      and t.id = any(p_removed)
      and (
        t.status <> 'available'
        or t.merge_group_id is not null
        or exists (
          select 1 from public.floor_table_assignments a
          where a.table_id = t.id
            and a.released_at is null
            and a.ends_at > now()
        )
      );
    if v_in_use is not null then
      raise exception 'tables_in_use: % cannot be removed while in use', v_in_use using errcode = '55006';
    end if;

    delete from public.floor_tables
    where venue_id = p_venue_id and floor_plan_id = p_floor_plan_id and id = any(p_removed);
  end if;

  -- Updates: layout columns only. Live status/seating is never touched here.
  for v_row in select * from jsonb_array_elements(coalesce(p_updated, '[]'::jsonb))
  loop
    update public.floor_tables
    set
      label = v_row ->> 'label',
      shape = v_row ->> 'shape',
      capacity = (v_row ->> 'capacity')::integer,
      x = (v_row ->> 'x')::double precision,
      y = (v_row ->> 'y')::double precision,
      width = (v_row ->> 'width')::double precision,
      height = (v_row ->> 'height')::double precision,
      rotation = coalesce((v_row ->> 'rotation')::double precision, 0),
      section = coalesce(nullif(v_row ->> 'section', ''), 'main'),
      updated_at = now()
    where id = (v_row ->> 'id')::uuid
      and venue_id = p_venue_id
      and floor_plan_id = p_floor_plan_id;
    get diagnostics v_rows = row_count;
    if v_rows = 0 then
      raise exception 'stale_layout: a table was removed by someone else; reload and try again'
        using errcode = '40001';
    end if;
  end loop;

  -- New tables. organization_id is filled in by trg_floor_tables_derive_org.
  insert into public.floor_tables (
    venue_id, floor_plan_id, label, shape, capacity, x, y, width, height, rotation, section
  )
  select
    p_venue_id,
    p_floor_plan_id,
    e ->> 'label',
    e ->> 'shape',
    (e ->> 'capacity')::integer,
    (e ->> 'x')::double precision,
    (e ->> 'y')::double precision,
    (e ->> 'width')::double precision,
    (e ->> 'height')::double precision,
    coalesce((e ->> 'rotation')::double precision, 0),
    coalesce(nullif(e ->> 'section', ''), 'main')
  from jsonb_array_elements(coalesce(p_created, '[]'::jsonb)) e;

  -- Labels must stay unique within the plan once everything is applied.
  select min(lower(trim(label))) into v_duplicate
  from public.floor_tables
  where floor_plan_id = p_floor_plan_id
  group by lower(trim(label))
  having count(*) > 1
  limit 1;
  if v_duplicate is not null then
    raise exception 'duplicate_label: more than one table is labelled "%"', v_duplicate
      using errcode = '23505';
  end if;
end;
$$;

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
declare
  v_table_id uuid;
  v_released integer;
  v_seated_ids uuid[];
  v_held_ids uuid[];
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
    and not exists (
      select 1 from public.floor_table_assignments a
      where a.venue_id = p_venue_id
        and a.table_id = t.id
        and a.released_at is null
        and a.starts_at <= now() + interval '30 minutes'
    );

  return v_released;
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
    -- Clearing the table releases every assignment that has started, and the holds of
    -- reservations that are already over. Other holds that start later (tonight's 9pm booking)
    -- stay on the table.
    update public.floor_table_assignments as a
    set released_at = now(),
        released_reason = 'table_status'
    where a.venue_id = p_venue_id
      and a.table_id = p_table_id
      and a.released_at is null
      and (
        a.starts_at <= now()
        or exists (
          select 1 from public.reservations r
          where r.id = a.reservation_id
            and r.status in ('completed', 'cancelled', 'no_show')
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
end;
$$;

create or replace function app_hidden.user_is_pin_eligible(p_user_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select p_user_id is not null
    and exists (
      select 1 from public.memberships m
      where m.user_id = p_user_id
        and m.role in ('staff', 'supervisor', 'venue_manager')
    )
    and not exists (
      select 1 from public.memberships m
      where m.user_id = p_user_id
        and m.role in ('organization_owner', 'organization_admin')
    )
    and not exists (
      select 1 from public.platform_admins pa
      where pa.user_id = p_user_id
    )
    and (
      select count(distinct m.organization_id)
      from public.memberships m
      where m.user_id = p_user_id
    ) = 1;
$$;

delete from public.staff_login_pins p
where exists (select 1 from public.platform_admins pa where pa.user_id = p.user_id);

create or replace function app_hidden.revoke_platform_admin_login_pin()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  delete from public.staff_login_pins where user_id = new.user_id;
  return null;
end;
$$;

revoke all on function app_hidden.revoke_platform_admin_login_pin()
  from public, anon, authenticated;

create trigger revoke_platform_admin_login_pin
  after insert on public.platform_admins
  for each row execute function app_hidden.revoke_platform_admin_login_pin();

-- Removes a PIN as soon as its holder stops being eligible (promoted to owner/admin, or no
-- longer a staff member), or outgrows what its issuer could have issued: a PIN handed out by
-- anyone but an organization owner/admin does not survive its holder becoming a venue manager
-- or joining another venue. Never creates one.
create or replace function app_hidden.revoke_ineligible_staff_login_pin()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user uuid := coalesce(new.user_id, old.user_id);
begin
  if not app_hidden.user_is_pin_eligible(v_user) then
    delete from public.staff_login_pins where user_id = v_user;
  elsif tg_op <> 'DELETE' then
    delete from public.staff_login_pins p
    where p.user_id = v_user
      and (
        (new.role = 'venue_manager' and (tg_op = 'INSERT' or old.role <> 'venue_manager'))
        or (tg_op = 'INSERT' and p.venue_id is distinct from new.venue_id)
      )
      and not exists (
        select 1 from public.memberships am
        where am.user_id = p.assigned_by
          and am.organization_id = p.organization_id
          and am.role in ('organization_owner', 'organization_admin')
      );
  end if;
  return null;
end;
$$;

create or replace function public.reset_staff_login_pin(
  p_venue_id uuid,
  p_user_id uuid
)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_org_id uuid;
  v_pin text;
  v_caller_is_admin boolean;
begin
  if auth.uid() is null then
    raise exception 'Must be signed in' using errcode = '42501';
  end if;

  select v.organization_id into v_org_id
  from public.venues v
  where v.id = p_venue_id;
  if v_org_id is null or not app_hidden.has_venue_role(
    p_venue_id,
    array['venue_manager', 'organization_admin', 'organization_owner']::public.app_role[]
  ) then
    raise exception 'forbidden' using errcode = '42501';
  end if;

  if not exists (
    select 1 from public.memberships m
    where m.user_id = p_user_id
      and m.organization_id = v_org_id
      and m.venue_id = p_venue_id
      and m.role in ('staff', 'supervisor', 'venue_manager')
  ) then
    raise exception 'forbidden' using errcode = '42501';
  end if;

  if exists (
    select 1 from public.memberships m
    where m.user_id = p_user_id
      and m.organization_id is distinct from v_org_id
  ) then
    raise exception 'forbidden' using errcode = '42501';
  end if;

  if not app_hidden.user_is_pin_eligible(p_user_id) then
    raise exception 'forbidden' using errcode = '42501';
  end if;

  -- The PIN signs its holder in with every membership they have. A venue manager may issue
  -- one only to someone who is not a manager anywhere and whose memberships are all at venues
  -- the caller manages; anyone else needs an organization owner or admin.
  v_caller_is_admin := app_hidden.has_venue_role(
    p_venue_id,
    array['organization_admin', 'organization_owner']::public.app_role[]
  );
  if not v_caller_is_admin and exists (
    select 1 from public.memberships m
    where m.user_id = p_user_id
      and m.organization_id = v_org_id
      and (
        m.role = 'venue_manager'
        or m.venue_id is null
        or not app_hidden.has_venue_role(
          m.venue_id,
          array['venue_manager']::public.app_role[]
        )
      )
  ) then
    raise exception 'forbidden' using errcode = '42501';
  end if;

  v_pin := app_hidden.generate_strong_4digit_pin();
  insert into public.staff_login_pins (
    user_id, organization_id, venue_id, pin_hash, failed_attempts, lock_rounds,
    locked_until, assigned_by, updated_at
  )
  values (
    p_user_id,
    v_org_id,
    p_venue_id,
    extensions.crypt(v_pin, extensions.gen_salt('bf', 10)),
    0,
    0,
    null,
    auth.uid(),
    now()
  )
  on conflict (user_id) do update
    set pin_hash = excluded.pin_hash,
        organization_id = excluded.organization_id,
        venue_id = excluded.venue_id,
        failed_attempts = 0,
        lock_rounds = 0,
        locked_until = null,
        assigned_by = auth.uid(),
        updated_at = now();

  perform app_hidden.audit_event(
    v_org_id,
    p_venue_id,
    'staff_pin.reset',
    'staff_login_pins',
    p_user_id,
    jsonb_build_object('target_user_id', p_user_id)
  );

  return v_pin;
end;
$$;
