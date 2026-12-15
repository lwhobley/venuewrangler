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
    )
    and (
      select count(distinct m.organization_id)
      from public.memberships m
      where m.user_id = p_user_id
    ) = 1;
$$;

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

  -- This PIN authenticates the entire identity, across all of its organizations.
  if exists (
    select 1 from public.memberships m
    where m.user_id = p_user_id
      and m.organization_id is distinct from v_org_id
  ) then
    raise exception 'cross_organization_pin_reset_forbidden' using errcode = '42501';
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
