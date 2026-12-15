-- Follow-ups from the Dec 15 review.
--
-- 1. Last-owner race: change_member_role and remove_member lock only the target membership
--    row, so two owners demoting or removing each other at the same moment could both pass the
--    last_owner check and leave the organization with no owner. Both now take a per-organization
--    advisory lock before that check. Bodies are otherwise unchanged from their current
--    definitions (20261209180000 and 20261125120000).
-- 2. reset_staff_login_pin: the cross-organization check now runs before the eligibility check,
--    so a multi-organization target gets cross_organization_pin_reset_forbidden instead of the
--    misleading owner_pin_forbidden. Otherwise unchanged from 20261214100000.
-- 3. Chat attachments: the policies from 20261214103000 now also require the path's
--    organization segment to be the venue's organization (as the incident and checklist
--    evidence buckets already do), and refuse "." or ".." as a file name.

create or replace function public.change_member_role(
  p_membership_id uuid,
  p_new_role public.app_role
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_m public.memberships;
  v_org_level boolean;
begin
  if auth.uid() is null then
    raise exception 'Must be signed in' using errcode = '42501';
  end if;

  select * into v_m from public.memberships where id = p_membership_id for update;
  if not found then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  -- Serialize owner changes per organization: two concurrent demotions/removals of the last
  -- two owners must not both pass the last_owner check below.
  perform pg_advisory_xact_lock(hashtextextended('org-owners:' || v_m.organization_id::text, 0));

  -- Authorize before inspecting scope or no-op role equality so unauthorized
  -- callers cannot probe foreign membership UUIDs or roles.
  if v_m.user_id <> auth.uid()
     and not app_hidden.can_manage_member_role(v_m.organization_id, v_m.venue_id, v_m.role) then
    raise exception 'forbidden' using errcode = '42501';
  end if;

  v_org_level := v_m.venue_id is null;
  if v_org_level and p_new_role not in ('organization_owner', 'organization_admin') then
    raise exception 'role_not_allowed' using errcode = 'P0001';
  end if;
  if not v_org_level and p_new_role not in ('venue_manager', 'supervisor', 'staff') then
    raise exception 'role_not_allowed' using errcode = 'P0001';
  end if;

  if v_m.user_id <> auth.uid()
     and not app_hidden.can_manage_member_role(v_m.organization_id, v_m.venue_id, p_new_role) then
    raise exception 'forbidden' using errcode = '42501';
  end if;

  if p_new_role = v_m.role then
    return;
  end if;

  if v_m.user_id = auth.uid() then
    -- The only self-service change: an owner stepping down to admin while another owner remains.
    if not (v_m.role = 'organization_owner' and p_new_role = 'organization_admin') then
      raise exception 'cannot_modify_self' using errcode = 'P0001';
    end if;
  end if;

  if (v_m.role in ('organization_owner', 'organization_admin', 'venue_manager')
      or p_new_role in ('organization_owner', 'organization_admin', 'venue_manager'))
     and not app_hidden.mfa_satisfied() then
    raise exception 'mfa_required' using errcode = '42501';
  end if;

  if v_m.role = 'organization_owner' and p_new_role <> 'organization_owner' and not exists (
    select 1 from public.memberships o
    where o.organization_id = v_m.organization_id and o.role = 'organization_owner' and o.id <> v_m.id
  ) then
    raise exception 'last_owner' using errcode = 'P0001';
  end if;

  update public.memberships set role = p_new_role where id = v_m.id;

  perform app_hidden.audit_event(
    v_m.organization_id, v_m.venue_id, 'member.change_role', 'memberships', v_m.id,
    jsonb_build_object('user_id', v_m.user_id, 'from', v_m.role, 'to', p_new_role)
  );
end;
$$;

CREATE OR REPLACE FUNCTION public.remove_member(p_membership_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_m public.memberships;
begin
  if auth.uid() is null then
    raise exception 'Must be signed in' using errcode = '42501';
  end if;

  select * into v_m from public.memberships where id = p_membership_id for update;
  if not found then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  -- Serialize owner changes per organization: two concurrent demotions/removals of the last
  -- two owners must not both pass the last_owner check below.
  perform pg_advisory_xact_lock(hashtextextended('org-owners:' || v_m.organization_id::text, 0));

  if v_m.user_id = auth.uid() then
    raise exception 'cannot_modify_self' using errcode = 'P0001';
  end if;

  if not app_hidden.can_manage_member_role(v_m.organization_id, v_m.venue_id, v_m.role) then
    raise exception 'forbidden' using errcode = '42501';
  end if;

  if v_m.role in ('organization_owner', 'organization_admin', 'venue_manager')
     and not app_hidden.mfa_satisfied() then
    raise exception 'mfa_required' using errcode = '42501';
  end if;

  if v_m.role = 'organization_owner' and not exists (
    select 1 from public.memberships o
    where o.organization_id = v_m.organization_id and o.role = 'organization_owner' and o.id <> v_m.id
  ) then
    raise exception 'last_owner' using errcode = 'P0001';
  end if;

  delete from public.memberships where id = v_m.id;

  -- Stop pushes to every venue the user can no longer reach (a remaining org-level or
  -- venue-level membership keeps its own tokens working).
  update public.push_tokens pt
     set enabled = false, disabled_at = coalesce(pt.disabled_at, now())
   where pt.user_id = v_m.user_id
     and pt.organization_id = v_m.organization_id
     and pt.enabled
     and not exists (
       select 1 from public.memberships mm
       where mm.user_id = v_m.user_id
         and mm.organization_id = pt.organization_id
         and (mm.venue_id is null or mm.venue_id = pt.venue_id)
     );

  perform app_hidden.audit_event(
    v_m.organization_id, v_m.venue_id, 'member.remove', 'memberships', v_m.id,
    jsonb_build_object('user_id', v_m.user_id, 'role', v_m.role)
  );
end;
$function$;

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

  -- Checked before eligibility (which also requires a single organization) so the caller gets
  -- this reason rather than owner_pin_forbidden. A PIN signs in the whole identity, across all
  -- of its organizations.
  if exists (
    select 1 from public.memberships m
    where m.user_id = p_user_id
      and m.organization_id is distinct from v_org_id
  ) then
    raise exception 'cross_organization_pin_reset_forbidden' using errcode = '42501';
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

alter policy "chat_select_conversation_members" on storage.objects
  using (
    bucket_id = 'chat'
    and app_hidden.storage_path_org_matches_venue(objects.name)
    and (
      (
        array_length(string_to_array(objects.name, '/'), 1) = 4
        and (
          app_hidden.is_conversation_member(app_hidden.storage_path_conversation_id(objects.name))
          or exists (
            select 1 from public.conversations c
            where c.id = app_hidden.storage_path_conversation_id(objects.name)
              and c.type = 'all_staff'
              and app_hidden.has_venue_role(
                c.venue_id,
                array['staff', 'supervisor', 'venue_manager', 'organization_owner', 'organization_admin']::public.app_role[]
              )
          )
        )
        and app_hidden.storage_path_venue_id(objects.name)
          = app_hidden.conversation_venue_id(app_hidden.storage_path_conversation_id(objects.name))
      )
      or (
        array_length(string_to_array(objects.name, '/'), 1) = 3
        and app_hidden.is_conversation_member(app_hidden.storage_path_conversation_id(objects.name))
      )
    )
  );

alter policy "chat_insert_conversation_members" on storage.objects
  with check (
    bucket_id = 'chat'
    and array_length(string_to_array(objects.name, '/'), 1) = 4
    and objects.name ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/[a-zA-Z0-9_\-\.]+$'
    and objects.name !~ '/[.]{1,2}$'
    and app_hidden.storage_path_org_matches_venue(objects.name)
    and (
      app_hidden.is_conversation_member(app_hidden.storage_path_conversation_id(objects.name))
      or exists (
        select 1 from public.conversations c
        where c.id = app_hidden.storage_path_conversation_id(objects.name)
          and c.type = 'all_staff'
          and app_hidden.has_venue_role(
            c.venue_id,
            array['staff', 'supervisor', 'venue_manager', 'organization_owner', 'organization_admin']::public.app_role[]
          )
      )
    )
    and app_hidden.storage_path_venue_id(objects.name)
      = app_hidden.conversation_venue_id(app_hidden.storage_path_conversation_id(objects.name))
  );
