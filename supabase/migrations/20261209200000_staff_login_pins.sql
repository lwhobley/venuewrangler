-- 4-digit login PINs for staff, supervisors and venue managers.
--
-- Security model:
--   * Organization owners AND organization admins never use a PIN: they sign in with email +
--     password (+ MFA). Gaining either role removes any existing PIN.
--   * PINs exist only once a manager issues one with reset_staff_login_pin, which returns the
--     plaintext exactly once so it can be handed to the employee. Nothing is generated
--     silently (no backfill, no auto-assignment), so no account carries a credential that
--     nobody knows.
--   * Who may issue/reset: organization owners and admins for anyone eligible; venue managers
--     only for staff and supervisors at their venue (never for another manager, so a manager
--     cannot take over a peer's or an admin's account).
--   * PINs are stored only as bcrypt hashes (pgcrypto, in the `extensions` schema as on
--     Supabase). Direct client access is revoked; reads/writes go through SECURITY DEFINER
--     functions or service_role.
--   * Guessing: 5 wrong PINs lock the account for 15 minutes; the third lock in a row locks it
--     until a manager resets the PIN. An organization-wide budget pauses PIN sign-in for that
--     organization after 100 failed PINs in 24 hours (email + password keeps working). With at
--     most 15 guesses per account, a 4-digit PIN gives an attacker a ~0.15% chance per account.
--   * Every failure, including locked and unknown accounts, returns the same
--     invalid_credentials outcome and does the same bcrypt work, so responses do not reveal
--     which emails belong to staff.

create table public.staff_login_pins (
  user_id uuid primary key references auth.users (id) on delete cascade,
  organization_id uuid not null references public.organizations (id) on delete cascade,
  venue_id uuid references public.venues (id) on delete set null,
  pin_hash text not null,
  failed_attempts integer not null default 0 check (failed_attempts >= 0),
  lock_rounds integer not null default 0 check (lock_rounds >= 0),
  locked_until timestamptz,
  assigned_by uuid references auth.users (id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index staff_login_pins_org_idx on public.staff_login_pins (organization_id);
create index staff_login_pins_venue_idx on public.staff_login_pins (venue_id);

alter table public.staff_login_pins enable row level security;
alter table public.staff_login_pins force row level security;

-- Never expose PIN hashes to authenticated or anon clients directly.
revoke all on table public.staff_login_pins from public, anon, authenticated;

-- Organization-wide failed-PIN budget (rolling 24-hour window).
create table public.staff_login_pin_guard (
  organization_id uuid primary key references public.organizations (id) on delete cascade,
  window_started_at timestamptz not null default now(),
  failures integer not null default 0 check (failures >= 0)
);

alter table public.staff_login_pin_guard enable row level security;
alter table public.staff_login_pin_guard force row level security;
revoke all on table public.staff_login_pin_guard from public, anon, authenticated;

-- Generates a cryptographically random 4-digit PIN, rejecting trivial patterns.
create or replace function app_hidden.generate_strong_4digit_pin()
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_bytes bytea;
  v_num integer;
  v_pin text;
  v_weak constant text[] := array[
    '0000', '1111', '2222', '3333', '4444', '5555', '6666', '7777', '8888', '9999',
    '0123', '1234', '2345', '3456', '4567', '5678', '6789',
    '9876', '8765', '7654', '6543', '5432', '4321', '3210',
    '1212', '2580'
  ];
begin
  loop
    v_bytes := extensions.gen_random_bytes(4);
    v_num := (
      (get_byte(v_bytes, 0)::bigint << 24)
      + (get_byte(v_bytes, 1)::bigint << 16)
      + (get_byte(v_bytes, 2)::bigint << 8)
      + get_byte(v_bytes, 3)::bigint
    ) % 10000;
    v_pin := lpad(v_num::text, 4, '0');
    exit when not (v_pin = any (v_weak));
  end loop;
  return v_pin;
end;
$$;

revoke all on function app_hidden.generate_strong_4digit_pin()
  from public, anon, authenticated;

-- Eligible for PIN sign-in iff the user holds a staff/supervisor/venue_manager membership and
-- never holds organization_owner or organization_admin anywhere.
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
    );
$$;

revoke all on function app_hidden.user_is_pin_eligible(uuid)
  from public, anon, authenticated;

-- Removes a PIN as soon as its holder stops being eligible (promoted to owner/admin, or no
-- longer a staff member). Never creates one.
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
  end if;
  return null;
end;
$$;

revoke all on function app_hidden.revoke_ineligible_staff_login_pin()
  from public, anon, authenticated;

create trigger revoke_ineligible_staff_login_pin
  after insert or delete or update of role on public.memberships
  for each row execute function app_hidden.revoke_ineligible_staff_login_pin();

-- Issue or reset a PIN and return the plaintext once so it can be handed to the employee.
-- Owners/admins may do this for anyone eligible at the venue; venue managers only for staff and
-- supervisors (never another manager).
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

  if not app_hidden.user_is_pin_eligible(p_user_id) then
    raise exception 'owner_pin_forbidden' using errcode = '42501';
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
    raise exception 'manager_pin_forbidden' using errcode = '42501';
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
    extensions.crypt(v_pin, extensions.gen_salt('bf', 8)),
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

-- Manager/admin/owner view of which venue staff have an active/locked PIN (never hashes).
create or replace function public.venue_staff_pin_status(p_venue_id uuid)
returns table (
  user_id uuid,
  has_pin boolean,
  is_locked boolean,
  is_eligible boolean,
  updated_at timestamptz
)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if auth.uid() is null or not app_hidden.has_venue_role(
    p_venue_id,
    array['venue_manager', 'organization_admin', 'organization_owner']::public.app_role[]
  ) then
    raise exception 'forbidden' using errcode = '42501';
  end if;

  return query
  select
    m.user_id,
    (p.user_id is not null) as has_pin,
    (p.locked_until is not null and p.locked_until > now()) as is_locked,
    app_hidden.user_is_pin_eligible(m.user_id) as is_eligible,
    p.updated_at
  from public.memberships m
  left join public.staff_login_pins p on p.user_id = m.user_id
  where m.venue_id = p_venue_id;
end;
$$;

revoke all on function public.venue_staff_pin_status(uuid) from public, anon;
grant execute on function public.venue_staff_pin_status(uuid) to authenticated;

-- Service-role verification called by the pin-sign-in Edge Function. Returns 'ok' with the
-- user, or 'invalid_credentials' for every failure (unknown, ineligible, deleting, locked,
-- paused, or wrong PIN) so the caller cannot tell which emails belong to staff.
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
  -- A fixed bcrypt hash used to spend the same work on paths with no real PIN to check.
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

  -- Organization-wide budget: paused while over 100 failures in the current 24-hour window.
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
           -- Third lock in a row: locked until a manager resets the PIN.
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
