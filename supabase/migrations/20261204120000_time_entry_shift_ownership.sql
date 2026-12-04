-- A punch may only be attached to the puncher's own shift. Previously the insert trigger
-- checked only that the shift was at the same venue, so a staff member could clock in against
-- a coworker's shift (via the direct insert or the attested record_attested_punch path, which
-- both insert through this trigger). Managers recording a punch for someone keep the existing
-- venue-only rule. Everything else is unchanged from the previous definition.
create or replace function app_hidden.prepare_time_entry_insert()
returns trigger
language plpgsql
security definer
set search_path to ''
as $function$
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
