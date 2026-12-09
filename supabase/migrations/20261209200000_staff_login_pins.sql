-- Auto-assigned 4-digit login PINs for non-owner staff (staff, supervisor, venue_manager).
--
-- Security model:
--   * Organization owners (including Liffort Hobley) are excluded by role: they remain
--     email + password + MFA only, and promoting someone to organization_owner removes
--     any existing login PIN.
--   * PINs are stored only as bcrypt hashes (extensions.crypt + gen_salt('bf', 8)) inside
--     public.staff_login_pins. Direct client access is revoked; all reads/writes go through
--     SECURITY DEFINER RPCs or service_role.
--   * Sign-in requires Email + 4-digit PIN via the pin-sign-in Edge Function with per-account
--     lockout (5 failed attempts -> 15-minute lock) plus Edge rate limiting.

create table public.staff_login_pins (
  user_id uuid primary key references auth.users (id) on delete cascade,
  organization_id uuid not null references public.organizations (id) on delete cascade,
  venue_id uuid references public.venues (id) on delete set null,
  pin_hash text not null,
  failed_attempts integer not null default 0 check (failed_attempts >= 0),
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

-- A user is eligible for 4-digit PIN login iff they hold at least one staff/supervisor/
-- venue_manager membership and NEVER hold organization_owner.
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
        and m.role = 'organization_owner'
    );
$$;

revoke all on function app_hidden.user_is_pin_eligible(uuid)
  from public, anon, authenticated;

-- Auto-assign a hashed 4-digit PIN when an eligible staff membership is added/updated,
-- and remove any PIN if the user becomes an organization_owner.
create or replace function app_hidden.sync_staff_login_pin_on_membership()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_pin text;
begin
  if new.role = 'organization_owner' then
    delete from public.staff_login_pins where user_id = new.user_id;
    return new;
  end if;

  if new.role in ('staff', 'supervisor', 'venue_manager')
     and app_hidden.user_is_pin_eligible(new.user_id)
     and not exists (select 1 from public.staff_login_pins p where p.user_id = new.user_id)
  then
    v_pin := app_hidden.generate_strong_4digit_pin();
    insert into public.staff_login_pins (
      user_id, organization_id, venue_id, pin_hash, assigned_by
    )
    values (
      new.user_id,
      new.organization_id,
      new.venue_id,
      extensions.crypt(v_pin, extensions.gen_salt('bf', 8)),
      auth.uid()
    )
    on conflict (user_id) do nothing;
  end if;

  return new;
end;
$$;

revoke all on function app_hidden.sync_staff_login_pin_on_membership()
  from public, anon, authenticated;

create trigger sync_staff_login_pin_on_membership
  after insert or update of role on public.memberships
  for each row execute function app_hidden.sync_staff_login_pin_on_membership();

-- Backfill: auto-assign a 4-digit PIN to every existing non-owner staff member.
do $$
declare
  v_row record;
  v_pin text;
begin
  for v_row in
    select distinct on (m.user_id)
      m.user_id,
      m.organization_id,
      m.venue_id
    from public.memberships m
    where m.role in ('staff', 'supervisor', 'venue_manager')
      and not exists (
        select 1 from public.memberships o
        where o.user_id = m.user_id and o.role = 'organization_owner'
      )
      and not exists (
        select 1 from public.staff_login_pins p
        where p.user_id = m.user_id
      )
    order by m.user_id, m.created_at asc
  loop
    v_pin := app_hidden.generate_strong_4digit_pin();
    insert into public.staff_login_pins (user_id, organization_id, venue_id, pin_hash)
    values (
      v_row.user_id,
      v_row.organization_id,
      v_row.venue_id,
      extensions.crypt(v_pin, extensions.gen_salt('bf', 8))
    )
    on conflict (user_id) do nothing;
  end loop;
end;
$$;

-- Manager/admin/owner RPC: issue or reset a staff member's 4-digit PIN and return the
-- plaintext PIN once so the manager can share it with the employee.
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
begin
  if auth.uid() is null then
    raise exception 'Must be signed in' using errcode = '42501';
  end if;

  if not app_hidden.has_venue_role(
    p_venue_id,
    array['venue_manager', 'organization_admin', 'organization_owner']::public.app_role[]
  ) then
    raise exception 'forbidden' using errcode = '42501';
  end if;

  select v.organization_id into v_org_id
  from public.venues v
  where v.id = p_venue_id;
  if v_org_id is null then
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

  v_pin := app_hidden.generate_strong_4digit_pin();
  insert into public.staff_login_pins (
    user_id, organization_id, venue_id, pin_hash, failed_attempts, locked_until, assigned_by, updated_at
  )
  values (
    p_user_id,
    v_org_id,
    p_venue_id,
    extensions.crypt(v_pin, extensions.gen_salt('bf', 8)),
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

-- Manager/admin/owner RPC: view which venue staff have an active/locked PIN (never hashes).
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

-- Service-role verification RPC called by the pin-sign-in Edge Function.
-- Enforces 5-attempt lockout (15 min), rejects organization_owner and deleting accounts,
-- and returns uniform invalid_credentials when email is unknown or ineligible.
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
  v_email text := lower(trim(coalesce(p_email, '')));
  v_user_id uuid;
  v_pin_row public.staff_login_pins;
  v_next_failures integer;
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

  if v_user_id is null or not app_hidden.user_is_pin_eligible(v_user_id) then
    return query select 'invalid_credentials'::text, null::uuid, null::text, null::integer;
    return;
  end if;

  if exists (
    select 1 from public.account_deletion_jobs j
    where j.user_id = v_user_id and j.status in ('pending', 'processing')
  ) then
    return query select 'invalid_credentials'::text, null::uuid, null::text, null::integer;
    return;
  end if;

  select * into v_pin_row
  from public.staff_login_pins p
  where p.user_id = v_user_id
  for update;

  if not found then
    return query select 'invalid_credentials'::text, null::uuid, null::text, null::integer;
    return;
  end if;

  if v_pin_row.locked_until is not null and v_pin_row.locked_until > now() then
    return query select
      'locked'::text,
      null::uuid,
      null::text,
      greatest(1, ceil(extract(epoch from (v_pin_row.locked_until - now())))::integer);
    return;
  end if;

  if v_pin_row.pin_hash = extensions.crypt(p_pin, v_pin_row.pin_hash) then
    update public.staff_login_pins
       set failed_attempts = 0,
           locked_until = null,
           updated_at = now()
     where public.staff_login_pins.user_id = v_user_id;

    return query select 'ok'::text, v_user_id, v_email, null::integer;
    return;
  end if;

  v_next_failures := v_pin_row.failed_attempts + 1;
  if v_next_failures >= 5 then
    update public.staff_login_pins
       set failed_attempts = 0,
           locked_until = now() + interval '15 minutes',
           updated_at = now()
     where public.staff_login_pins.user_id = v_user_id;

    return query select 'locked'::text, null::uuid, null::text, 900;
    return;
  end if;

  update public.staff_login_pins
     set failed_attempts = v_next_failures,
         updated_at = now()
   where public.staff_login_pins.user_id = v_user_id;

  return query select 'invalid_credentials'::text, null::uuid, null::text, null::integer;
end;
$$;

revoke all on function public.verify_staff_login_pin(text, text)
  from public, anon, authenticated;
grant execute on function public.verify_staff_login_pin(text, text)
  to service_role;
