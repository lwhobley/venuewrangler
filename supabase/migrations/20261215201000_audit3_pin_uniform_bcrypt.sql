-- Audit 3 PIN hardening (M7, L5).
--
-- M7: reset_staff_login_pin uses a uniform `forbidden` denial so managers cannot probe
--     multi-org / owner / peer-manager status from distinct 42501 messages.
-- L5: raise bcrypt cost for newly issued PINs to 10. verify_staff_login_pin compares with
--     extensions.crypt(p_pin, stored_hash), which reads the cost from the hash — existing
--     cost-8 hashes keep working. Dummy hash updated to cost 10 for timing parity.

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

  v_caller_is_admin := app_hidden.has_venue_role(
    p_venue_id,
    array['organization_admin', 'organization_owner']::public.app_role[]
  );
  if not v_caller_is_admin and exists (
    select 1 from public.memberships m
    where m.user_id = p_user_id
      and m.organization_id = v_org_id
      and m.role = 'venue_manager'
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

revoke all on function public.reset_staff_login_pin(uuid, uuid) from public, anon;
grant execute on function public.reset_staff_login_pin(uuid, uuid) to authenticated;

-- Same body as 20261215110000 with cost-10 dummy hash for timing parity on miss paths.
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
  -- Fixed bcrypt hash at cost 10 (matches new PIN hashes) used to spend the same work when
  -- there is no real PIN to check. Old cost-8 stored hashes still verify via crypt(pin, hash).
  c_dummy_hash constant text := '$2a$10$5eOLDvB.sXCchDXy44n0R.W/qWB5FVxoe9y165UISTdvNeUAnJPpq';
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
