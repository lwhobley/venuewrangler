-- The database part of the twenty priority fixes from the full review of 2026-12-26. Functions
-- are the current definitions with only the changes described here.

-- ---------------------------------------------------------------------------
-- Team: removing someone also withdraws invitations still waiting for them, which would let them
-- straight back in. Removing a co-owner or organization admin ends every role they hold there.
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
     and auth.uid() is not null
     -- remove_member has already checked that the caller may remove this person.
     and not (new.status = 'revoked' and app_hidden.privilege_gate_is_open('member_removal')) then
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

  -- Someone removed at organization level (a co-owner or admin) may also hold a venue role from
  -- before. Leaving the organization ends those too.
  delete from public.memberships m
  where m.id = v_m.id
     or (v_m.venue_id is null and m.user_id = v_m.user_id and m.organization_id = v_m.organization_id);

  perform app_hidden.open_privilege_gate('member_removal');
  update public.invites i
     set status = 'revoked'
   where i.organization_id = v_m.organization_id
     and i.status = 'pending'
     and lower(i.email) = (select lower(u.email) from auth.users u where u.id = v_m.user_id)
     and (v_m.venue_id is null or i.venue_id = v_m.venue_id);
  perform app_hidden.close_privilege_gate('member_removal');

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
-- Payroll: who worked in a period, including people who have since left, and the hours kept for
-- deleted accounts. Managers only.
-- ---------------------------------------------------------------------------
create function public.time_review_people(p_venue_id uuid, p_from timestamptz, p_to timestamptz)
returns table (user_id uuid, display_name text, is_member boolean)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if auth.uid() is null or not app_hidden.has_venue_role(
    p_venue_id, array['venue_manager', 'organization_owner', 'organization_admin']::public.app_role[]
  ) then
    raise exception 'Only managers can review hours' using errcode = '42501';
  end if;
  return query
    select w.user_id, app_hidden.staff_display_name(p_venue_id, w.user_id),
      exists (
        select 1 from public.memberships m join public.venues v on v.id = p_venue_id
        where m.user_id = w.user_id and m.organization_id = v.organization_id
          and (m.venue_id = p_venue_id or m.venue_id is null)
      )
    from (
      select distinct te.user_id from public.time_entries te
      where te.venue_id = p_venue_id and te.clock_in_at >= p_from and te.clock_in_at < p_to
    ) w;
end;
$$;
revoke all on function public.time_review_people(uuid, timestamptz, timestamptz) from public, anon;
grant execute on function public.time_review_people(uuid, timestamptz, timestamptz) to authenticated;

create function public.retained_time_review(p_venue_id uuid, p_from timestamptz, p_to timestamptz)
returns table (id uuid, person text, display_name text, clock_in_at timestamptz, clock_out_at timestamptz, breaks jsonb)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if auth.uid() is null or not app_hidden.has_venue_role(
    p_venue_id, array['venue_manager', 'organization_owner', 'organization_admin']::public.app_role[]
  ) then
    raise exception 'Only managers can review hours' using errcode = '42501';
  end if;
  return query
    select t.id, t.anonymized_user_label,
      -- Kept with the wage record the venue must hold, and needed to pay the last wages. Like any
      -- former employee's record, it is for owners and organization admins only.
      case when app_hidden.has_venue_role(
        p_venue_id, array['organization_owner', 'organization_admin']::public.app_role[]
      ) then
        (select w.legal_name from public.retained_wage_profiles w
         where w.venue_id = p_venue_id and w.anonymized_user_label = t.anonymized_user_label
           and nullif(trim(w.legal_name), '') is not null
         order by w.retained_at desc limit 1)
      end,
      t.clock_in_at, t.clock_out_at, t.breaks
    from public.retained_time_entries t
    where t.venue_id = p_venue_id and t.retention_reason = 'account_deletion'
      and t.clock_in_at >= p_from and t.clock_in_at < p_to
    order by t.clock_in_at, t.id;
end;
$$;
revoke all on function public.retained_time_review(uuid, timestamptz, timestamptz) from public, anon;
grant execute on function public.retained_time_review(uuid, timestamptz, timestamptz) to authenticated;

-- A correction made from an old screen does not replace a clock-out or break recorded since.
drop function public.correct_time_entry(uuid, timestamptz, jsonb, text);
CREATE OR REPLACE FUNCTION public.correct_time_entry(p_entry_id uuid, p_clock_out_at timestamp with time zone DEFAULT NULL::timestamp with time zone, p_breaks jsonb DEFAULT NULL::jsonb, p_reason text DEFAULT NULL::text, p_expected_updated_at timestamp with time zone DEFAULT NULL::timestamp with time zone)
 RETURNS time_entries
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_entry public.time_entries;
  v_before jsonb;
begin
  select * into v_entry from public.time_entries where id = p_entry_id for update;
  if v_entry.id is null then
    raise exception 'forbidden: only managers can correct time entries' using errcode = '42501';
  end if;
  if not app_hidden.has_venue_role(
    v_entry.venue_id,
    array['venue_manager', 'organization_owner', 'organization_admin']::public.app_role[]
  ) then
    raise exception 'forbidden: only managers can correct time entries' using errcode = '42501';
  end if;
  if v_entry.user_id = auth.uid() then
    raise exception 'managers cannot correct their own time entries' using errcode = '42501';
  end if;
  -- Browsers keep time to the millisecond.
  if p_expected_updated_at is not null
     and date_trunc('milliseconds', p_expected_updated_at) <> date_trunc('milliseconds', v_entry.updated_at) then
    raise exception 'this punch changed since it was opened' using errcode = 'PT409';
  end if;
  if p_clock_out_at is not null then
    if p_clock_out_at <= v_entry.clock_in_at then
      raise exception 'clock-out must be after clock-in' using errcode = '22023';
    end if;
    if p_clock_out_at > now() + interval '1 minute' then
      raise exception 'clock-out cannot be in the future' using errcode = '22023';
    end if;
  end if;
  v_before := app_hidden.scrub_time_entry_json(to_jsonb(v_entry));
  perform app_hidden.open_privilege_gate('time_entry_correction');
  update public.time_entries
  set
    clock_out_at = coalesce(p_clock_out_at, clock_out_at),
    is_open = case when p_clock_out_at is not null then false else is_open end,
    breaks = coalesce(p_breaks, breaks)
  where id = p_entry_id
  returning * into v_entry;
  perform app_hidden.close_privilege_gate('time_entry_correction');
  insert into public.audit_log (
    organization_id, venue_id, actor_user_id, action, target_table, target_id, metadata
  ) values (
    v_entry.organization_id, v_entry.venue_id, auth.uid(), 'time_entry.correct',
    'time_entries', v_entry.id,
    jsonb_build_object(
      'before', v_before,
      'after', app_hidden.scrub_time_entry_json(to_jsonb(v_entry)),
      'reason', p_reason
    )
  );
  return v_entry;
end;
$function$;
revoke all on function public.correct_time_entry(uuid, timestamptz, jsonb, text, timestamptz) from public, anon;
grant execute on function public.correct_time_entry(uuid, timestamptz, jsonb, text, timestamptz) to authenticated;

-- Hours kept so far from someone who was clocked in end when the account was deleted.
update public.retained_time_entries t
set clock_out_at = t.retained_at,
    breaks = case when jsonb_array_length(t.breaks) > 0 and (t.breaks -> -1 ->> 'end_at') is null
      then jsonb_set(t.breaks, array[(jsonb_array_length(t.breaks) - 1)::text, 'end_at'], to_jsonb(t.retained_at))
      else t.breaks end
where t.clock_out_at is null and t.retention_reason = 'account_deletion';

-- Deleting an account while clocked in ends the punch, and an open break, at that moment. The kept
-- record had no end, so its hours could not be worked out.
do $$
declare
  v_def text := pg_get_functiondef('public.request_account_deletion_impl(text)'::regprocedure);
  v_line constant text := 'te.shift_id, te.clock_in_at, te.clock_out_at, te.breaks, te.location_anomaly';
begin
  if (length(v_def) - length(replace(v_def, v_line, ''))) <> length(v_line) then
    raise exception 'request_account_deletion_impl is not the version this migration expects';
  end if;
  execute replace(v_def, v_line,
    'te.shift_id, te.clock_in_at, coalesce(te.clock_out_at, now()),
    case when te.is_open and jsonb_array_length(te.breaks) > 0 and (te.breaks -> -1 ->> ''end_at'') is null
      then jsonb_set(te.breaks, array[(jsonb_array_length(te.breaks) - 1)::text, ''end_at''], to_jsonb(now()))
      else te.breaks end,
    te.location_anomaly');
end;
$$;

-- ---------------------------------------------------------------------------
-- Private events: a completed event no longer holds the rest of its four hours, staff cannot
-- complete one before it starts, and cancelling the event order of one that already took place
-- leaves its completed booking alone.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION app_hidden.guard_reservation_against_confirmed_beos()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  perform pg_advisory_xact_lock(
    hashtextextended('beo-reservation:' || new.venue_id::text, 0)
  );

  if new.status not in ('cancelled', 'no_show', 'completed') and (
    exists (
      select 1
      from public.crm_beos b
      where b.venue_id = new.venue_id
        and (b.status = 'confirmed' or (b.status = 'amended' and exists (
          select 1 from public.reservations held
          where held.beo_id = b.id and held.status not in ('cancelled', 'no_show')
        )))
        -- Marked complete: the party has left, so the rest of its time is free again. Not before
        -- it was due, which is a mistake, and not for the new date of one being moved.
        and not exists (
          select 1 from public.reservations done
          where done.beo_id = b.id and done.status = 'completed' and done.reservation_time <= now()
            and (b.status = 'confirmed' or done.reservation_time = b.event_date)
        )
        and b.event_date is not null
        and new.beo_id is distinct from b.id
        and new.reservation_time < b.event_date + interval '240 minutes'
        and new.reservation_time + make_interval(mins => new.duration_minutes) > b.event_date
    ) or exists (
      select 1
      from public.reservations held
      join public.crm_beos b on b.id = held.beo_id
      where held.venue_id = new.venue_id
        and held.id <> new.id
        and held.status not in ('cancelled', 'no_show')
        and (held.status <> 'completed' or held.reservation_time > now())
        and b.status in ('confirmed', 'amended')
        and new.beo_id is distinct from b.id
        and new.reservation_time < held.reservation_time + make_interval(mins => held.duration_minutes)
        and new.reservation_time + make_interval(mins => new.duration_minutes) > held.reservation_time
    )
  ) then
    raise exception 'reservation_hold_conflict: the requested time overlaps a confirmed event'
      using errcode = '23505';
  end if;
  -- An event put back after it was completed: its time may have been booked since.
  if tg_op = 'UPDATE' and new.beo_id is not null and old.status = 'completed'
     and new.status not in ('cancelled', 'no_show', 'completed') and exists (
      select 1 from public.reservations r
      where r.venue_id = new.venue_id and r.id <> new.id
        and r.status not in ('cancelled', 'no_show', 'completed')
        and r.reservation_time < new.reservation_time + make_interval(mins => new.duration_minutes)
        and r.reservation_time + make_interval(mins => r.duration_minutes) > new.reservation_time
    ) then
    raise exception 'reservation_hold_conflict: the time was booked after this event was completed'
      using errcode = '23505';
  end if;
  return new;
end;
$function$;

CREATE OR REPLACE FUNCTION app_hidden.crm_beos_sync_reservation()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_existing uuid;
  v_guest_name text;
  v_guest_phone text;
  v_guest_email text;
  v_sync boolean := false;
  v_moved boolean := false;
begin
  if new.status = 'confirmed' then
    if new.event_date is null then
      raise exception 'choose an event start time before confirming the BEO'
        using errcode = '22023';
    end if;
    if tg_op = 'INSERT' then
      v_sync := true;
    else
      v_sync := old.status is distinct from 'confirmed'
        or new.event_date is distinct from old.event_date
        or new.guest_count is distinct from old.guest_count
        or new.venue_space is distinct from old.venue_space
        or new.lead_id is distinct from old.lead_id;
    end if;
  end if;
  -- An amended event also holds its proposed time, so that time has to be free too.
  if tg_op = 'UPDATE' then
    v_moved := new.status = 'amended' and new.event_date is not null
      and new.event_date is distinct from old.event_date;
  end if;
  if v_sync or v_moved then
    perform pg_advisory_xact_lock(hashtextextended('beo:' || new.venue_id::text, 0));
    -- Correcting the details of an event that already took place claims no time: what followed it
    -- may have been booked since.
    if not exists (
      select 1 from public.reservations done
      where done.beo_id = new.id and done.status = 'completed'
        and done.reservation_time = new.event_date and done.reservation_time <= now()
    ) and exists (
      select 1 from public.reservations r
      where r.venue_id = new.venue_id
        and r.status not in ('cancelled', 'no_show')
        and (r.status <> 'completed' or (r.beo_id is not null and r.reservation_time > now()))
        and r.beo_id is distinct from new.id
        and r.reservation_time < new.event_date + interval '240 minutes'
        and r.reservation_time + make_interval(mins => r.duration_minutes)
          > new.event_date
    ) then
      raise exception 'reservation_hold_conflict: the requested event window is already held'
        using errcode = '23505';
    end if;
  end if;
  if v_sync then
    select id into v_existing from public.reservations where beo_id = new.id;
    if new.lead_id is not null then
      select full_name, phone, email
        into v_guest_name, v_guest_phone, v_guest_email
        from public.crm_leads where id = new.lead_id and venue_id = new.venue_id;
    end if;
    if v_existing is null then
      insert into public.reservations (
        venue_id, beo_id, guest_name, guest_phone, guest_email, party_size,
        reservation_time, duration_minutes, source, status, notes
      ) values (
        new.venue_id, new.id, coalesce(v_guest_name, new.event_name),
        v_guest_phone, v_guest_email, coalesce(new.guest_count, 1),
        new.event_date, 240, 'private_event', 'confirmed',
        nullif(concat_ws(' / ', new.menu_appetizers, new.menu_entrees), '')
      );
    else
      update public.reservations set
        reservation_time = new.event_date, duration_minutes = 240,
        party_size = coalesce(new.guest_count, party_size),
        guest_name = coalesce(v_guest_name, guest_name),
        guest_phone = coalesce(v_guest_phone, guest_phone),
        guest_email = coalesce(v_guest_email, guest_email),
        -- Correcting details must not reopen an event that is under way or finished.
        status = case
          -- Compared with the booking: the date may have moved while the event was amended.
          when new.event_date is distinct from reservations.reservation_time
            or reservations.status not in ('seated', 'completed') then 'confirmed'
          else reservations.status
        end,
        notes = nullif(concat_ws(' / ', new.menu_appetizers, new.menu_entrees), ''),
        updated_at = now()
      where id = v_existing;
    end if;
  end if;
  -- A booking with no lead is listed under the event's name, so a rename follows it there.
  if tg_op = 'UPDATE' and new.lead_id is null
     and new.event_name is distinct from old.event_name then
    update public.reservations set guest_name = new.event_name, updated_at = now()
    where beo_id = new.id and guest_name = old.event_name;
  end if;
  if tg_op = 'UPDATE' then
    if new.status = 'cancelled' and old.status is distinct from 'cancelled' then
      update public.reservations set status = 'cancelled', updated_at = now()
        where beo_id = new.id and (status <> 'completed' or reservation_time > now());
    end if;
    if new.status is distinct from old.status then
      insert into public.crm_activity_log (venue_id, lead_id, actor_id, kind, detail)
        values (new.venue_id, new.lead_id, auth.uid(), 'beo_status_changed',
          old.status || ' -> ' || new.status);
    end if;
  end if;
  return new;
end;
$function$;

CREATE OR REPLACE FUNCTION app_hidden.guard_private_event_reservation()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_beo_status text;
begin
  if old.beo_id is null or auth.uid() is null or app_hidden.account_deletion_in_progress() then
    return new;
  end if;
  select b.status into v_beo_status from public.crm_beos b where b.id = old.beo_id;

  if v_beo_status = 'cancelled' and new.status is distinct from old.status
     and new.status not in ('cancelled', 'no_show') then
    raise exception 'This event was cancelled. Confirm its event order again first.'
      using errcode = '42501';
  end if;

  if app_hidden.has_venue_role(
    old.venue_id,
    array['venue_manager', 'organization_owner', 'organization_admin']::public.app_role[]
  ) then
    return new;
  end if;

  if new.beo_id is distinct from old.beo_id and v_beo_status is not null then
    raise exception 'Only managers may detach a private event from its reservation'
      using errcode = '42501';
  end if;
  if new.status = 'cancelled' and old.status is distinct from 'cancelled' then
    raise exception 'Only managers may cancel a private event' using errcode = '42501';
  end if;
  if new.status = 'completed' and old.status is distinct from 'completed'
     and old.reservation_time > now() then
    raise exception 'This event has not started yet. Only managers may complete it early.'
      using errcode = '42501';
  end if;
  if (new.status is distinct from old.status and new.status not in ('seated', 'completed'))
     or new.reservation_time is distinct from old.reservation_time
     or new.duration_minutes is distinct from old.duration_minutes
     or new.party_size is distinct from old.party_size then
    raise exception 'Only managers may change a private event' using errcode = '42501';
  end if;
  return new;
end;
$function$;

-- ---------------------------------------------------------------------------
-- Floor: a late party can be seated at its own table when another booking follows.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.assign_tables_to_reservation(p_venue_id uuid, p_table_ids uuid[], p_reservation_id uuid, p_hold_type text DEFAULT 'reserved'::text, p_starts_at timestamp with time zone DEFAULT now(), p_ends_at timestamp with time zone DEFAULT (now() + '01:30:00'::interval))
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_table_id uuid;
  v_party_size integer;
  v_res_status text;
  v_table_count integer;
  v_total_capacity integer;
  v_held_ids uuid[];
  -- A hold starting further ahead than this is a later booking: it may go on a table that is busy
  -- now, and it does not mark the table reserved yet.
  c_later_hold_lead constant interval := interval '30 minutes';
  v_later_hold boolean;
  v_ends_at timestamptz := p_ends_at;
  v_own_turn boolean;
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
  where r.id = p_reservation_id and r.venue_id = p_venue_id for update;
  if v_party_size is null then
    raise exception 'reservation does not belong to this venue' using errcode = '23503';
  end if;
  if v_res_status in ('cancelled', 'no_show', 'completed') then
    raise exception 'cannot assign tables to a closed reservation' using errcode = '23514';
  end if;

  -- Assignment expiry is not a checkout. A seated booking stays seated until closed.
  if v_res_status = 'seated' then
    raise exception 'reservation already assigned' using errcode = '23505';
  end if;

  -- Before the table locks: this update takes the venue's BEO lock, and every other writer
  -- takes that lock before a table lock.
  if p_hold_type = 'seated' then
    perform app_hidden.open_privilege_gate('floor_assignment');
    update public.reservations set status = 'seated', seated_at = coalesce(seated_at, now())
    where id = p_reservation_id and venue_id = p_venue_id;
    perform app_hidden.close_privilege_gate('floor_assignment');
  end if;

  -- The reservation row is locked first so a concurrent cancellation cannot leave a hold.
  select coalesce(array_agg(distinct a.table_id), '{}'::uuid[]) into v_held_ids
  from public.floor_table_assignments a
  where a.reservation_id = p_reservation_id and a.venue_id = p_venue_id and a.released_at is null;

  v_held_ids := app_hidden.floor_group_ids(p_venue_id, v_held_ids);
  for v_table_id in select distinct t.id from unnest(p_table_ids || v_held_ids) as t(id) order by 1 loop
    perform pg_advisory_xact_lock(hashtext('floor-table:' || p_venue_id::text || ':' || v_table_id::text));
  end loop;

  -- Refuse a stale selection if another device merged tables after the picker opened.
  perform 1 from public.floor_tables t
    where t.venue_id = p_venue_id and t.id = any(p_table_ids) order by t.id for update;
  if exists (
    select 1 from public.floor_tables t
    join public.floor_tables sibling on sibling.venue_id = t.venue_id
      and sibling.merge_group_id = t.merge_group_id
    where t.venue_id = p_venue_id and t.id = any(p_table_ids)
      and not (sibling.id = any(p_table_ids))
  ) then
    raise exception 'select the entire merged table' using errcode = '22023';
  end if;

  if exists (
    select 1 from public.floor_table_assignments a
    where a.reservation_id = p_reservation_id and a.released_at is null and a.ends_at > now()
      and a.hold_type = 'seated'
  ) then
    raise exception 'reservation already assigned' using errcode = '23505';
  end if;
  -- Being seated at the tables it booked, with nobody else due there before it.
  v_own_turn := p_hold_type = 'seated' and v_held_ids @> p_table_ids and not exists (
    select 1 from public.floor_table_assignments a
    where a.table_id = any (p_table_ids) and a.released_at is null and a.ends_at > now()
      and a.reservation_id is distinct from p_reservation_id
      and a.starts_at < (
        select min(own.starts_at) from public.floor_table_assignments own
        where own.reservation_id = p_reservation_id and own.released_at is null
      )
  );
  -- This booking's open holds, on these tables or any other, are replaced by this assignment.
  if cardinality(v_held_ids) > 0 then
    perform app_hidden.release_floor_assignments(p_venue_id, v_held_ids, p_reservation_id);
  end if;

  -- Seating someone, or a hold that starts now or soon, needs a free table. A hold that starts
  -- at least c_later_hold_lead ahead may go on a table that is busy now (seated, dirty, or
  -- already holding another booking): the overlap trigger rejects any clash between the two
  -- holds' windows. The lead time stops a hold timed a second ahead from double-booking a table
  -- someone is sitting at. Out-of-service tables are never assignable.
  v_later_hold := p_hold_type <> 'seated' and p_starts_at > now() + c_later_hold_lead;
  select count(*)::integer, coalesce(sum(t.capacity), 0)::integer
    into v_table_count, v_total_capacity
  from public.floor_tables t
  where t.venue_id = p_venue_id and t.id = any(p_table_ids)
    and (t.is_reservable or p_hold_type = 'seated')
    and (
      t.status = 'available'
      or (v_later_hold and t.status <> 'out_of_service')
      -- Its own table, still shown as reserved because the next booking is near too.
      or (v_own_turn and t.status in ('reserved', 'held'))
    );
  if v_table_count <> cardinality(p_table_ids) then
    raise exception 'one or more selected tables are unavailable at this venue'
      using errcode = '22023';
  end if;
  if v_total_capacity < v_party_size then
    raise exception 'selected table capacity is below the reservation party size'
      using errcode = '23514';
  end if;

  -- A party seated late at the table it booked keeps it until the next booking, which was already
  -- allowed to follow it. At any other table the whole visit has to fit.
  if v_own_turn then
    select least(p_ends_at, min(a.starts_at)) into v_ends_at
    from public.floor_table_assignments a
    where a.table_id = any (p_table_ids) and a.released_at is null and a.starts_at > p_starts_at;
  end if;

  for v_table_id in select unnest(p_table_ids) loop
    insert into public.floor_table_assignments (
      table_id, reservation_id, hold_type, starts_at, ends_at
    ) values (
      v_table_id, p_reservation_id, p_hold_type, p_starts_at, v_ends_at
    );
  end loop;

  update public.floor_tables
  set status = case
        when p_hold_type = 'seated' then 'seated'
        -- A later booking leaves a free table free until its hold is near.
        when status = 'available' and not v_later_hold then 'reserved'
        else status
      end,
      seated_at = case when p_hold_type = 'seated' then p_starts_at else seated_at end,
      last_activity_at = now(),
      updated_at = now()
  where venue_id = p_venue_id and id = any(p_table_ids);
end;
$function$;

-- ---------------------------------------------------------------------------
-- Guests: erasing one no longer erases someone else who shares the phone number or email.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.erase_guest(p_guest_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_g public.guests;
  v_phone_shared boolean;
  v_email_shared boolean;
  v_reservations uuid[];
  v_leads uuid[];
  v_beos uuid[];
begin
  select * into v_g from public.guests where id = p_guest_id for update;
  if not found then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if auth.uid() is null or not app_hidden.has_venue_role(
    v_g.venue_id, array['venue_manager', 'organization_owner', 'organization_admin']::public.app_role[]
  ) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  -- Bookings and leads that are not linked to any guest are matched by phone or email. When another
  -- guest here uses the same one (a couple, an assistant), the name has to match as well.
  select coalesce(bool_or(nullif(trim(o.phone), '') = trim(v_g.phone)), false),
      coalesce(bool_or(nullif(lower(trim(o.email)), '') = lower(trim(v_g.email))), false)
    into v_phone_shared, v_email_shared
  from public.guests o
  where o.venue_id = v_g.venue_id and o.id <> v_g.id;
  select coalesce(array_agg(l.id), '{}') into v_leads
  from public.crm_leads l
  cross join lateral (select lower(trim(l.full_name)) = lower(trim(v_g.full_name)) as same_name) n
  where l.venue_id = v_g.venue_id
    and (
      l.guest_id = v_g.id
      or (
        l.guest_id is null
        and (
          (nullif(trim(l.phone), '') = trim(v_g.phone) and (not v_phone_shared or n.same_name))
          or (nullif(lower(trim(l.email)), '') = lower(trim(v_g.email)) and (not v_email_shared or n.same_name))
        )
      )
    );
  select coalesce(array_agg(r.id), '{}'),
      coalesce(array_agg(r.beo_id) filter (where r.beo_id is not null), '{}')
    into v_reservations, v_beos
  from public.reservations r
  left join public.crm_beos b on b.id = r.beo_id
  left join public.crm_leads l on l.id = b.lead_id
  cross join lateral (select lower(trim(r.guest_name)) = lower(trim(v_g.full_name)) as same_name) n
  where r.venue_id = v_g.venue_id
    and (
      r.guest_id = v_g.id
      or (
        r.guest_id is null
        and (
          -- Their event, whatever name and contact its booking carries.
          l.id = any (v_leads)
          or (
            -- An event booked for another guest stays theirs.
            l.guest_id is null
            and (
              (nullif(trim(r.guest_phone), '') = trim(v_g.phone) and (not v_phone_shared or n.same_name))
              or (nullif(lower(trim(r.guest_email)), '') = lower(trim(v_g.email)) and (not v_email_shared or n.same_name))
            )
          )
        )
      )
    );
  update public.reservations r
     set guest_name = 'Erased guest', guest_phone = null, guest_email = null,
         special_requests = null, notes = null
   where r.id = any (v_reservations);
  update public.crm_beos b
     set event_name = 'Erased event', special_requirements = null, internal_notes = null
   where b.venue_id = v_g.venue_id
     and (b.lead_id = any (v_leads) or b.id = any (v_beos));
  delete from public.crm_notes where lead_id = any (v_leads);
  delete from public.crm_activity_log where lead_id = any (v_leads);
  update public.crm_leads
     set full_name = 'Erased lead', email = null, phone = null, company = null,
         tags = '{}', marketing_opt_in = false, deleted_at = coalesce(deleted_at, now())
   where id = any (v_leads);
  delete from public.guest_household_links where from_guest_id = v_g.id or to_guest_id = v_g.id;
  -- POS integrations do not link checks to guests yet, so most checks only carry the name the
  -- POS sent. Linked checks are matched by id (never another guest's); unlinked ones fall back
  -- to the display-name match, erring toward scrubbing for an erasure request.
  perform app_hidden.open_privilege_gate('pos_retention');
  update public.pos_checks
     set guest_name = null, raw_payload = null, guest_id = null
   where venue_id = v_g.venue_id
     and (
       guest_id = v_g.id
       or (
         guest_id is null
         and nullif(trim(v_g.full_name), '') is not null
         and lower(trim(guest_name)) = lower(trim(v_g.full_name))
       )
     );
  perform app_hidden.close_privilege_gate('pos_retention');
  delete from public.guests where id = v_g.id;
  perform app_hidden.audit_event(
    v_g.organization_id, v_g.venue_id, 'guest.erase', 'guests', v_g.id,
    jsonb_build_object('leads_anonymized', coalesce(array_length(v_leads, 1), 0))
  );
end;
$function$;

-- ---------------------------------------------------------------------------
-- Sign-up: the confirmation link opened beside the sign-up page makes two tabs create the same
-- workspace at once. The second one now gets the first one's.
-- ---------------------------------------------------------------------------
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

  select o.id, v.id into v_org_id, v_venue_id
  from public.organizations o
  join public.venues v on v.organization_id = o.id and v.created_by = v_uid and v.name = v_venue_name
  where o.created_by = v_uid and o.name = v_org_name
    and o.created_at > now() - interval '10 minutes'
    and exists (
      select 1 from public.memberships m
      where m.user_id = v_uid and m.organization_id = o.id and m.role = 'organization_owner'
    )
  order by o.created_at
  limit 1;
  if v_org_id is not null then
    return query
      select o.id, o.name, o.created_at, v.id, v.name, v.created_at
      from public.organizations o
      join public.venues v on v.organization_id = o.id
      where o.id = v_org_id and v.id = v_venue_id;
    return;
  end if;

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

-- ---------------------------------------------------------------------------
-- Swaps: a manager's "Take shift" no longer replaces a teammate who already offered, and the list
-- updates by itself.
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

  if old.status = 'claimed' and new.status = 'claimed'
     and new.accepted_by is distinct from old.accepted_by then
    raise exception 'someone has already offered to take this shift' using errcode = '42501';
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

do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime')
    and not exists (
      select 1 from pg_publication_tables
      where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'shift_swaps'
    ) then
    alter publication supabase_realtime add table public.shift_swaps;
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- Inventory: finishing a count says which items stop it and what to do about each kind.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.inventory_save_count_impl(p_count uuid, p_values jsonb DEFAULT '[]'::jsonb, p_complete boolean DEFAULT false, p_cancel boolean DEFAULT false)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare c public.inventory_counts; v jsonb; q numeric; r record; v_units text; v_changed text;
begin
  select * into c from public.inventory_counts where id=p_count;
  perform app_hidden.inventory_assert_manager(c.venue_id);
  perform pg_advisory_xact_lock(hashtextextended(c.venue_id::text,0));
  select * into c from public.inventory_counts where id=p_count for update;
  if c.status='completed' and p_complete then return; end if;
  if c.status='cancelled' and p_cancel then return; end if;
  if c.status in ('completed','cancelled') then raise exception 'This count is already closed' using errcode='22023'; end if;
  if p_cancel then update public.inventory_counts set status='cancelled',completed_at=now(),completed_by=auth.uid() where id=c.id; return; end if;
  if jsonb_typeof(p_values)<>'array' then raise exception 'Invalid count values' using errcode='22023'; end if;
  for v in select value from jsonb_array_elements(p_values) loop
    q:=(v->>'quantity')::numeric;
    if q is not null and (q<0 or q::text in ('NaN','Infinity','-Infinity') or q<>round(q,4)) then raise exception 'Invalid counted quantity' using errcode='22023'; end if;
    update public.inventory_count_items set counted_quantity=q,counted_by=case when q is not null then auth.uid() end,counted_at=case when q is not null then now() end
    where id=(v->>'id')::uuid and count_id=c.id;
    if not found then raise exception 'Count row does not belong to this count' using errcode='22023'; end if;
  end loop;
  if not p_complete then update public.inventory_counts set status='in_progress' where id=c.id; return; end if;
  if not exists(select 1 from public.inventory_count_items where count_id=c.id and counted_quantity is not null)
    or (c.count_type='full' and exists(select 1 from public.inventory_count_items where count_id=c.id and counted_quantity is null))
  then raise exception 'Count every location for a full count, or use a partial count' using errcode='22023'; end if;
  -- Lock snapshot rows and their stock before checking versions; no partial application can
  -- slip through an unrelated stock deletion or a legacy quantity edit.
  perform 1 from public.inventory_stock s join public.inventory_count_items ci on ci.stock_id=s.id
    where ci.count_id=c.id and ci.counted_quantity is not null order by s.id for update of s;

  -- Stock edited during the count to what was then counted is not a conflict: there is nothing to
  -- overwrite. Take the edited stock as this row's starting point, so it shows no variance twice.
  update public.inventory_count_items ci set previous_quantity=s.quantity,stock_version=s.version
    from public.inventory_stock s join public.inventory_items i on i.id=s.inventory_item_id
    where ci.stock_id=s.id and ci.count_id=c.id and ci.stock_version<>s.version and ci.counted_quantity=s.quantity
      and ci.count_unit=case when i.count_unit='Custom' then i.custom_count_unit else i.count_unit end
      and ci.size_label is not distinct from case when i.size_amount is not null then i.size_amount::text||' '||i.size_unit end;
  -- Name what is left, so one changed item does not mean counting everything again.
  select string_agg(ci.item_name,', ' order by ci.item_name) filter (where d.redefined),
    string_agg(format('%s (counted %s, stock now %s)',ci.item_name,trim_scale(ci.counted_quantity),coalesce(trim_scale(s.quantity)::text,'unknown')),', ' order by ci.item_name) filter (where not d.redefined)
    into v_units,v_changed
    from public.inventory_count_items ci join public.inventory_stock s on s.id=ci.stock_id join public.inventory_items i on i.id=s.inventory_item_id
    cross join lateral (select ci.count_unit is distinct from case when i.count_unit='Custom' then i.custom_count_unit else i.count_unit end
      or ci.size_label is distinct from case when i.size_amount is not null then i.size_amount::text||' '||i.size_unit end as redefined) d
    where ci.count_id=c.id and ci.counted_quantity is not null and ci.stock_version<>s.version;
  if v_units is not null then raise exception 'The unit or size changed after this count started: %. Change it back to finish this count. An item''s stock has to be 0 before its unit or size can change.',left(v_units,400) using errcode='22023'; end if;
  if v_changed is not null then raise exception 'Stock changed after this count started: %. Check the shelf. If the count is right, open the item and count it there first. If the stock is right, change the count. Then finish.',left(v_changed,400) using errcode='22023'; end if;
  select string_agg(ci.item_name,', ' order by ci.item_name) into v_changed
    from public.inventory_count_items ci left join public.inventory_stock s on s.id=ci.stock_id
    left join public.inventory_items i on i.id=s.inventory_item_id left join public.inventory_areas a on a.id=s.area_id
    left join public.inventory_sub_areas sa on sa.id=s.sub_area_id
    where ci.count_id=c.id and ci.counted_quantity is not null
      and not coalesce(i.is_active and a.is_active and coalesce(sa.is_active,true),false);
  if v_changed is not null then raise exception 'These items or their locations were made inactive during the count: %. Make them active again to finish.',left(v_changed,400) using errcode='22023'; end if;
  for r in select ci.*,s.quantity as live_quantity,s.version as live_version,i.is_active as item_active,a.is_active as area_active,
    coalesce(sa.is_active,true) as sub_active
    from public.inventory_count_items ci left join public.inventory_stock s on s.id=ci.stock_id
    left join public.inventory_items i on i.id=s.inventory_item_id left join public.inventory_areas a on a.id=s.area_id
    left join public.inventory_sub_areas sa on sa.id=s.sub_area_id
    where ci.count_id=c.id and ci.counted_quantity is not null order by ci.stock_id loop
    if r.stock_id is null or not coalesce(r.item_active and r.area_active and r.sub_active,false) then raise exception 'An item or location was removed or made inactive; cancel and start a new count' using errcode='22023'; end if;
    if r.live_version<>r.stock_version then raise exception 'Stock changed after this count started; cancel and recount to avoid overwriting it' using errcode='22023'; end if;
    update public.inventory_stock set quantity=r.counted_quantity where id=r.stock_id;
    perform app_hidden.inventory_write_history(r.stock_id,'COUNT',r.previous_quantity,r.counted_quantity,'Physical count',c.notes,c.id,'count');
    -- Count valuation must use its start-time cost snapshot, even if the master cost changed.
    update public.inventory_history set unit_cost_snapshot=r.unit_cost_snapshot where reference_id=c.id and stock_id=r.stock_id and action_type='COUNT';
  end loop;
  update public.inventory_counts set status='completed',completed_at=now(),completed_by=auth.uid() where id=c.id;
end $function$;
