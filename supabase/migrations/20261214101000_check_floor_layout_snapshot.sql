create or replace function public.save_floor_layout_checked(
  p_venue_id uuid,
  p_floor_plan_id uuid,
  p_created jsonb,
  p_updated jsonb,
  p_removed uuid[],
  p_expected jsonb
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_table_id uuid;
  v_expected jsonb;
  v_current jsonb;
begin
  if not app_hidden.has_venue_role(
    p_venue_id,
    array['venue_manager', 'organization_owner', 'organization_admin']::public.app_role[]
  ) or not exists (
    select 1 from public.floor_plans
    where id = p_floor_plan_id and venue_id = p_venue_id
  ) then
    raise exception 'forbidden: only managers can edit this floor layout' using errcode = '42501';
  end if;

  perform pg_advisory_xact_lock(hashtext('floor-layout:' || p_floor_plan_id::text));
  for v_table_id in
    select id from (
      select unnest(p_removed) as id
      union
      select (entry ->> 'id')::uuid from jsonb_array_elements(p_updated) entry
    ) ids
    order by id
  loop
    perform pg_advisory_xact_lock(hashtext('floor-table:' || p_venue_id::text || ':' || v_table_id::text));
    select entry into v_expected
      from jsonb_array_elements(p_expected) entry
      where (entry ->> 'id')::uuid = v_table_id;
    select jsonb_build_object(
      'id', id, 'label', label, 'shape', shape, 'capacity', capacity,
      'x', x, 'y', y, 'width', width, 'height', height,
      'rotation', rotation, 'section', section
    ) into v_current
    from public.floor_tables
    where id = v_table_id and venue_id = p_venue_id and floor_plan_id = p_floor_plan_id
    for update;
    if v_expected is null or v_current is distinct from v_expected then
      raise exception 'stale_layout: a table changed; reload the floor plan and try again'
        using errcode = '40001';
    end if;
  end loop;

  perform public.save_floor_layout(p_venue_id, p_floor_plan_id, p_created, p_updated, p_removed);
end;
$$;

revoke all on function public.save_floor_layout_checked(uuid, uuid, jsonb, jsonb, uuid[], jsonb)
  from public, anon;
grant execute on function public.save_floor_layout_checked(uuid, uuid, jsonb, jsonb, uuid[], jsonb)
  to authenticated;
