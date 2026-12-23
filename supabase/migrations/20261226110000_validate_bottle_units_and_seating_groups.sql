-- A merge or split can finish while seating waits for the table locks.
-- Retry with a fresh group rather than seating only part of a joined table.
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

-- Use the same single-container units as the mobile bottle picker. Older
-- clients could submit fractions for measured units such as mL and kg.
create or replace function public.inventory_save_count(
  p_count uuid, p_values jsonb default '[]', p_complete boolean default false,
  p_cancel boolean default false
) returns void language plpgsql security definer set search_path = '' as $$
declare
  v_count public.inventory_counts;
  v_value jsonb;
  v_detail jsonb;
begin
  select * into v_count from public.inventory_counts where id = p_count;
  perform app_hidden.inventory_assert_manager(v_count.venue_id);
  perform pg_advisory_xact_lock(hashtextextended(v_count.venue_id::text,0));
  select * into v_count from public.inventory_counts where id = p_count for update;
  if v_count.status in ('completed', 'cancelled') then
    raise exception 'This count is already closed; refresh before saving'
      using errcode = '22023';
  end if;

  -- Every submitted row replaces its breakdown, so a number typed over a bottle count (or sent
  -- by an app version that predates breakdowns) never keeps a breakdown it no longer matches.
  -- Row ownership and the quantity itself are validated by the implementation below; anything
  -- it refuses rolls this back too.
  if p_cancel is not true and jsonb_typeof(p_values) = 'array' then
    for v_value in select value from jsonb_array_elements(p_values) loop
      v_detail := nullif(v_value -> 'bottles', 'null'::jsonb);
      -- The snapshot stores the actual custom unit, e.g. mL. Never
      -- substitute bottle fractions for quantities measured in that unit.
      if v_detail is not null and exists (
        select 1 from public.inventory_count_items ci
        where ci.id = (v_value ->> 'id')::uuid and ci.count_id = v_count.id
          and coalesce(ci.count_unit, '') !~* '^[[:space:]]*(each|ea|count|ct|units?|bottles?|btls?)[.]?[[:space:]]*$'
      ) then
        raise exception 'This count unit does not support bottle fractions' using errcode = '22023';
      end if;
      if v_detail is not null
         and app_hidden.inventory_bottle_detail_quantity(v_detail)
             is distinct from (v_value ->> 'quantity')::numeric then
        raise exception 'The bottles do not add up to the counted quantity'
          using errcode = '22023';
      end if;
      update public.inventory_count_items
      set bottle_detail = v_detail
      where id = (v_value ->> 'id')::uuid and count_id = v_count.id
        and bottle_detail is distinct from v_detail;
    end loop;
  end if;

  perform public.inventory_save_count_impl(p_count,p_values,p_complete,p_cancel);
end;
$$;
