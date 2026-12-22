-- Photo and by-hand bottle counts.
--
-- A bottle count is still one number on the existing count row (sealed bottles plus the
-- fraction left in each open one). bottle_detail keeps how that number was reached, including
-- what the photo reading suggested before a person confirmed it, so readings can be checked
-- later. Photos themselves are never stored.
--
--   {"sealed": 4, "open": [{"percent": 60, "source": "photo", "suggested": 55}]}
--
-- inventory_save_count_impl is unchanged, so clients that do not send "bottles" behave exactly
-- as before.

alter table public.inventory_count_items
  add column bottle_detail jsonb check (bottle_detail is null or jsonb_typeof(bottle_detail) = 'object');

comment on column public.inventory_count_items.bottle_detail is
  'Optional breakdown of counted_quantity: sealed bottles and the percent left in each open one.';

-- Validates a breakdown and returns the bottle count it adds up to.
create function app_hidden.inventory_bottle_detail_quantity(p_detail jsonb)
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
    v_suggested := coalesce(v_open -> 'suggested', 'null'::jsonb);
    if v_suggested <> 'null'::jsonb then
      if jsonb_typeof(v_suggested) <> 'number' then
        raise exception 'Invalid bottle breakdown' using errcode = '22023';
      end if;
      if (v_suggested #>> '{}')::numeric not between 0 and 100 then
        raise exception 'Invalid bottle breakdown' using errcode = '22023';
      end if;
    end if;
    v_total := v_total + v_percent / 100;
  end loop;
  return v_total;
end;
$$;
revoke all on function app_hidden.inventory_bottle_detail_quantity(jsonb)
  from public, anon, authenticated;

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
  if not p_cancel and jsonb_typeof(p_values) = 'array' then
    for v_value in select value from jsonb_array_elements(p_values) loop
      v_detail := nullif(v_value -> 'bottles', 'null'::jsonb);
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
