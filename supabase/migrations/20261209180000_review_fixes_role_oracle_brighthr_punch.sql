-- Code review fixes (2026-12-09):
--   1. public.change_member_role: enforce caller authorization BEFORE checking
--      org/venue scope or returning early on a no-op role match, closing the
--      cross-tenant membership existence and role oracle.
--   2. public.prune_brighthr_stale_employees: move stale unlinked employee
--      pruning into a lease-fenced SECURITY DEFINER RPC that checks live rows
--      in public.brighthr_employee_mappings atomically under FOR UPDATE.
--   3. public.punch_nonce_is_in_flight: let time-clock-punch distinguish a
--      concurrent retry while attestation is still in flight from an expired
--      or replayed nonce.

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

revoke all on function public.change_member_role(uuid, public.app_role) from public, anon;
grant execute on function public.change_member_role(uuid, public.app_role) to authenticated;

-- Lease-fenced stale-employee pruning: checks live links in SQL under FOR UPDATE
-- so a concurrent /link call cannot be cascade-deleted by a stale JS snapshot,
-- and an expired worker cannot prune rows owned by a newer run.
create or replace function public.prune_brighthr_stale_employees(
  p_connection_id uuid,
  p_lease_until timestamptz,
  p_synced_at timestamptz
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform 1 from public.brighthr_connections
  where id = p_connection_id
    and sync_lease_until = p_lease_until
    and sync_lease_until > clock_timestamp()
  for update;
  if not found then
    raise exception 'BrightHR sync lease lost' using errcode = '55000';
  end if;

  delete from public.brighthr_employees e
  where e.connection_id = p_connection_id
    and e.synced_at < p_synced_at
    and not exists (
      select 1 from public.brighthr_employee_mappings m
      where m.connection_id = e.connection_id
        and m.external_employee_id = e.external_employee_id
    );
end;
$$;

revoke all on function public.prune_brighthr_stale_employees(uuid, timestamptz, timestamptz)
  from public, anon, authenticated;
grant execute on function public.prune_brighthr_stale_employees(uuid, timestamptz, timestamptz)
  to service_role;

-- Returns true while the first request for a consumed nonce is still verifying
-- attestation and has not yet written its receipt.
create or replace function public.punch_nonce_is_in_flight(
  p_user_id uuid,
  p_nonce_hash text
)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.punch_nonces n
    where n.user_id = p_user_id
      and n.nonce_hash = p_nonce_hash
      and n.consumed_at is not null
      and n.consumed_at > now() - interval '15 seconds'
      and n.receipt_entry_id is null
  );
$$;

revoke all on function public.punch_nonce_is_in_flight(uuid, text)
  from public, anon, authenticated;
grant execute on function public.punch_nonce_is_in_flight(uuid, text)
  to service_role;
