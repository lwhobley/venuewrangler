-- Review fixes: people, shifts and time.

-- ---------------------------------------------------------------------------
-- Deleting a shift clears the link from staff requests and time entries (ON DELETE SET NULL).
-- The update guards on both tables rejected that, so the shift could never be deleted.
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION app_hidden.enforce_staff_request_update()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  -- Account deletion (public.request_account_deletion) clears this account from rows it
  -- touched; these guards exist to stop a *client* editing them, and would otherwise veto
  -- that cleanup (and, for staff_requests, the reviewer_id SET NULL on the final auth delete).
  if app_hidden.account_deletion_in_progress() then
    return new;
  end if;
  -- The shift itself was deleted: let the foreign key clear the link, and close a pending
  -- drop or swap request, which no longer has a shift to act on.
  if old.requested_shift_id is not null and new.requested_shift_id is null
     and not exists (select 1 from public.shifts s where s.id = old.requested_shift_id)
     and to_jsonb(new) - 'requested_shift_id' = to_jsonb(old) - 'requested_shift_id' then
    if old.status = 'pending' and old.kind in ('drop_shift', 'shift_swap', 'open_shift', 'add_shift') then
      new.status := 'cancelled';
      new.response_notes := coalesce(old.response_notes, 'The shift was removed from the schedule.');
    end if;
    return new;
  end if;
  if app_hidden.has_venue_role(
       new.venue_id,
       array['venue_manager', 'organization_owner', 'organization_admin']::public.app_role[]
     )
     and (
       auth.uid() is distinct from old.user_id
       or app_hidden.has_venue_role(new.venue_id, array['organization_owner']::public.app_role[])
     )
  then
    if old.status <> 'pending' then
      raise exception 'only pending requests can be reviewed' using errcode = '42501';
    end if;
    if new.status not in ('approved', 'denied', 'cancelled') then
      raise exception 'manager must set status to approved, denied, or cancelled' using errcode = '42501';
    end if;
    new.reviewer_id := auth.uid();
    new.reviewed_at := now();
    if new.organization_id is distinct from old.organization_id
      or new.venue_id is distinct from old.venue_id
      or new.user_id is distinct from old.user_id
      or new.kind is distinct from old.kind
      or new.title is distinct from old.title
      or new.details is distinct from old.details
      or new.requested_for_date is distinct from old.requested_for_date
      or new.requested_range_start is distinct from old.requested_range_start
      or new.requested_range_end is distinct from old.requested_range_end
      or new.requested_shift_id is distinct from old.requested_shift_id
      or new.availability is distinct from old.availability
      or new.created_at is distinct from old.created_at
    then
      raise exception 'only status, reviewer fields, and response_notes may be updated by a manager' using errcode = '42501';
    end if;
    return new;
  end if;
  if auth.uid() = old.user_id then
    if old.status <> 'pending' then
      raise exception 'this request is no longer pending' using errcode = '42501';
    end if;
    if new.status <> 'cancelled' then
      raise exception 'the requester may only cancel their own request' using errcode = '42501';
    end if;
    if new.organization_id is distinct from old.organization_id
      or new.venue_id is distinct from old.venue_id
      or new.user_id is distinct from old.user_id
      or new.kind is distinct from old.kind
      or new.title is distinct from old.title
      or new.details is distinct from old.details
      or new.requested_for_date is distinct from old.requested_for_date
      or new.requested_range_start is distinct from old.requested_range_start
      or new.requested_range_end is distinct from old.requested_range_end
      or new.requested_shift_id is distinct from old.requested_shift_id
      or new.availability is distinct from old.availability
      or new.reviewer_id is distinct from old.reviewer_id
      or new.reviewed_at is distinct from old.reviewed_at
      or new.response_notes is distinct from old.response_notes
      or new.created_at is distinct from old.created_at
    then
      raise exception 'the requester may only cancel the request' using errcode = '42501';
    end if;
    return new;
  end if;
  raise exception 'not authorized to update this staff request' using errcode = '42501';
end;
$function$;

CREATE OR REPLACE FUNCTION app_hidden.guard_review_row_update()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_new jsonb := to_jsonb(new);
  v_old jsonb := to_jsonb(old);
begin
  if v_new->>'organization_id' is distinct from v_old->>'organization_id'
     or v_new->>'venue_id' is distinct from v_old->>'venue_id' then
    raise exception 'row ownership cannot be changed' using errcode = '42501';
  end if;

  if tg_table_name = 'shift_swaps' then
    if v_new->>'shift_id' is distinct from v_old->>'shift_id' then
      raise exception 'swap shift cannot be changed' using errcode = '42501';
    end if;
    if v_new->>'status' = 'accepted' and v_old->>'status' is distinct from 'accepted' then
      if v_new->>'accepted_by' is null or not exists (
        select 1 from public.memberships m
        where m.user_id = (v_new->>'accepted_by')::uuid
          and m.organization_id = (v_old->>'organization_id')::uuid
          and (m.venue_id = (v_old->>'venue_id')::uuid or m.venue_id is null)
      ) then
        raise exception 'swap accepter must belong to the shift venue'
          using errcode = '42501';
      end if;
    end if;
  end if;

  if tg_table_name = 'time_entries'
     and (v_new->>'location_anomaly' is distinct from v_old->>'location_anomaly'
          or (v_new->>'shift_id' is distinct from v_old->>'shift_id'
              -- A deleted shift clears its link through the foreign key.
              and not (v_new->>'shift_id' is null and not exists (
                select 1 from public.shifts s where s.id = (v_old->>'shift_id')::uuid))))
     and not app_hidden.privilege_gate_is_open('time_entry_correction') then
    raise exception 'punch integrity fields require a manager correction' using errcode = '42501';
  end if;

  return new;
end;
$function$;

CREATE OR REPLACE FUNCTION app_hidden.enforce_time_entry_update()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_attested boolean := app_hidden.privilege_gate_is_open('attested_punch');
  v_venue record;
  v_dist double precision;
  v_correcting boolean := app_hidden.privilege_gate_is_open('time_entry_correction');
  v_old_breaks jsonb := coalesce(old.breaks, '[]'::jsonb);
  v_new_breaks jsonb := coalesce(new.breaks, '[]'::jsonb);
  v_old_len int := jsonb_array_length(v_old_breaks);
  v_new_len int := jsonb_array_length(v_new_breaks);
  v_changed boolean;
  i int;
  v_last jsonb;
begin
  if app_hidden.privilege_gate_is_open('gps_purge')
     and (to_jsonb(new) - 'clock_in_lat' - 'clock_in_lng' - 'clock_in_accuracy_m' - 'clock_out_lat' - 'clock_out_lng' - 'clock_out_accuracy_m' - 'updated_at')
         = (to_jsonb(old) - 'clock_in_lat' - 'clock_in_lng' - 'clock_in_accuracy_m' - 'clock_out_lat' - 'clock_out_lng' - 'clock_out_accuracy_m' - 'updated_at') then
    return new;
  end if;

  -- The linked shift was deleted: the foreign key clears the link and nothing else changes.
  if old.shift_id is not null and new.shift_id is null
     and not exists (select 1 from public.shifts s where s.id = old.shift_id)
     and to_jsonb(new) - 'shift_id' = to_jsonb(old) - 'shift_id' then
    return new;
  end if;
  new.clock_in_attested := old.clock_in_attested;
  new.clock_out_attested := old.clock_out_attested;
  new.punch_source := old.punch_source;

  if new.organization_id is distinct from old.organization_id
     or new.venue_id is distinct from old.venue_id
     or new.user_id is distinct from old.user_id
     or new.clock_in_at is distinct from old.clock_in_at
     or new.clock_in_lat is distinct from old.clock_in_lat
     or new.clock_in_lng is distinct from old.clock_in_lng
     or new.clock_in_accuracy_m is distinct from old.clock_in_accuracy_m
     or new.clock_in_mocked is distinct from old.clock_in_mocked
  then
    raise exception 'clock-in fields and ownership are immutable' using errcode = '42501';
  end if;

  if v_correcting then
    new.updated_at := now();
    return new;
  end if;

  if not old.is_open then
    raise exception 'this time entry is closed; use a manager correction to change it'
      using errcode = '42501';
  end if;

  if not new.is_open then
    new.clock_out_at := now();

    new.clock_out_attested := v_attested;
    if not v_attested and auth.uid() is not distinct from old.user_id
       and coalesce((select s.require_attested_punches from app_hidden.platform_settings s), false) then
      raise exception 'attested_punch_required' using errcode = '42501';
    end if;

    if new.clock_out_mocked then
      raise exception 'Mocked locations are not allowed' using errcode = '42501';
    end if;

    if new.clock_out_accuracy_m is not null and new.clock_out_accuracy_m > 50.0 then
      raise exception 'Location accuracy must be 50m or better' using errcode = '42501';
    end if;

    if not app_hidden.has_venue_role(
      new.venue_id,
      array['venue_manager', 'organization_owner', 'organization_admin']::public.app_role[]
    ) then
      if new.clock_out_lat is null or new.clock_out_lng is null or new.clock_out_accuracy_m is null then
        raise exception 'Clock-out location and accuracy are required' using errcode = '42501';
      end if;
    end if;

    select id, latitude, longitude, geofence_radius_m
    into v_venue
    from public.venues
    where id = new.venue_id;

    if new.clock_out_lat is not null and new.clock_out_lng is not null
       and v_venue.latitude is not null and v_venue.longitude is not null
       and not (v_venue.latitude = 0.0 and v_venue.longitude = 0.0) then
      v_dist := app_hidden.haversine_distance_m(
        new.clock_out_lat,
        new.clock_out_lng,
        v_venue.latitude,
        v_venue.longitude
      );
      if v_dist > v_venue.geofence_radius_m then
        raise exception 'You are outside the venue geofence' using errcode = '42501';
      end if;
    end if;

    v_new_breaks := coalesce(new.breaks, '[]'::jsonb);
    v_new_len := jsonb_array_length(v_new_breaks);
    if v_new_len > 0 then
      v_last := v_new_breaks -> (v_new_len - 1);
      if (v_last ? 'end_at') = false or v_last -> 'end_at' = 'null'::jsonb then
        v_new_breaks := jsonb_set(v_new_breaks, array[(v_new_len - 1)::text, 'end_at'], to_jsonb(now()));
      end if;
    end if;
  end if;

  v_changed := v_new_len <> v_old_len;
  if not v_changed then
    for i in 0 .. v_old_len - 1 loop
      if not app_hidden.break_entries_equal(v_new_breaks -> i, v_old_breaks -> i) then
        v_changed := true;
        exit;
      end if;
    end loop;
  end if;

  if v_changed then
    if v_new_len = v_old_len and v_new_len > 0 then
      for i in 0 .. v_old_len - 2 loop
        if not app_hidden.break_entries_equal(v_new_breaks -> i, v_old_breaks -> i) then
          raise exception 'historical breaks cannot be modified' using errcode = '42501';
        end if;
      end loop;
      if (v_old_breaks -> (v_old_len - 1) ->> 'end_at') is not null then
        raise exception 'no open break to close' using errcode = '42501';
      end if;
      if not app_hidden.break_type_and_start_equal(
        v_new_breaks -> (v_old_len - 1), v_old_breaks -> (v_old_len - 1)
      ) then
        raise exception 'only a break''s end time may be set' using errcode = '42501';
      end if;
      v_new_breaks := jsonb_set(v_new_breaks, array[(v_new_len - 1)::text, 'end_at'], to_jsonb(now()));
    elsif v_new_len = v_old_len + 1 then
      for i in 0 .. v_old_len - 1 loop
        if not app_hidden.break_entries_equal(v_new_breaks -> i, v_old_breaks -> i) then
          raise exception 'historical breaks cannot be modified' using errcode = '42501';
        end if;
      end loop;
      if v_old_len > 0 and (v_old_breaks -> (v_old_len - 1) ->> 'end_at') is null then
        raise exception 'a break is already open' using errcode = '42501';
      end if;
      v_new_breaks := jsonb_set(v_new_breaks, array[(v_new_len - 1)::text, 'start_at'], to_jsonb(now()));
      if new.is_open then
        v_new_breaks := jsonb_set(v_new_breaks, array[(v_new_len - 1)::text, 'end_at'], 'null'::jsonb);
      else
        v_new_breaks := jsonb_set(v_new_breaks, array[(v_new_len - 1)::text, 'end_at'], to_jsonb(now()));
      end if;
    else
      raise exception 'breaks can only be appended to or have their open entry closed'
        using errcode = '42501';
    end if;
  end if;
  new.breaks := v_new_breaks;

  new.updated_at := now();
  return new;
end;
$function$;


-- ---------------------------------------------------------------------------
-- Breaks: always start empty, and must be a list of well-formed breaks. A malformed value made
-- the entry impossible to close or correct.
-- ---------------------------------------------------------------------------
create or replace function app_hidden.time_breaks_valid(p_breaks jsonb)
returns boolean
language plpgsql
immutable
set search_path = ''
as $$
declare
  b jsonb;
begin
  if p_breaks is null then return true; end if;
  if jsonb_typeof(p_breaks) <> 'array' then return false; end if;
  for b in select value from jsonb_array_elements(p_breaks) loop
    if jsonb_typeof(b) <> 'object'
       or coalesce(b ->> 'type', '') not in ('paid', 'unpaid')
       or coalesce(jsonb_typeof(b -> 'start_at'), '') <> 'string'
       or coalesce(jsonb_typeof(b -> 'end_at'), 'null') not in ('string', 'null')
       or (b ->> 'start_at')::timestamptz is null
       or (b ->> 'end_at')::timestamptz < (b ->> 'start_at')::timestamptz then
      return false;
    end if;
  end loop;
  return true;
exception
  when invalid_datetime_format or datetime_field_overflow then
    return false;
end;
$$;
revoke all on function app_hidden.time_breaks_valid(jsonb) from public, anon;
-- Check constraints run as the writing role.
grant execute on function app_hidden.time_breaks_valid(jsonb) to authenticated, service_role;

alter table public.time_entries
  add constraint time_entries_breaks_valid_chk check (app_hidden.time_breaks_valid(breaks));


CREATE OR REPLACE FUNCTION app_hidden.prepare_time_entry_insert()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_attested boolean := app_hidden.privilege_gate_is_open('attested_punch');
  v_venue record;
  v_dist double precision;
  v_prior_match record;
  v_is_manager boolean;
begin
  select id, organization_id, latitude, longitude, geofence_radius_m, timezone
  into v_venue
  from public.venues
  where id = new.venue_id;

  if v_venue.id is null then
    raise exception 'venue % does not exist', new.venue_id;
  end if;

  new.organization_id := v_venue.organization_id;
  v_is_manager := app_hidden.has_venue_role(
    new.venue_id,
    array['venue_manager', 'organization_owner', 'organization_admin']::public.app_role[]
  );
  if not v_is_manager or new.user_id is null then
    new.user_id := auth.uid();
  end if;

  if new.user_id is distinct from auth.uid() and not exists (
    select 1
    from public.memberships m
    where m.user_id = new.user_id
      and m.organization_id = v_venue.organization_id
      and (m.venue_id = new.venue_id or m.venue_id is null)
  ) then
    raise exception 'time entry user must belong to the same venue' using errcode = '23503';
  end if;

  if new.shift_id is not null and not exists (
    select 1
    from public.shifts s
    where s.id = new.shift_id
      and s.venue_id = new.venue_id
      and (v_is_manager or s.staff_id = new.user_id)
  ) then
    -- Same answer for "no such shift", "other venue" and "someone else's shift", so the
    -- error does not reveal which shifts exist.
    raise exception 'shift must be your own shift at this venue' using errcode = '23503';
  end if;

  new.clock_in_at := now();
  new.is_open := true;
  new.clock_out_at := null;
  new.breaks := '[]'::jsonb;

  new.clock_in_attested := v_attested;
  new.clock_out_attested := false;
  new.punch_source := case when v_attested then 'attested' else 'direct' end;
  if not v_attested and new.user_id is not distinct from auth.uid()
     and coalesce((select s.require_attested_punches from app_hidden.platform_settings s), false) then
    raise exception 'attested_punch_required' using errcode = '42501';
  end if;

  if new.clock_in_mocked then
    raise exception 'Mocked locations are not allowed' using errcode = '42501';
  end if;

  if new.clock_in_accuracy_m > 50.0 then
    raise exception 'Location accuracy must be 50m or better' using errcode = '42501';
  end if;

  if v_venue.latitude is not null and v_venue.longitude is not null
     and not (v_venue.latitude = 0.0 and v_venue.longitude = 0.0) then
    v_dist := app_hidden.haversine_distance_m(
      new.clock_in_lat,
      new.clock_in_lng,
      v_venue.latitude,
      v_venue.longitude
    );
    if v_dist > v_venue.geofence_radius_m then
      raise exception 'You are outside the venue geofence' using errcode = '42501';
    end if;
  end if;

  select clock_in_lat, clock_in_lng, clock_in_accuracy_m
  into v_prior_match
  from public.time_entries
  where user_id = new.user_id
    and clock_in_at < (
      ((now() at time zone coalesce(v_venue.timezone, 'UTC'))::date)::timestamp
        at time zone coalesce(v_venue.timezone, 'UTC')
    )
    and clock_in_lat = new.clock_in_lat
    and clock_in_lng = new.clock_in_lng
  limit 1;

  if v_prior_match is not null then
    if new.clock_in_accuracy_m <= 10.0 then
      raise exception 'This location reading is identical to an earlier punch and reports satellite-grade accuracy' using errcode = '42501';
    else
      new.location_anomaly := 'repeated_fix';
    end if;
  end if;

  return new;
end;
$function$;


-- ---------------------------------------------------------------------------
-- Removing a member closes their open punch. It used to stay open: they could no longer see or
-- close it, and the one-open-entry rule then blocked them from clocking in anywhere else.
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.remove_member(p_membership_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_entry public.time_entries;
  v_breaks jsonb;
  v_org_id uuid;
  v_m public.memberships;
begin
  if auth.uid() is null then
    raise exception 'Must be signed in' using errcode = '42501';
  end if;

  select organization_id into v_org_id
  from public.memberships
  where id = p_membership_id;
  if v_org_id is null then
    raise exception 'forbidden' using errcode = '42501';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('org-owners:' || v_org_id::text, 0));

  select * into v_m from public.memberships where id = p_membership_id for update;
  if not found then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if v_m.organization_id is distinct from v_org_id then
    raise exception 'forbidden' using errcode = '42501';
  end if;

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

  for v_entry in
    select * from public.time_entries te
    where te.user_id = v_m.user_id
      and te.organization_id = v_m.organization_id
      and te.is_open
      and not exists (
        select 1 from public.memberships mm
        where mm.user_id = v_m.user_id
          and mm.organization_id = te.organization_id
          and (mm.venue_id is null or mm.venue_id = te.venue_id)
      )
    for update
  loop
    v_breaks := coalesce(v_entry.breaks, '[]'::jsonb);
    if jsonb_array_length(v_breaks) > 0 and (v_breaks -> -1 ->> 'end_at') is null then
      v_breaks := jsonb_set(
        v_breaks, array[(jsonb_array_length(v_breaks) - 1)::text, 'end_at'], to_jsonb(now())
      );
    end if;
    perform app_hidden.open_privilege_gate('time_entry_correction');
    update public.time_entries
       set is_open = false, clock_out_at = now(), breaks = v_breaks
     where id = v_entry.id;
    perform app_hidden.close_privilege_gate('time_entry_correction');
    perform app_hidden.audit_event(
      v_entry.organization_id, v_entry.venue_id, 'time_entry.closed_on_removal',
      'time_entries', v_entry.id, jsonb_build_object('user_id', v_m.user_id)
    );
  end loop;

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


-- ---------------------------------------------------------------------------
-- Owners and admins can still read (not change) the HR row of someone who has left, so final
-- pay can be worked out. The row was kept but nobody could see it.
-- ---------------------------------------------------------------------------
create or replace function app_hidden.can_read_former_staff_profile(p_venue uuid, p_user uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select app_hidden.has_venue_role(
      p_venue, array['organization_owner', 'organization_admin']::public.app_role[]
    ) and not exists (
      select 1 from public.memberships m join public.venues v on v.id = p_venue
      where m.user_id = p_user and m.organization_id = v.organization_id
        and (m.venue_id = p_venue or m.venue_id is null)
    );
$$;
revoke all on function app_hidden.can_read_former_staff_profile(uuid, uuid) from public, anon;
grant execute on function app_hidden.can_read_former_staff_profile(uuid, uuid)
  to authenticated, service_role;

drop policy employee_hr_read on public.employee_hr_profiles;
create policy employee_hr_read on public.employee_hr_profiles
  for select to authenticated
  using (
    (user_id = (select auth.uid()) and app_hidden.is_venue_member(venue_id))
    or app_hidden.can_manage_staff_profile(venue_id, user_id)
    or app_hidden.can_read_former_staff_profile(venue_id, user_id)
  );

-- ---------------------------------------------------------------------------
-- A PIN is shown to the manager who issues it. When that manager is removed or demoted, delete
-- the PINs they issued to people they can no longer manage; a current manager issues a new one.
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION app_hidden.revoke_ineligible_staff_login_pin()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_user uuid := coalesce(new.user_id, old.user_id);
begin
  if tg_op <> 'INSERT' then
    delete from public.staff_login_pins p
    where p.assigned_by = old.user_id
      and p.organization_id = old.organization_id
      and exists (
        select 1 from public.memberships m
        where m.user_id = p.user_id
          and m.organization_id = p.organization_id
          and not app_hidden.user_can_manage_member_role(
            p.assigned_by, m.organization_id, m.venue_id, m.role
          )
      );
  end if;

  if not app_hidden.user_is_pin_eligible(v_user) then
    delete from public.staff_login_pins where user_id = v_user;
  elsif tg_op <> 'DELETE' then
    delete from public.staff_login_pins p
    where p.user_id = v_user
      and (
        (new.role = 'venue_manager' and (tg_op = 'INSERT' or old.role <> 'venue_manager'))
        or (tg_op = 'INSERT' and p.venue_id is distinct from new.venue_id)
      )
      and not exists (
        select 1 from public.memberships am
        where am.user_id = p.assigned_by
          and am.organization_id = p.organization_id
          and am.role in ('organization_owner', 'organization_admin')
      );
  end if;
  return null;
end;
$function$;


-- ---------------------------------------------------------------------------
-- Swaps: when a shift changes hands or is cancelled, close swap requests made by its previous
-- holder. They blocked the new holder from offering the shift.
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION app_hidden.enforce_shift_swap_update()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_uid uuid := auth.uid();
  v_is_manager boolean;
begin
  if app_hidden.account_deletion_in_progress() then
    return new;
  end if;

  -- Immutable columns are frozen for everyone, including managers.
  if new.organization_id is distinct from old.organization_id
    or new.venue_id is distinct from old.venue_id
    or new.shift_id is distinct from old.shift_id
    or new.requested_by is distinct from old.requested_by
    or new.offered_to is distinct from old.offered_to
    or new.created_at is distinct from old.created_at
  then
    raise exception 'only a swap request''s status and accepted_by may change' using errcode = '42501';
  end if;

  -- accepted, declined and cancelled are final, whoever is asking.
  if old.status not in ('pending', 'claimed') then
    raise exception 'this swap request is no longer pending' using errcode = '42501';
  end if;
  -- The shift was reassigned or cancelled (close_superseded_swaps), whoever made that change.
  if new.status = 'cancelled' and new.accepted_by is not distinct from old.accepted_by
     and app_hidden.privilege_gate_is_open('swap_superseded') then
    return new;
  end if;

  if new.status in ('claimed', 'accepted') and new.accepted_by is null then
    raise exception 'an accepted swap must record who accepted it' using errcode = '23514';
  end if;
  if new.status = 'pending' and new.accepted_by is not null then
    raise exception 'an open swap has nobody taking it yet' using errcode = '42501';
  end if;
  if new.status in ('declined', 'cancelled')
     and new.accepted_by is distinct from old.accepted_by then
    raise exception 'accepted_by is set only when a swap is accepted' using errcode = '42501';
  end if;
  if new.accepted_by is not null and new.accepted_by = old.requested_by then
    raise exception 'you cannot take your own shift' using errcode = '42501';
  end if;

  v_is_manager := app_hidden.has_venue_role(
    new.venue_id,
    array['venue_manager', 'organization_owner', 'organization_admin']::public.app_role[]
  );

  if v_is_manager then
    -- Approving a claim approves the person who claimed it; to give the shift to someone
    -- else, reopen the swap first.
    if old.status = 'claimed' and new.status = 'accepted'
       and new.accepted_by is distinct from old.accepted_by then
      raise exception 'approve the person who offered to take this shift, or reopen the swap'
        using errcode = '42501';
    end if;
    if new.status = 'claimed' and new.accepted_by is distinct from v_uid then
      raise exception 'you may only take this shift as yourself' using errcode = '42501';
    end if;
    return new;
  end if;

  if v_uid = old.requested_by then
    if new.status <> 'cancelled' then
      raise exception 'the requester may only cancel their own swap request' using errcode = '42501';
    end if;
    return new;
  end if;

  if new.status = 'declined' then
    if old.status <> 'pending' or old.offered_to is null or old.offered_to <> v_uid then
      raise exception 'only the person this swap was offered to may decline it' using errcode = '42501';
    end if;
    return new;
  end if;

  if new.status = 'claimed' then
    if old.status <> 'pending' then
      raise exception 'someone has already offered to take this shift' using errcode = '42501';
    end if;
    if new.accepted_by is distinct from v_uid then
      raise exception 'you may only accept this swap request as yourself' using errcode = '42501';
    end if;
    if old.offered_to is not null and old.offered_to <> v_uid then
      raise exception 'this swap request was offered to someone else' using errcode = '42501';
    end if;
    return new;
  end if;

  -- The person who claimed the shift can withdraw before a manager decides.
  if new.status = 'pending' and old.status = 'claimed' and old.accepted_by = v_uid then
    return new;
  end if;

  raise exception 'a manager must approve this swap' using errcode = '42501';
end;
$function$;

create or replace function app_hidden.close_superseded_swaps()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if exists (
    select 1 from public.shift_swaps w
    where w.shift_id = new.id and w.status in ('pending', 'claimed')
      and (new.status = 'cancelled' or w.requested_by is distinct from new.staff_id)
  ) then
    perform app_hidden.open_privilege_gate('swap_superseded');
    update public.shift_swaps w set status = 'cancelled'
     where w.shift_id = new.id and w.status in ('pending', 'claimed')
       and (new.status = 'cancelled' or w.requested_by is distinct from new.staff_id);
    perform app_hidden.close_privilege_gate('swap_superseded');
  end if;
  return new;
end;
$$;
revoke all on function app_hidden.close_superseded_swaps() from public, anon, authenticated;
create trigger close_superseded_swaps
  after update of staff_id, status on public.shifts
  for each row
  when (new.staff_id is distinct from old.staff_id
        or (new.status = 'cancelled' and old.status is distinct from 'cancelled'))
  execute function app_hidden.close_superseded_swaps();

-- ---------------------------------------------------------------------------
-- Inviting someone again restarts the 14 days the email promises.
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION app_hidden.enforce_invite_revoke_only()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if app_hidden.account_deletion_in_progress() then
    return new;
  end if;

  if old.status <> 'pending' then
    raise exception 'invites can only move from pending to revoked or accepted'
      using errcode = '42501';
  end if;

  -- Revoking or reconciling a live invite needs authority over the role it ALREADY grants, not
  -- just the role being requested. Otherwise a venue_manager could re-invite (or revoke) an email
  -- that an organization admin had invited as venue_manager. Every client and DEFINER path that
  -- revokes or reconciles (direct RLS update, revoke_invite, prepare_staff_invite) lands here.
  -- Accepting is the invitee's own action and is gated separately below; expired invites grant
  -- nothing, so any manager may clear them.
  if new.status in ('revoked', 'pending')
     and old.expires_at > now()
     and auth.uid() is not null then
    if not app_hidden.can_manage_member_role(old.organization_id, old.venue_id, old.role) then
      raise exception 'Only organization owners and admins may change a manager invite'
        using errcode = '42501';
    end if;
    if old.role = 'venue_manager' and not app_hidden.mfa_satisfied() then
      raise exception 'mfa_required' using errcode = '42501';
    end if;
  end if;

  -- DEFINER reconcile path: status stays pending; only role / display_name may change, the expiry may be extended, and
  -- invited_by may only become the re-inviting caller.
  if new.status = 'pending'
     and app_hidden.privilege_gate_is_open('invite_reconcile') then
    if new.organization_id is distinct from old.organization_id
      or new.venue_id is distinct from old.venue_id
      or new.email is distinct from old.email
      or (new.invited_by is distinct from old.invited_by
          and new.invited_by is distinct from auth.uid())
      or new.created_at is distinct from old.created_at
      or new.expires_at < old.expires_at
    then
      raise exception 'only an invite''s role, display_name or expiry may be reconciled'
        using errcode = '42501';
    end if;
    return new;
  end if;

  if new.status = 'revoked' then
    null; -- managers (RLS) or revoke_invite
  elsif new.status = 'accepted' then
    if not app_hidden.privilege_gate_is_open('invite_accept') then
      raise exception 'invites are accepted through accept_invite' using errcode = '42501';
    end if;
  else
    raise exception 'invites can only move from pending to revoked or accepted'
      using errcode = '42501';
  end if;

  if new.organization_id is distinct from old.organization_id
    or new.venue_id is distinct from old.venue_id
    or new.email is distinct from old.email
    or new.role is distinct from old.role
    or new.invited_by is distinct from old.invited_by
    or new.created_at is distinct from old.created_at
    or new.expires_at is distinct from old.expires_at
  then
    raise exception 'only an invite''s status may be changed' using errcode = '42501';
  end if;
  return new;
end;
$function$;

CREATE OR REPLACE FUNCTION public.prepare_staff_invite(p_venue_id uuid, p_email text, p_role app_role, p_display_name text DEFAULT NULL::text)
 RETURNS invites
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_invite public.invites;
  v_display text := nullif(trim(p_display_name), '');
  v_org uuid;
begin
  if not app_hidden.has_venue_role(
    p_venue_id,
    array['venue_manager', 'organization_admin', 'organization_owner']::public.app_role[]
  ) then
    raise exception 'Only managers may invite staff' using errcode = '42501';
  end if;

  if p_role not in ('staff', 'supervisor', 'venue_manager')
    or p_role is null
    or p_email is null
    or length(p_email) > 254
    or p_email !~ '^[^[:space:]@]+@[^[:space:]@]+[.][^[:space:]@]+$'
  then
    raise exception 'Invalid invite email or role' using errcode = '22023';
  end if;

  select v.organization_id into v_org from public.venues v where v.id = p_venue_id;
  if not app_hidden.can_manage_member_role(v_org, p_venue_id, p_role) then
    raise exception 'Only organization owners and admins may invite managers'
      using errcode = '42501';
  end if;
  if p_role = 'venue_manager' and not app_hidden.mfa_satisfied() then
    raise exception 'mfa_required' using errcode = '42501';
  end if;

  perform pg_advisory_xact_lock(
    hashtextextended(p_venue_id::text || lower(trim(p_email)), 0)
  );

  -- Trusted replacement follows the same revoke transition clients may perform.
  update public.invites
  set status = 'revoked'
  where venue_id = p_venue_id
    and email = lower(trim(p_email))
    and status = 'pending'
    and expires_at <= now();

  select * into v_invite
  from public.invites
  where venue_id = p_venue_id
    and email = lower(trim(p_email))
    and status = 'pending';

  if found then
    -- Reconcile when the manager re-invites with a different role or name so the
    -- pending row matches what they just submitted (status stays pending).
    -- The re-inviter becomes invited_by (see enforce_invite_revoke_only above).
    -- The invitation email says it lasts 14 days, so inviting again restarts them.
    perform app_hidden.open_privilege_gate('invite_reconcile');
    update public.invites
    set role = p_role,
        display_name = v_display,
        invited_by = auth.uid(),
        expires_at = greatest(expires_at, now() + interval '14 days')
    where id = v_invite.id
    returning * into v_invite;
    perform app_hidden.close_privilege_gate('invite_reconcile');
    return v_invite;
  end if;

  insert into public.invites (venue_id, email, role, display_name)
  values (p_venue_id, p_email, p_role, v_display)
  returning * into v_invite;

  return v_invite;
end;
$function$;


-- ---------------------------------------------------------------------------
-- Ownership: transfers take the same lock as removals and account deletion, and nobody can hold
-- two organization-level rows (the unique constraint treats null venue_id values as distinct).
-- ---------------------------------------------------------------------------
create unique index memberships_one_org_level_row_idx
  on public.memberships (user_id, organization_id) where venue_id is null;


CREATE OR REPLACE FUNCTION public.transfer_ownership(p_organization_id uuid, p_new_owner_user_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_existing public.memberships;
begin
  -- Before any check, so each one sees the result of a concurrent removal, transfer or deletion.
  perform pg_advisory_xact_lock(hashtextextended('org-owners:' || p_organization_id::text, 0));
  if auth.uid() is null
     or not app_hidden.has_org_role(p_organization_id, array['organization_owner']::public.app_role[]) then
    raise exception 'forbidden' using errcode = '42501';
  end if;

  if p_new_owner_user_id = auth.uid() then
    raise exception 'cannot_modify_self' using errcode = 'P0001';
  end if;

  if not app_hidden.mfa_satisfied() then
    raise exception 'mfa_required' using errcode = '42501';
  end if;

  if not exists (
    select 1 from public.memberships m
    where m.organization_id = p_organization_id and m.user_id = p_new_owner_user_id
  ) then
    raise exception 'target_not_a_member' using errcode = 'P0001';
  end if;

  if exists (
    select 1 from public.account_deletion_jobs j
    where j.user_id = p_new_owner_user_id and j.status <> 'completed'
  ) then
    raise exception 'target_not_a_member' using errcode = 'P0001';
  end if;
  select * into v_existing from public.memberships
  where organization_id = p_organization_id and user_id = p_new_owner_user_id and venue_id is null
  for update;

  if found then
    if v_existing.role <> 'organization_owner' then
      update public.memberships set role = 'organization_owner' where id = v_existing.id;
    end if;
  else
    insert into public.memberships (user_id, organization_id, venue_id, role, created_by)
    values (p_new_owner_user_id, p_organization_id, null, 'organization_owner', auth.uid());
  end if;

  perform app_hidden.audit_event(
    p_organization_id, null, 'member.transfer_ownership', 'memberships', null,
    jsonb_build_object('new_owner_user_id', p_new_owner_user_id)
  );
end;
$function$;


-- An account whose deletion failed and is waiting to be retried is still being deleted.

CREATE OR REPLACE FUNCTION public.create_workspace(p_organization_name text, p_venue_name text, p_timezone text DEFAULT 'UTC'::text)
 RETURNS TABLE(organization_id uuid, organization_name text, organization_created_at timestamp with time zone, venue_id uuid, venue_name text, venue_created_at timestamp with time zone)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_uid uuid := auth.uid();
  v_org_name text := trim(p_organization_name);
  v_venue_name text := trim(p_venue_name);
  v_timezone text := coalesce(nullif(trim(p_timezone), ''), 'UTC');
  v_org_id uuid;
  v_venue_id uuid;
begin
  if v_uid is null then
    raise exception 'Must be signed in to create a workspace' using errcode = '42501';
  end if;

  if exists (
    select 1 from public.account_deletion_jobs j
    where j.user_id = v_uid
      and j.status <> 'completed'
  ) then
    raise exception 'This account is being deleted and cannot create a workspace'
      using errcode = '42501';
  end if;

  if char_length(v_org_name) = 0 or char_length(v_org_name) > 120 then
    raise exception 'Organization name must be 1-120 characters' using errcode = '22023';
  end if;
  if char_length(v_venue_name) = 0 or char_length(v_venue_name) > 120 then
    raise exception 'Venue name must be 1-120 characters' using errcode = '22023';
  end if;

  if v_timezone not in (select name from pg_catalog.pg_timezone_names) then
    raise exception 'Unknown time zone' using errcode = '22023';
  end if;

  perform pg_advisory_xact_lock(hashtext('create_workspace:' || v_uid::text));

  if (select count(*) from public.organizations o
      where o.created_by = v_uid and o.created_at > now() - interval '1 day') >= 3 then
    raise exception 'workspace_rate_limited' using errcode = 'P0001';
  end if;
  if (select count(*) from public.memberships m
      where m.user_id = v_uid and m.role = 'organization_owner') >= 10 then
    raise exception 'workspace_limit_reached' using errcode = 'P0001';
  end if;

  insert into public.organizations (name, created_by)
  values (v_org_name, v_uid)
  returning id into v_org_id;

  insert into public.venues (organization_id, name, created_by, timezone)
  values (v_org_id, v_venue_name, v_uid, v_timezone)
  returning id into v_venue_id;

  -- venue_id is null here by design: memberships_org_level_roles_check requires it for an
  -- organization_owner row. The owner's access to this (and any future) venue in the org
  -- comes from the org-level role, not a per-venue grant.
  insert into public.memberships (user_id, organization_id, venue_id, role, created_by)
  values (v_uid, v_org_id, null, 'organization_owner', v_uid);

  return query
    select o.id, o.name, o.created_at, v.id, v.name, v.created_at
    from public.organizations o
    join public.venues v on v.organization_id = o.id
    where o.id = v_org_id and v.id = v_venue_id;
end;
$function$;

CREATE OR REPLACE FUNCTION public.accept_invite(p_invite_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_email text;
  v_invite public.invites;
  v_existing public.app_role;
  v_role public.app_role;
begin
  if auth.uid() is null then
    raise exception 'Must be signed in' using errcode = '42501';
  end if;

  if exists (
    select 1 from public.account_deletion_jobs j
    where j.user_id = auth.uid() and j.status <> 'completed'
  ) then
    raise exception 'This account is being deleted' using errcode = '42501';
  end if;

  select lower(u.email) into v_email from auth.users u
  where u.id = auth.uid() and u.email_confirmed_at is not null;
  if v_email is null then
    raise exception 'email_not_verified' using errcode = '42501';
  end if;

  select * into v_invite from public.invites where id = p_invite_id for update;
  if not found or lower(v_invite.email) <> v_email then
    raise exception 'invite_not_found' using errcode = 'P0002';
  end if;
  if v_invite.status <> 'pending' or v_invite.expires_at <= now() then
    raise exception 'invite_not_pending' using errcode = 'P0001';
  end if;

  -- The inviter must still be allowed to grant this role. An invite from someone who has since
  -- been removed, demoted or deleted (invited_by nulled) no longer carries authority.
  if not app_hidden.user_can_manage_member_role(
    v_invite.invited_by, v_invite.organization_id, v_invite.venue_id, v_invite.role
  ) then
    raise exception 'invite_inviter_not_authorized' using errcode = '42501';
  end if;

  select m.role into v_existing
  from public.memberships m
  where m.user_id = auth.uid()
    and m.organization_id = v_invite.organization_id
    and m.venue_id is not distinct from v_invite.venue_id
  for update;

  if not found then
    insert into public.memberships (user_id, organization_id, venue_id, role, created_by)
    values (auth.uid(), v_invite.organization_id, v_invite.venue_id, v_invite.role, v_invite.invited_by)
    on conflict (user_id, organization_id, venue_id) do nothing;
  elsif v_existing is distinct from v_invite.role then
    -- A role change through an invite needs the same authority as change_member_role: the
    -- inviter must be able to manage the member's current role too (so a manager cannot
    -- demote a peer manager or an admin by re-inviting them).
    if not app_hidden.user_can_manage_member_role(
      v_invite.invited_by, v_invite.organization_id, v_invite.venue_id, v_existing
    ) then
      raise exception 'invite_inviter_not_authorized' using errcode = '42501';
    end if;
    update public.memberships m
       set role = v_invite.role
     where m.user_id = auth.uid()
       and m.organization_id = v_invite.organization_id
       and m.venue_id is not distinct from v_invite.venue_id;
  end if;

  select m.role into v_role
  from public.memberships m
  where m.user_id = auth.uid()
    and m.organization_id = v_invite.organization_id
    and m.venue_id is not distinct from v_invite.venue_id;

  if v_role is distinct from v_invite.role then
    raise exception 'membership_role_mismatch' using errcode = 'P0001';
  end if;

  perform app_hidden.open_privilege_gate('invite_accept');
  update public.invites set status = 'accepted' where id = v_invite.id;
  perform app_hidden.close_privilege_gate('invite_accept');

  perform app_hidden.audit_event(
    v_invite.organization_id, v_invite.venue_id, 'invite.accept', 'invites', v_invite.id,
    jsonb_build_object('role', v_invite.role, 'previous_role', v_existing)
  );
end;
$function$;

CREATE OR REPLACE FUNCTION public.verify_staff_login_pin(p_email text, p_pin text)
 RETURNS TABLE(outcome text, user_id uuid, email text, retry_after_seconds integer)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
    where j.user_id = v_user_id and j.status <> 'completed'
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
$function$;
