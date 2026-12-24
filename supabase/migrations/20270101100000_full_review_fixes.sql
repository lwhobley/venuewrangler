-- Fixes from the full review of 2026-12-24. Functions are the current definitions with only the
-- changes described here.

-- ---------------------------------------------------------------------------
-- Team: removing a co-owner or organization admin ends every role they hold in the organization.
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

  -- Someone removed at organization level (a co-owner or admin) may also hold a venue role from
  -- before. Leaving the organization ends those too.
  delete from public.memberships m
  where m.id = v_m.id
     or (v_m.venue_id is null and m.user_id = v_m.user_id and m.organization_id = v_m.organization_id);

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
-- Audit: a pay, PTO or sick-hour change says whose it was, is visible to the organization's owners,
-- and is recorded when it is first entered too.
-- ---------------------------------------------------------------------------
create function app_hidden.audit_hr_pay_change()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_old jsonb := case when tg_op = 'INSERT' then '{"pto_hours": 0, "sick_hours": 0}'::jsonb else to_jsonb(old) end;
  v_new jsonb := to_jsonb(new);
  v_changes jsonb := '{}'::jsonb;
  v_key text;
begin
  if app_hidden.account_deletion_in_progress() then
    return new;
  end if;
  foreach v_key in array array['hourly_rate_cents', 'pto_hours', 'sick_hours'] loop
    if (v_old ->> v_key)::numeric is distinct from (v_new ->> v_key)::numeric then
      v_changes := v_changes || jsonb_build_object(v_key,
        jsonb_build_object('old', v_old -> v_key, 'new', v_new -> v_key));
    end if;
  end loop;
  if v_changes <> '{}'::jsonb then
    -- The person goes in metadata, where account deletion already removes it.
    perform app_hidden.audit_event(
      (select v.organization_id from public.venues v where v.id = new.venue_id), new.venue_id,
      'hr_profile.' || lower(tg_op), 'employee_hr_profiles', null,
      v_changes || jsonb_build_object('user_id', new.user_id)
    );
  end if;
  return new;
end;
$$;
revoke all on function app_hidden.audit_hr_pay_change() from public, anon, authenticated;
drop trigger audit_hr_pay_change on public.employee_hr_profiles;
create trigger audit_hr_pay_change after insert or update on public.employee_hr_profiles
  for each row execute function app_hidden.audit_hr_pay_change();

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
      -- Kept with the wage record the venue must hold, and needed to pay the last wages.
      (select w.legal_name from public.retained_wage_profiles w
       where w.venue_id = p_venue_id and w.anonymized_user_label = t.anonymized_user_label
         and nullif(trim(w.legal_name), '') is not null
       order by w.retained_at desc limit 1),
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
-- Events: a completed event no longer holds the rest of its four hours.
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
        -- Marked complete: the party has left, so the rest of its time is free again.
        and not exists (
          select 1 from public.reservations done
          where done.beo_id = b.id and done.status = 'completed' and done.reservation_time = b.event_date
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
        and held.status not in ('cancelled', 'no_show', 'completed')
        and b.status in ('confirmed', 'amended')
        and new.beo_id is distinct from b.id
        and new.reservation_time < held.reservation_time + make_interval(mins => held.duration_minutes)
        and new.reservation_time + make_interval(mins => new.duration_minutes) > held.reservation_time
    )
  ) then
    raise exception 'reservation_hold_conflict: the requested time overlaps a confirmed event'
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
    if exists (
      select 1 from public.reservations r
      where r.venue_id = new.venue_id
        and r.status not in ('cancelled', 'no_show', 'completed')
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
        where beo_id = new.id;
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
  if p_hold_type = 'seated' and v_held_ids @> p_table_ids then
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

CREATE OR REPLACE FUNCTION public.move_seated_reservation(p_venue_id uuid, p_table_ids uuid[], p_reservation_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_res public.reservations;
  v_table_id uuid;
  v_current_ids uuid[];
  v_table_count integer;
  v_total_capacity integer;
  v_ends_at timestamptz;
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

  select * into v_res from public.reservations r
  where r.id = p_reservation_id and r.venue_id = p_venue_id for update;
  if not found then
    raise exception 'reservation does not belong to this venue' using errcode = '23503';
  end if;
  if v_res.status in ('cancelled', 'no_show', 'completed') then
    raise exception 'cannot assign tables to a closed reservation' using errcode = '23514';
  end if;
  if v_res.status <> 'seated' then
    raise exception 'only a seated party can be moved' using errcode = '22023';
  end if;

  -- Same lock order as assign_tables_to_reservation: reservation row, then tables by id.
  select coalesce(array_agg(distinct a.table_id), '{}'::uuid[]) into v_current_ids
  from public.floor_table_assignments a
  where a.reservation_id = p_reservation_id and a.venue_id = p_venue_id and a.released_at is null;
  v_current_ids := app_hidden.floor_group_ids(p_venue_id, v_current_ids);
  for v_table_id in select distinct t.id from unnest(p_table_ids || v_current_ids) as t(id) order by 1 loop
    perform pg_advisory_xact_lock(hashtext('floor-table:' || p_venue_id::text || ':' || v_table_id::text));
  end loop;
  perform 1 from public.floor_tables t
    where t.venue_id = p_venue_id and t.id = any (p_table_ids) order by t.id for update;
  if exists (
    select 1 from public.floor_tables t
    join public.floor_tables sibling on sibling.venue_id = t.venue_id
      and sibling.merge_group_id = t.merge_group_id
    where t.venue_id = p_venue_id and t.id = any (p_table_ids)
      and not (sibling.id = any (p_table_ids))
  ) then
    raise exception 'select the entire merged table' using errcode = '22023';
  end if;

  -- Already sitting at exactly these tables (a double tap).
  if v_current_ids @> p_table_ids and p_table_ids @> v_current_ids and not exists (
    select 1 from public.floor_tables t
    where t.venue_id = p_venue_id and t.id = any (p_table_ids) and t.status <> 'seated'
  ) then
    raise exception 'reservation already assigned' using errcode = '23505';
  end if;

  if cardinality(v_current_ids) > 0 then
    perform app_hidden.release_floor_assignments(p_venue_id, v_current_ids, p_reservation_id);
  end if;

  select count(*)::integer, coalesce(sum(t.capacity), 0)::integer
    into v_table_count, v_total_capacity
  from public.floor_tables t
  where t.venue_id = p_venue_id and t.id = any (p_table_ids) and t.status = 'available';
  if v_table_count <> cardinality(p_table_ids) then
    raise exception 'one or more selected tables are unavailable at this venue'
      using errcode = '22023';
  end if;
  if v_total_capacity < v_res.party_size then
    raise exception 'selected table capacity is below the reservation party size'
      using errcode = '23514';
  end if;

  -- What is left of the visit, not a whole new one. At a table it already held, the party stays
  -- until the next booking, as in assign_tables_to_reservation.
  v_ends_at := greatest(
    coalesce(v_res.seated_at, now()) + make_interval(mins => v_res.duration_minutes),
    now() + interval '30 minutes'
  );
  if v_current_ids @> p_table_ids then
    select least(v_ends_at, min(a.starts_at)) into v_ends_at
    from public.floor_table_assignments a
    where a.table_id = any (p_table_ids) and a.released_at is null and a.starts_at > now();
  end if;

  insert into public.floor_table_assignments (table_id, reservation_id, hold_type, starts_at, ends_at)
  select t.id, p_reservation_id, 'seated', now(), v_ends_at
  from unnest(p_table_ids) as t(id);

  update public.floor_tables
     set status = 'seated', seated_at = now(), last_activity_at = now(), updated_at = now()
   where venue_id = p_venue_id and id = any (p_table_ids);
end;
$function$;

-- Seated by mistake and put back to confirmed: its tables go back to being held, as when a booking
-- is rescheduled, or are freed if its time is over.
create trigger unseat_reservation_holds
  after update of status on public.reservations
  for each row when (old.status = 'seated' and new.status in ('pending', 'confirmed'))
  execute function app_hidden.reschedule_reservation_holds();

-- ---------------------------------------------------------------------------
-- Contracts: an unsent draft follows its event order. Once sent or signed, the terms are what the
-- client saw.
-- ---------------------------------------------------------------------------
create function app_hidden.refresh_draft_contract()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if app_hidden.account_deletion_in_progress() then
    return new;
  end if;
  update public.crm_contracts c
  set lead_id = new.lead_id, event_name = new.event_name, event_date = new.event_date,
      guest_count = new.guest_count, venue_space = new.venue_space,
      fb_minimum_cents = new.fb_minimum_cents
  where c.beo_id = new.id and c.status = 'draft' and c.client_signature_date is null;
  return new;
end;
$$;
revoke all on function app_hidden.refresh_draft_contract() from public, anon, authenticated;
create trigger refresh_draft_contract
  after update of lead_id, event_name, event_date, guest_count, venue_space, fb_minimum_cents
  on public.crm_beos for each row execute function app_hidden.refresh_draft_contract();

CREATE OR REPLACE FUNCTION public.convert_beo_to_contract(p_beo_id uuid)
 RETURNS TABLE(contract_id uuid, already_existed boolean)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_venue_id uuid;
  v_beo public.crm_beos%rowtype;
  v_existing_id uuid;
  v_new_id uuid;
begin
  select b.venue_id into v_venue_id from public.crm_beos b where b.id = p_beo_id;

  if v_venue_id is null or not app_hidden.has_venue_role(
    v_venue_id,
    array['venue_manager', 'organization_owner', 'organization_admin']::public.app_role[]
  ) then
    raise exception 'forbidden: insufficient venue permissions' using errcode = '42501';
  end if;

  select * into v_beo from public.crm_beos b where b.id = p_beo_id for update;
  if not found then
    raise exception 'forbidden: insufficient venue permissions' using errcode = '42501';
  end if;

  select c.id into v_existing_id
  from public.crm_contracts c
  where c.beo_id = p_beo_id and c.status <> 'cancelled'
  order by c.created_at
  limit 1;
  if v_existing_id is not null then
    return query select v_existing_id, true;
    return;
  end if;

  if v_beo.status = 'cancelled' then
    raise exception 'This event was cancelled. Confirm its event order again first.'
      using errcode = '22023';
  end if;

  insert into public.crm_contracts (
    venue_id, lead_id, beo_id, contract_number, event_name, event_date, guest_count,
    venue_space, fb_minimum_cents, payment_schedule, status
  ) values (
    v_beo.venue_id, v_beo.lead_id, p_beo_id, null, v_beo.event_name, v_beo.event_date,
    v_beo.guest_count, v_beo.venue_space, v_beo.fb_minimum_cents, '[]'::jsonb, 'draft'
  ) returning id into v_new_id;

  return query select v_new_id, false;
end;
$function$;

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
  if v_units is not null then raise exception 'The unit or size changed after this count started: %. Change it back to finish this count.',left(v_units,400) using errcode='22023'; end if;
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
