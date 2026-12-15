-- Audit 3 database integrity (H1, H2, M1, M2, L6).
--
-- H1: Unify owner-set mutations on one advisory key (`org-owners:`) and take that lock
--     before last-owner checks (and before membership row locks that could deadlock with
--     account deletion).
-- H2: Venue-scoped idempotency for inventory_start_count_once — client request id is not the
--     inventory_counts PK, so one venue cannot claim or probe another's count UUID.
-- M1: Revoke client EXECUTE on unchecked save_floor_layout (checked RPC remains callable).
-- M2: Floor status / assign / merge integrity — missing table id fails; available/dirty
--     releases all live assignments; assign/merge reject occupied or invalid statuses.
-- L6: Revoke client EXECUTE on legacy non-idempotent inventory_start_count.

-- ---------------------------------------------------------------------------
-- H1: request_account_deletion shares org-owners lock with remove/demote.
-- ---------------------------------------------------------------------------
create or replace function public.request_account_deletion(p_reason text default null)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_org_id uuid;
begin
  if auth.uid() is null then
    raise exception 'Must be signed in to delete your account' using errcode = '42501';
  end if;
  -- Same key as change_member_role / remove_member so a concurrent demotion/removal cannot
  -- pass "not last owner" while this deletion also passes and leave the org ownerless.
  for v_org_id in
    select distinct organization_id from public.memberships
    where user_id = auth.uid() and role = 'organization_owner'
    order by organization_id
  loop
    perform pg_advisory_xact_lock(hashtextextended('org-owners:' || v_org_id::text, 0));
  end loop;
  return public.request_account_deletion_impl(p_reason);
end;
$$;

revoke all on function public.request_account_deletion(text) from public, anon;
grant execute on function public.request_account_deletion(text) to authenticated;

-- Take the org-owners lock before FOR UPDATE on the membership row so account deletion
-- (which locks org-owners first, then deletes memberships) cannot deadlock with demote/remove.
create or replace function public.change_member_role(
  p_membership_id uuid,
  p_new_role public.app_role
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_org_id uuid;
  v_m public.memberships;
  v_org_level boolean;
begin
  if auth.uid() is null then
    raise exception 'Must be signed in' using errcode = '42501';
  end if;

  select organization_id into v_org_id
  from public.memberships
  where id = p_membership_id;
  if v_org_id is null then
    raise exception 'forbidden' using errcode = '42501';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('org-owners:' || v_org_id::text, 0));

  select * into v_m from public.memberships where id = p_membership_id for update;
  if not found then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if v_m.organization_id is distinct from v_org_id then
    raise exception 'forbidden' using errcode = '42501';
  end if;

  if v_m.user_id <> auth.uid()
     and not app_hidden.can_manage_member_role(v_m.organization_id, v_m.venue_id, v_m.role) then
    raise exception 'forbidden' using errcode = '42501';
  end if;

  v_org_level := v_m.venue_id is null;
  if v_org_level and p_new_role not in ('organization_owner', 'organization_admin') then
    raise exception 'role_not_allowed' using errcode = 'P0001';
  end if;
  if not v_org_level and p_new_role not in ('venue_manager', 'supervisor', 'staff') then
    raise exception 'role_not_allowed' using errcode = 'P0001';
  end if;

  if v_m.user_id <> auth.uid()
     and not app_hidden.can_manage_member_role(v_m.organization_id, v_m.venue_id, p_new_role) then
    raise exception 'forbidden' using errcode = '42501';
  end if;

  if p_new_role = v_m.role then
    return;
  end if;

  if v_m.user_id = auth.uid() then
    if not (v_m.role = 'organization_owner' and p_new_role = 'organization_admin') then
      raise exception 'cannot_modify_self' using errcode = 'P0001';
    end if;
  end if;

  if (v_m.role in ('organization_owner', 'organization_admin', 'venue_manager')
      or p_new_role in ('organization_owner', 'organization_admin', 'venue_manager'))
     and not app_hidden.mfa_satisfied() then
    raise exception 'mfa_required' using errcode = '42501';
  end if;

  if v_m.role = 'organization_owner' and p_new_role <> 'organization_owner' and not exists (
    select 1 from public.memberships o
    where o.organization_id = v_m.organization_id and o.role = 'organization_owner' and o.id <> v_m.id
  ) then
    raise exception 'last_owner' using errcode = 'P0001';
  end if;

  update public.memberships set role = p_new_role where id = v_m.id;

  perform app_hidden.audit_event(
    v_m.organization_id, v_m.venue_id, 'member.change_role', 'memberships', v_m.id,
    jsonb_build_object('user_id', v_m.user_id, 'from', v_m.role, 'to', p_new_role)
  );
end;
$$;

create or replace function public.remove_member(p_membership_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_org_id uuid;
  v_m public.memberships;
begin
  if auth.uid() is null then
    raise exception 'Must be signed in' using errcode = '42501';
  end if;

  select organization_id into v_org_id
  from public.memberships
  where id = p_membership_id;
  if v_org_id is null then
    raise exception 'forbidden' using errcode = '42501';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('org-owners:' || v_org_id::text, 0));

  select * into v_m from public.memberships where id = p_membership_id for update;
  if not found then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if v_m.organization_id is distinct from v_org_id then
    raise exception 'forbidden' using errcode = '42501';
  end if;

  if v_m.user_id = auth.uid() then
    raise exception 'cannot_modify_self' using errcode = 'P0001';
  end if;

  if not app_hidden.can_manage_member_role(v_m.organization_id, v_m.venue_id, v_m.role) then
    raise exception 'forbidden' using errcode = '42501';
  end if;

  if v_m.role in ('organization_owner', 'organization_admin', 'venue_manager')
     and not app_hidden.mfa_satisfied() then
    raise exception 'mfa_required' using errcode = '42501';
  end if;

  if v_m.role = 'organization_owner' and not exists (
    select 1 from public.memberships o
    where o.organization_id = v_m.organization_id and o.role = 'organization_owner' and o.id <> v_m.id
  ) then
    raise exception 'last_owner' using errcode = 'P0001';
  end if;

  delete from public.memberships where id = v_m.id;

  update public.push_tokens pt
     set enabled = false, disabled_at = coalesce(pt.disabled_at, now())
   where pt.user_id = v_m.user_id
     and pt.organization_id = v_m.organization_id
     and pt.enabled
     and not exists (
       select 1 from public.memberships mm
       where mm.user_id = v_m.user_id
         and mm.organization_id = pt.organization_id
         and (mm.venue_id is null or mm.venue_id = pt.venue_id)
     );

  perform app_hidden.audit_event(
    v_m.organization_id, v_m.venue_id, 'member.remove', 'memberships', v_m.id,
    jsonb_build_object('user_id', v_m.user_id, 'role', v_m.role)
  );
end;
$$;

-- ---------------------------------------------------------------------------
-- H2: venue-scoped inventory count start idempotency.
-- ---------------------------------------------------------------------------
alter table public.inventory_counts
  add column if not exists client_request_id uuid;

comment on column public.inventory_counts.client_request_id is
  'Client idempotency token scoped per venue; distinct from inventory_counts.id.';

create unique index if not exists inventory_counts_venue_client_request_uidx
  on public.inventory_counts (venue_id, client_request_id)
  where client_request_id is not null;

create or replace function public.inventory_start_count_once(
  p_request_id uuid,
  p_venue uuid,
  p_type text default 'full',
  p_area uuid default null,
  p_category uuid default null,
  p_subcategory uuid default null,
  p_notes text default null
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  cid uuid;
  org uuid;
  existing public.inventory_counts;
begin
  perform app_hidden.inventory_assert_manager(p_venue);
  perform pg_advisory_xact_lock(hashtextextended(p_venue::text, 0));
  if p_request_id is null then
    raise exception 'Count request ID is required' using errcode = '22023';
  end if;

  -- Lookup is venue-scoped: another venue's inventory_counts.id is not a global PK claim.
  select * into existing
  from public.inventory_counts
  where venue_id = p_venue
    and client_request_id = p_request_id;
  if found then
    if existing.started_by is distinct from auth.uid()
      or existing.area_id is distinct from p_area
      or existing.category_id is distinct from p_category
      or existing.subcategory_id is distinct from p_subcategory
      or existing.count_type is distinct from p_type
      or existing.notes is distinct from p_notes
    then
      raise exception 'The count request was already used' using errcode = '23505';
    end if;
    return existing.id;
  end if;

  select organization_id into org from public.venues where id = p_venue;
  if (p_area is not null and not exists (
        select 1 from public.inventory_areas
        where id = p_area and venue_id = p_venue and is_active))
    or (p_category is not null and not exists (
        select 1 from public.inventory_categories
        where id = p_category and organization_id = org and is_active))
    or (p_subcategory is not null and not exists (
        select 1 from public.inventory_subcategories
        where id = p_subcategory and organization_id = org
          and (p_category is null or category_id = p_category) and is_active))
  then
    raise exception 'Invalid count scope' using errcode = '22023';
  end if;

  insert into public.inventory_counts (
    organization_id, venue_id, area_id, category_id, subcategory_id,
    count_type, started_by, notes, client_request_id
  )
  values (
    org, p_venue, p_area, p_category, p_subcategory,
    p_type, auth.uid(), p_notes, p_request_id
  )
  returning id into cid;

  insert into public.inventory_count_items (
    organization_id, venue_id, count_id, inventory_item_id, stock_id,
    item_name, location_name, count_unit, size_label, previous_quantity,
    stock_version, unit_cost_snapshot
  )
  select
    org, p_venue, cid, i.id, s.id, i.name,
    a.name || coalesce(' / ' || sa.name, ''),
    case when i.count_unit = 'Custom' then i.custom_count_unit else i.count_unit end,
    case when i.size_amount is not null then i.size_amount::text || ' ' || i.size_unit end,
    s.quantity, s.version, i.unit_cost_usd
  from public.inventory_stock s
  join public.inventory_items i on i.id = s.inventory_item_id
  join public.inventory_areas a on a.id = s.area_id
  left join public.inventory_sub_areas sa on sa.id = s.sub_area_id
  where s.venue_id = p_venue
    and i.is_active and a.is_active and (sa.id is null or sa.is_active)
    and (p_area is null or s.area_id = p_area)
    and (p_category is null or i.category_id = p_category)
    and (p_subcategory is null or i.subcategory_id = p_subcategory);
  if not found then
    raise exception 'No active stock locations match this count' using errcode = '22023';
  end if;
  return cid;
end;
$$;

revoke all on function public.inventory_start_count_once(uuid, uuid, text, uuid, uuid, uuid, text)
  from public, anon;
grant execute on function public.inventory_start_count_once(uuid, uuid, text, uuid, uuid, uuid, text)
  to authenticated;

-- L6: app uses inventory_start_count_once; keep the legacy function for DEFINER callers/tests
-- that run as a privileged role, but not for authenticated clients.
revoke all on function public.inventory_start_count(uuid, text, uuid, uuid, uuid, text)
  from public, anon, authenticated;

-- M1: unchecked layout publish must not be client-callable (OCC bypass).
revoke all on function public.save_floor_layout(uuid, uuid, jsonb, jsonb, uuid[])
  from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- M2: floor table status / assign / merge integrity.
-- ---------------------------------------------------------------------------
-- Releasing the last live assignment must free the table status; otherwise assign's
-- available-only rule would make a released table permanently unassignable.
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

  update public.floor_table_assignments as a
  set released_at = now(),
      released_reason = 'released'
  where a.venue_id = p_venue_id
    and a.table_id = any(p_table_ids)
    and a.released_at is null
    and (p_reservation_id is null or a.reservation_id = p_reservation_id);
  get diagnostics v_released = row_count;

  update public.floor_tables t
  set status = 'available',
      seated_at = null,
      last_activity_at = now(),
      updated_at = now()
  where t.venue_id = p_venue_id
    and t.id = any(p_table_ids)
    and t.status in ('reserved', 'held', 'seated')
    and not exists (
      select 1 from public.floor_table_assignments a
      where a.venue_id = p_venue_id
        and a.table_id = t.id
        and a.released_at is null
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
    -- Clearing the table releases every live assignment, not only terminal reservations.
    update public.floor_table_assignments as a
    set released_at = now(),
        released_reason = 'table_status'
    where a.venue_id = p_venue_id
      and a.table_id = p_table_id
      and a.released_at is null;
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

  -- Only free tables may be assigned; seated/reserved/held/dirty/oos are rejected here
  -- rather than relying solely on the overlap trigger.
  select count(*)::integer, coalesce(sum(t.capacity), 0)::integer
    into v_table_count, v_total_capacity
  from public.floor_tables t
  where t.venue_id = p_venue_id and t.id = any(p_table_ids)
    and (t.is_reservable or p_hold_type = 'seated')
    and t.status = 'available';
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
