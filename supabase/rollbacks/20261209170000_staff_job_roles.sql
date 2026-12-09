-- Back to a single job title. Restores the previous swap notifications (role matched by
-- shift history only) before dropping the helpers they now call, then the column.
create or replace function app_hidden.notify_shift_swap()
returns trigger
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_shift public.shifts%rowtype;
  v_tz text;
  v_when text;
  v_role text;
  v_requester text;
  v_taker text;
  v_worked boolean;
  v_data jsonb;
begin
  select * into v_shift from public.shifts where id = new.shift_id;
  if v_shift.id is null then
    return new;
  end if;
  select timezone into v_tz from public.venues where id = new.venue_id;
  if v_tz is null or not exists (select 1 from pg_timezone_names where name = v_tz) then
    v_tz := 'UTC';
  end if;
  v_when := to_char(v_shift.start_time at time zone v_tz, 'Dy Mon DD, HH12:MI AM')
    || case when v_tz = 'UTC' then ' UTC' else '' end;
  v_role := nullif(btrim(v_shift.role_label), '');
  select coalesce(nullif(btrim(p.display_name), ''), 'A teammate') into v_requester
    from public.profiles p where p.id = new.requested_by;
  v_requester := coalesce(v_requester, 'A teammate');
  if new.accepted_by is not null then
    select coalesce(nullif(btrim(p.display_name), ''), 'A teammate') into v_taker
      from public.profiles p where p.id = new.accepted_by;
  end if;
  v_taker := coalesce(v_taker, 'A teammate');
  v_data := jsonb_build_object('origin', 'db', 'shift_swap_id', new.id, 'shift_id', new.shift_id);

  if tg_op = 'INSERT' then
    if new.offered_to is not null then
      insert into public.notification_events
        (organization_id, venue_id, target_user_id, audience, kind, title, body, data)
      values (new.organization_id, new.venue_id, new.offered_to, 'user', 'shift_swap',
        'Shift offered to you',
        v_requester || ' offered you their ' || coalesce(v_role, 'shift') || ' shift on ' || v_when || '.',
        v_data);
      return new;
    end if;

    if v_role is not null then
      -- Teammates at this venue who have worked this role before.
      insert into public.notification_events
        (organization_id, venue_id, target_user_id, audience, kind, title, body, data)
      select new.organization_id, new.venue_id, t.user_id, 'user', 'shift_swap',
        'Shift up for grabs',
        v_requester || ' wants to give away their ' || v_role || ' shift on ' || v_when
          || '. Open Schedule to take it.',
        v_data
      from (
        select distinct m.user_id
        from public.memberships m
        where m.organization_id = new.organization_id
          and (m.venue_id = new.venue_id or m.venue_id is null)
          and m.user_id <> new.requested_by
          and exists (
            select 1 from public.shifts s
            where s.venue_id = new.venue_id and s.staff_id = m.user_id
              and lower(btrim(s.role_label)) = lower(v_role)
          )
      ) t;
      if found then
        return new;
      end if;
    end if;

    insert into public.notification_events
      (organization_id, venue_id, target_user_id, audience, kind, title, body, data)
    values (new.organization_id, new.venue_id, null, 'venue_staff', 'shift_swap',
      'Shift up for grabs',
      v_requester || ' wants to give away their ' || coalesce(v_role || ' ', '') || 'shift on '
        || v_when || '. Open Schedule to take it.',
      v_data);
    return new;
  end if;

  -- UPDATE: only status changes notify.
  if new.status is not distinct from old.status then
    return new;
  end if;

  if new.status = 'claimed' then
    v_worked := v_role is null or exists (
      select 1 from public.shifts s
      where s.venue_id = new.venue_id and s.staff_id = new.accepted_by and s.id <> v_shift.id
        and lower(btrim(s.role_label)) = lower(v_role)
    );
    insert into public.notification_events
      (organization_id, venue_id, target_user_id, audience, kind, title, body, data)
    values
      (new.organization_id, new.venue_id, null, 'venue_managers', 'shift_swap',
        'Shift swap needs approval',
        v_taker || ' wants to take ' || v_requester || '''s ' || coalesce(v_role || ' ', '')
          || 'shift on ' || v_when || '.'
          || case when v_worked then '' else ' ' || v_taker || ' hasn''t worked a ' || v_role
               || ' shift here before.' end,
        v_data || jsonb_build_object('taker_worked_role', v_worked)),
      (new.organization_id, new.venue_id, new.requested_by, 'user', 'shift_swap',
        'Someone offered to take your shift',
        v_taker || ' offered to take your ' || coalesce(v_role || ' ', '') || 'shift on ' || v_when
          || '. It stays yours until a manager approves.',
        v_data);
  elsif new.status = 'accepted' then
    insert into public.notification_events
      (organization_id, venue_id, target_user_id, audience, kind, title, body, data)
    values (new.organization_id, new.venue_id, new.requested_by, 'user', 'shift_swap',
      'Shift swap approved',
      v_taker || ' now has your ' || coalesce(v_role || ' ', '') || 'shift on ' || v_when || '.',
      v_data);
  elsif new.status = 'pending' and old.status = 'claimed' then
    if auth.uid() is not distinct from old.accepted_by then
      insert into public.notification_events
        (organization_id, venue_id, target_user_id, audience, kind, title, body, data)
      select new.organization_id, new.venue_id, new.requested_by, 'user', 'shift_swap',
        'Swap open again',
        coalesce(nullif(btrim(p.display_name), ''), 'A teammate') || ' no longer wants your '
          || coalesce(v_role || ' ', '') || 'shift on ' || v_when || '. It''s open to others again.',
        v_data
      from (select 1) x left join public.profiles p on p.id = old.accepted_by;
    else
      insert into public.notification_events
        (organization_id, venue_id, target_user_id, audience, kind, title, body, data)
      select new.organization_id, new.venue_id, old.accepted_by, 'user', 'shift_swap',
        'Shift swap not approved',
        'A manager didn''t approve you taking ' || v_requester || '''s '
          || coalesce(v_role || ' ', '') || 'shift on ' || v_when || '.',
        v_data;
    end if;
  elsif new.status = 'declined' then
    insert into public.notification_events
      (organization_id, venue_id, target_user_id, audience, kind, title, body, data)
    values (new.organization_id, new.venue_id, new.requested_by, 'user', 'shift_swap',
      'Shift swap declined',
      'Your swap for your ' || coalesce(v_role || ' ', '') || 'shift on ' || v_when
        || ' was declined. The shift is still yours.',
      v_data);
  elsif new.status = 'cancelled' and old.status = 'claimed'
        and old.accepted_by is not null then
    insert into public.notification_events
      (organization_id, venue_id, target_user_id, audience, kind, title, body, data)
    values (new.organization_id, new.venue_id, old.accepted_by, 'user', 'shift_swap',
      'Shift swap cancelled',
      'The swap for ' || v_requester || '''s ' || coalesce(v_role || ' ', '') || 'shift on '
        || v_when || ' was cancelled.',
      v_data);
  end if;

  return new;
end;
$function$;

drop trigger if exists notify_shift_swap on public.shift_swaps;
create trigger notify_shift_swap
  after insert or update on public.shift_swaps
  for each row execute function app_hidden.notify_shift_swap();

drop function if exists public.venue_job_roles(uuid);
drop function if exists app_hidden.covers_job_role(uuid, uuid, text, uuid);

create or replace function app_hidden.guard_employee_hr_profile()
returns trigger
language plpgsql
security definer
set search_path to ''
as $function$
declare
  employment_fields text[] := array['employee_number','job_title','department','hire_date',
    'employment_type','employment_status','hourly_rate_cents','certifications','pto_hours','sick_hours'];
  k text;
  defaults jsonb := '{"certifications": [], "pto_hours": 0, "sick_hours": 0}'::jsonb;
begin
  if tg_op = 'UPDATE' and (new.user_id is distinct from old.user_id or new.venue_id is distinct from old.venue_id) then
    raise exception 'Profile ownership is immutable' using errcode = '42501';
  end if;
  if not app_hidden.can_manage_staff_profile(new.venue_id, new.user_id) then
    foreach k in array employment_fields loop
      if tg_op = 'INSERT' then
        if (to_jsonb(new)->k) is distinct from coalesce(defaults->k, 'null'::jsonb) then
          raise exception 'Only an authorized manager can set employment details' using errcode = '42501';
        end if;
      elsif (to_jsonb(new)->k) is distinct from (to_jsonb(old)->k) then
        raise exception 'Only an authorized manager can change employment details' using errcode = '42501';
      end if;
    end loop;
  end if;
  new.updated_at := now();
  return new;
end;
$function$;

alter table public.employee_hr_profiles drop constraint if exists employee_hr_profiles_job_roles_check;
alter table public.employee_hr_profiles drop column if exists job_roles;
