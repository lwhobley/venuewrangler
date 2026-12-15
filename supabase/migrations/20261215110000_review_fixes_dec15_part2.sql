-- Dec 15 deep review part-2 database hardening:
--   1. Purge any pre-existing ineligible rows from public.staff_login_pins (e.g. multi-org users).
--   2. Exclude banned or soft-deleted auth.users in public.verify_staff_login_pin.
--   3. Allow org-level members in app_hidden.guard_shift_swap_recipient and short-circuit on
--      unchanged offered_to/venue_id during UPDATE.
--   4. Reject closed reservations in public.assign_tables_to_reservation and avoid overwriting
--      live 'seated' floor_tables.status with 'reserved' for future holds.
--   5. Validate venues.timezone against pg_timezone_names in app_hidden.checklist_business_date.
--   6. Coalesce NULL p_days to 5 in public.crm_stale_leads.
--   7. Index hygiene: drop redundant subscriptions_stripe_customer_id_idx and add FK indexes.

-- 1. Purge stale ineligible PIN rows left over before multi-org eligibility tightening.
delete from public.staff_login_pins p
where not app_hidden.user_is_pin_eligible(p.user_id);

-- 2. Exclude banned or soft-deleted auth.users in verify_staff_login_pin.
create or replace function public.verify_staff_login_pin(
  p_email text,
  p_pin text
)
returns table (
  outcome text,
  user_id uuid,
  email text,
  retry_after_seconds integer
)
language plpgsql
security definer
set search_path = ''
as $$
declare
  c_dummy_hash constant text := '$2a$08$3PqCLNd20ZTuvb2/W.tFpOkPWO/ud35qgSq2twTCvz3.U1p5qtJk6';
  v_email text := lower(trim(coalesce(p_email, '')));
  v_user_id uuid;
  v_pin_row public.staff_login_pins;
  v_guard public.staff_login_pin_guard;
  v_next_failures integer;
  v_next_rounds integer;
begin
  if v_email = '' or p_pin is null or p_pin !~ '^[0-9]{4}$' then
    return query select 'invalid_credentials'::text, null::uuid, null::text, null::integer;
    return;
  end if;

  select u.id into v_user_id
  from auth.users u
  where lower(u.email) = v_email
    and u.email_confirmed_at is not null
    and u.deleted_at is null
    and (u.banned_until is null or u.banned_until <= now())
  limit 1;

  if v_user_id is not null and app_hidden.user_is_pin_eligible(v_user_id) and not exists (
    select 1 from public.account_deletion_jobs j
    where j.user_id = v_user_id and j.status in ('pending', 'processing')
  ) then
    select * into v_pin_row
    from public.staff_login_pins p
    where p.user_id = v_user_id
    for update;
  end if;

  if v_pin_row.user_id is null then
    perform extensions.crypt(p_pin, c_dummy_hash);
    return query select 'invalid_credentials'::text, null::uuid, null::text, null::integer;
    return;
  end if;

  insert into public.staff_login_pin_guard (organization_id)
  values (v_pin_row.organization_id)
  on conflict (organization_id) do nothing;
  select * into v_guard
  from public.staff_login_pin_guard g
  where g.organization_id = v_pin_row.organization_id
  for update;
  if v_guard.window_started_at < now() - interval '24 hours' then
    update public.staff_login_pin_guard
       set window_started_at = now(), failures = 0
     where organization_id = v_pin_row.organization_id
    returning * into v_guard;
  end if;

  if v_guard.failures >= 100
     or (v_pin_row.locked_until is not null and v_pin_row.locked_until > now()) then
    perform extensions.crypt(p_pin, c_dummy_hash);
    return query select 'invalid_credentials'::text, null::uuid, null::text, null::integer;
    return;
  end if;

  if v_pin_row.pin_hash = extensions.crypt(p_pin, v_pin_row.pin_hash) then
    update public.staff_login_pins
       set failed_attempts = 0,
           lock_rounds = 0,
           locked_until = null,
           updated_at = now()
     where public.staff_login_pins.user_id = v_user_id;

    return query select 'ok'::text, v_user_id, v_email, null::integer;
    return;
  end if;

  update public.staff_login_pin_guard
     set failures = failures + 1
   where organization_id = v_pin_row.organization_id;

  v_next_failures := v_pin_row.failed_attempts + 1;
  if v_next_failures >= 5 then
    v_next_rounds := v_pin_row.lock_rounds + 1;
    update public.staff_login_pins
       set failed_attempts = 0,
           lock_rounds = v_next_rounds,
           locked_until = case when v_next_rounds >= 3 then 'infinity'::timestamptz
                               else now() + interval '15 minutes' end,
           updated_at = now()
     where public.staff_login_pins.user_id = v_user_id;
  else
    update public.staff_login_pins
       set failed_attempts = v_next_failures,
           updated_at = now()
     where public.staff_login_pins.user_id = v_user_id;
  end if;

  return query select 'invalid_credentials'::text, null::uuid, null::text, null::integer;
end;
$$;

revoke all on function public.verify_staff_login_pin(text, text)
  from public, anon, authenticated;
grant execute on function public.verify_staff_login_pin(text, text)
  to service_role;

-- 3. Allow org-level members in guard_shift_swap_recipient and short-circuit unchanged updates.
create or replace function app_hidden.guard_shift_swap_recipient()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if tg_op = 'UPDATE'
     and new.offered_to is not distinct from old.offered_to
     and new.venue_id is not distinct from old.venue_id then
    return new;
  end if;

  if new.offered_to is not null and not exists (
    select 1 from public.memberships m
    where m.user_id = new.offered_to
      and m.organization_id = new.organization_id
      and (m.venue_id = new.venue_id or m.venue_id is null)
  ) then
    raise exception 'shift swap recipient must belong to the venue' using errcode = '23514';
  end if;
  return new;
end;
$$;

revoke all on function app_hidden.guard_shift_swap_recipient() from public, anon, authenticated;

-- 4. Reject closed reservations and preserve live 'seated' status on future holds.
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

-- 5. Validate venues.timezone against pg_timezone_names in app_hidden.checklist_business_date.
create or replace function app_hidden.checklist_business_date(p_venue_id uuid)
returns date
language sql
stable
security definer
set search_path = ''
as $$
  select (
    (now() at time zone coalesce(
      (select tz.name from pg_catalog.pg_timezone_names tz
       where tz.name = nullif(btrim(v.timezone), '') limit 1),
      'UTC'
    )) - interval '5 hours'
  )::date
  from public.venues v
  where v.id = p_venue_id;
$$;

revoke all on function app_hidden.checklist_business_date(uuid) from public, anon, authenticated;

-- 6. Coalesce NULL p_days to 5 in crm_stale_leads.
create or replace function public.crm_stale_leads(p_venue_id uuid, p_days integer default 5)
returns table(
  id uuid,
  full_name text,
  status text,
  last_activity_at timestamptz,
  days_since_activity integer
)
language sql
stable
security definer
set search_path = ''
as $$
  select
    l.id,
    l.full_name,
    l.status,
    l.last_activity_at,
    floor(extract(epoch from (now() - coalesce(l.last_activity_at, l.created_at))) / 86400)::integer as days_since_activity
  from public.crm_leads l
  where l.venue_id = p_venue_id
    and l.deleted_at is null
    and l.status in ('new', 'contacted', 'qualified', 'proposal_sent', 'negotiating')
    and coalesce(l.last_activity_at, l.created_at)
        < now() - make_interval(days => greatest(1, least(60, coalesce(p_days, 5))))
    and app_hidden.has_venue_role(
      p_venue_id,
      array['venue_manager', 'organization_owner', 'organization_admin']::public.app_role[]
    )
  order by coalesce(l.last_activity_at, l.created_at) asc
  limit 50;
$$;

-- 7. Index hygiene: drop redundant index and add FK indexes.
drop index if exists public.subscriptions_stripe_customer_id_idx;
create index if not exists staff_availability_user_id_idx
  on public.staff_availability (user_id);
create index if not exists staff_login_pins_assigned_by_idx
  on public.staff_login_pins (assigned_by)
  where assigned_by is not null;
