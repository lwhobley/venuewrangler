CREATE OR REPLACE FUNCTION public.merge_floor_tables(p_venue_id uuid, p_table_ids uuid[], p_party_size integer DEFAULT NULL::integer)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_merge_group_id uuid;
  v_table_id uuid;
  v_table_count int;
begin
  -- Role authorization check
  if not app_hidden.has_venue_role(
    p_venue_id,
    array['supervisor', 'venue_manager', 'organization_owner', 'organization_admin']::public.app_role[]
  ) then
    raise exception 'forbidden: insufficient venue permissions' using errcode = '42501';
  end if;
  if array_length(p_table_ids, 1) is null or array_length(p_table_ids, 1) < 2 then
    raise exception 'invalid_tables: select at least two tables to merge' using errcode = '22023';
  end if;
  -- Acquire advisory transaction locks on all tables sorted by UUID to prevent deadlocks
  for v_table_id in
    select unnest(p_table_ids) order by 1
  loop
    perform pg_advisory_xact_lock(hashtext('floor-table:' || p_venue_id::text || ':' || v_table_id::text));
  end loop;
  -- Verify all tables belong to this venue
  select count(*) into v_table_count
  from public.floor_tables
  where venue_id = p_venue_id and id = any(p_table_ids);
  if v_table_count <> array_length(p_table_ids, 1) then
    raise exception 'invalid_table_selection: one or more tables do not belong to this venue' using errcode = '42501';
  end if;
  if exists (
    select 1 from public.floor_tables
    where venue_id = p_venue_id and id = any(p_table_ids) and merge_group_id is not null
  ) or (
    select count(distinct floor_plan_id) from public.floor_tables
    where venue_id = p_venue_id and id = any(p_table_ids)
  ) <> 1 then
    raise exception 'merge requires unmerged tables from a single floor plan' using errcode = '22023';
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
$function$;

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
  v_new_status text;
  v_party_size integer;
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

  select r.party_size into v_party_size
  from public.reservations r
  where r.id = p_reservation_id and r.venue_id = p_venue_id;
  if v_party_size is null then
    raise exception 'reservation does not belong to this venue' using errcode = '23503';
  end if;

  for v_table_id in select unnest(p_table_ids) order by 1 loop
    perform pg_advisory_xact_lock(hashtext('floor-table:' || p_venue_id::text || ':' || v_table_id::text));
  end loop;

  select count(*)::integer, coalesce(sum(t.capacity), 0)::integer
    into v_table_count, v_total_capacity
  from public.floor_tables t
  where t.venue_id = p_venue_id and t.id = any(p_table_ids)
    and (t.is_reservable or p_hold_type = 'seated')
    and t.status not in ('out_of_service', 'dirty');
  if v_table_count <> cardinality(p_table_ids) then
    raise exception 'one or more selected tables are unavailable at this venue'
      using errcode = '22023';
  end if;
  if v_total_capacity < v_party_size then
    raise exception 'selected table capacity is below the reservation party size'
      using errcode = '23514';
  end if;

  v_new_status := case when p_hold_type = 'seated' then 'seated' else 'reserved' end;
  for v_table_id in select unnest(p_table_ids) loop
    insert into public.floor_table_assignments (
      table_id, reservation_id, hold_type, starts_at, ends_at
    ) values (
      v_table_id, p_reservation_id, p_hold_type, p_starts_at, p_ends_at
    );
  end loop;

  update public.floor_tables
  set status = v_new_status,
      seated_at = case when p_hold_type = 'seated' then p_starts_at else seated_at end,
      last_activity_at = now(),
      updated_at = now()
  where venue_id = p_venue_id and id = any(p_table_ids);
end;
$$;
