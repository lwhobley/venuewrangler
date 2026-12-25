-- Forward review fixes:
-- 1. Restore idempotent complete/cancel retries in public.inventory_save_count.
-- 2. Prevent partial advisory lock leakage in app_hidden.promote_due_floor_holds.
-- 3. Reject NaN/Infinity numeric values in toast_time_entries money columns and reserve_ai_budget.
-- 4. Add index on public.checklist_completions(venue_id, business_date desc).

-- ---------------------------------------------------------------------------
-- 1. Idempotent complete/cancel retries in public.inventory_save_count
-- ---------------------------------------------------------------------------
create or replace function public.inventory_save_count(
  p_count uuid, p_values jsonb default '[]', p_complete boolean default false,
  p_cancel boolean default false
) returns void language plpgsql security definer set search_path = '' as $$
declare
  v_count public.inventory_counts;
  v_value jsonb;
  v_detail jsonb;
  v_line public.inventory_count_items;
begin
  select * into v_count from public.inventory_counts where id = p_count;
  perform app_hidden.inventory_assert_manager(v_count.venue_id);
  perform pg_advisory_xact_lock(hashtextextended(v_count.venue_id::text,0));
  select * into v_count from public.inventory_counts where id = p_count for update;
  -- Mirror inventory_save_count_impl's idempotent retry guards before refusing closed counts.
  if v_count.status = 'completed' and p_complete then
    return;
  end if;
  if v_count.status = 'cancelled' and p_cancel then
    return;
  end if;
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
      select * into v_line from public.inventory_count_items
        where id = (v_value ->> 'id')::uuid and count_id = v_count.id for update;
      if not found then
        raise exception 'Count row does not belong to this count' using errcode = '22023';
      end if;
      -- An old client can fill an untouched blank, never replace an existing entry.
      if v_value ->> 'edit_revision' is null then
        if v_line.edit_revision <> 0 or v_line.counted_quantity is not null then
          raise exception 'Update the app and reload the count before editing an existing entry'
            using errcode = '22023';
        end if;
      elsif (v_value ->> 'edit_revision')::integer <> v_line.edit_revision then
        raise exception 'Another manager changed this count entry' using errcode = 'PT409';
      end if;
      v_detail := nullif(v_value -> 'bottles', 'null'::jsonb);
      -- The snapshot stores the actual custom unit, e.g. mL. Never
      -- substitute bottle fractions for quantities measured in that unit.
      if v_detail is not null and coalesce(v_line.count_unit, '') !~*
         '^[[:space:]]*(each|ea|count|ct|units?|bottles?|btls?)[.]?[[:space:]]*$' then
        raise exception 'This count unit does not support bottle fractions' using errcode = '22023';
      end if;
      if v_detail is not null
         and app_hidden.inventory_bottle_detail_quantity(v_detail)
             is distinct from (v_value ->> 'quantity')::numeric then
        raise exception 'The bottles do not add up to the counted quantity'
          using errcode = '22023';
      end if;
      update public.inventory_count_items
      set bottle_detail = v_detail, edit_revision = edit_revision + 1
      where id = v_line.id;
    end loop;
  end if;

  perform public.inventory_save_count_impl(p_count,p_values,p_complete,p_cancel);
end;
$$;

-- ---------------------------------------------------------------------------
-- 2. Prevent partial advisory lock leakage in app_hidden.promote_due_floor_holds
-- ---------------------------------------------------------------------------
create or replace function app_hidden.promote_due_floor_holds(p_table_id uuid default null)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_hold record;
  v_ids uuid[];
  v_only uuid[];
  v_table uuid;
  v_lock_key integer;
  v_acquired integer[];
  v_locked boolean;
  v_rows integer;
  v_total integer := 0;
begin
  if p_table_id is not null then
    select app_hidden.floor_group_ids(t.venue_id, array[t.id]) into v_only
    from public.floor_tables t where t.id = p_table_id;
    if v_only is null then
      return 0;
    end if;
  end if;

  for v_hold in
    select distinct a.table_id, a.venue_id
    from public.floor_table_assignments a
    join public.floor_tables t on t.id = a.table_id
    where a.released_at is null and a.ends_at > now()
      and a.starts_at <= now() + interval '30 minutes'
      -- Only tables with something to change are locked.
      and (t.status = 'available' or exists (
        select 1 from public.floor_tables member
        where member.venue_id = t.venue_id and member.merge_group_id = t.merge_group_id
          and member.status = 'available'
      ))
      and (v_only is null or a.table_id = any (v_only))
    order by a.table_id
  loop
    v_ids := app_hidden.floor_group_ids(v_hold.venue_id, array[v_hold.table_id]);
    v_acquired := array[]::integer[];
    v_locked := true;

    -- Acquire in deterministic sorted order with session-level try locks so a partial failure
    -- can immediately release any subset we acquired without leaking locks across iterations.
    for v_table in
      select m.id from unnest(v_ids) as m(id) order by m.id
    loop
      v_lock_key := hashtext('floor-table:' || v_hold.venue_id::text || ':' || v_table::text);
      if pg_try_advisory_lock(v_lock_key) then
        v_acquired := array_append(v_acquired, v_lock_key);
      else
        v_locked := false;
        exit;
      end if;
    end loop;

    if not v_locked then
      foreach v_lock_key in array v_acquired loop
        perform pg_advisory_unlock(v_lock_key);
      end loop;
      continue;
    end if;

    begin
      -- A booking due on one member reserves the whole joined table.
      update public.floor_tables t
      set status = 'reserved', last_activity_at = now(), updated_at = now()
      where t.venue_id = v_hold.venue_id and t.id = any (v_ids) and t.status = 'available'
        and exists (
          select 1 from public.floor_table_assignments a
          where a.table_id = any (v_ids)
            and a.released_at is null and a.ends_at > now()
            and a.starts_at <= now() + interval '30 minutes'
            and (a.reservation_id is null or exists (
              select 1 from public.reservations r
              where r.id = a.reservation_id and r.venue_id = t.venue_id
                and r.status not in ('completed', 'cancelled', 'no_show')
            ))
        );
      get diagnostics v_rows = row_count;
      v_total := v_total + v_rows;
    exception when others then
      foreach v_lock_key in array v_acquired loop
        perform pg_advisory_unlock(v_lock_key);
      end loop;
      raise;
    end;

    foreach v_lock_key in array v_acquired loop
      perform pg_advisory_unlock(v_lock_key);
    end loop;
  end loop;
  return v_total;
end;
$$;

-- ---------------------------------------------------------------------------
-- 3. Reject NaN/Infinity in toast_time_entries money columns & reserve_ai_budget
-- ---------------------------------------------------------------------------
alter table public.toast_time_entries
  add constraint toast_time_entries_money_finite_check check (
    (hourly_wage is null or hourly_wage::text not in ('NaN', 'Infinity', '-Infinity'))
    and cash_sales::text not in ('NaN', 'Infinity', '-Infinity')
    and non_cash_sales::text not in ('NaN', 'Infinity', '-Infinity')
    and non_cash_tips::text not in ('NaN', 'Infinity', '-Infinity')
    and declared_cash_tips::text not in ('NaN', 'Infinity', '-Infinity')
    and cash_gratuity::text not in ('NaN', 'Infinity', '-Infinity')
    and non_cash_gratuity::text not in ('NaN', 'Infinity', '-Infinity')
    and tips_withheld::text not in ('NaN', 'Infinity', '-Infinity')
  );

create or replace function public.reserve_ai_budget(
  p_org_id uuid,
  p_user_id uuid,
  p_estimated_usd numeric,
  p_monthly_budget_usd numeric,
  p_rate_limit_max integer default 20,
  p_rate_limit_window_minutes integer default 10,
  p_ttl_seconds integer default 120,
  p_rate_class text default 'text'
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_reservation_id uuid;
  v_spend numeric;
  v_user_spend numeric;
  v_recent integer;
  v_monthly_budget numeric;
  v_monthly_user_budget numeric;
begin
  if p_org_id is null or p_user_id is null then
    raise exception 'organization and user are required' using errcode = '22023';
  end if;
  if p_estimated_usd is null
     or p_estimated_usd::text in ('NaN', 'Infinity', '-Infinity')
     or p_estimated_usd < 0 then
    raise exception 'invalid AI estimate' using errcode = '22023';
  end if;
  if p_rate_limit_max is null or p_rate_limit_max < 1
     or p_rate_limit_window_minutes is null or p_rate_limit_window_minutes < 1
     or p_ttl_seconds is null or p_ttl_seconds < 1
     or p_rate_class is null or p_rate_class not in ('text', 'photo') then
    raise exception 'invalid AI rate-limit parameters' using errcode = '22023';
  end if;

  -- Paywall (M6): billable AI spend requires entitlement when enforcement is on.
  if not public.org_is_entitled(p_org_id) then
    raise exception 'subscription_required' using errcode = 'P0001';
  end if;

  select s.ai_monthly_org_budget_usd, s.ai_monthly_user_budget_usd
    into v_monthly_budget, v_monthly_user_budget
  from app_hidden.platform_settings s;
  if v_monthly_budget is null or v_monthly_budget <= 0
     or v_monthly_user_budget is null or v_monthly_user_budget <= 0 then
    raise exception 'ai_budget_misconfigured' using errcode = 'P0001';
  end if;
  -- p_monthly_budget_usd is retained only for Edge signature compatibility (H9).

  perform pg_advisory_xact_lock(hashtext('ai_budget:' || p_org_id::text));

  select public.ai_org_spend_this_month(p_org_id) into v_spend;
  if coalesce(v_spend, 0) + p_estimated_usd > v_monthly_budget then
    raise exception 'monthly_budget_exceeded' using errcode = 'P0001';
  end if;

  -- Per-user monthly cap (AI-04): includes committed spend and live in-flight reservations
  -- under the same advisory lock so concurrent requests by one user cannot race past the cap.
  select public.ai_user_spend_this_month(p_org_id, p_user_id) into v_user_spend;
  if coalesce(v_user_spend, 0) + p_estimated_usd > v_monthly_user_budget then
    raise exception 'monthly_user_budget_exceeded' using errcode = 'P0001';
  end if;

  select (select count(*) from public.ai_budget_reservations r
          where r.user_id = p_user_id and r.rate_class = p_rate_class
            and r.created_at >= now() - make_interval(mins => p_rate_limit_window_minutes))
       + (select count(*) from public.ai_usage_events e
          where e.user_id = p_user_id and e.reservation_id is null
            and (e.task = 'bottle_photo') = (p_rate_class = 'photo')
            and e.created_at >= now() - make_interval(mins => p_rate_limit_window_minutes))
    into v_recent;

  if v_recent >= p_rate_limit_max then
    raise exception 'rate_limited' using errcode = 'P0001';
  end if;

  insert into public.ai_budget_reservations (organization_id, user_id, reserved_usd, status, expires_at, rate_class)
  values (
    p_org_id,
    p_user_id,
    p_estimated_usd,
    'pending',
    now() + make_interval(secs => p_ttl_seconds),
    p_rate_class
  )
  returning id into v_reservation_id;

  return v_reservation_id;
end;
$$;
revoke all on function public.reserve_ai_budget(uuid, uuid, numeric, numeric, integer, integer, integer, text)
  from public, anon, authenticated;
grant execute on function public.reserve_ai_budget(uuid, uuid, numeric, numeric, integer, integer, integer, text)
  to service_role;

-- ---------------------------------------------------------------------------
-- 4. Index for checklist completions by venue & business_date
-- ---------------------------------------------------------------------------
create index if not exists checklist_completions_venue_business_date_idx
  on public.checklist_completions (venue_id, business_date desc);
