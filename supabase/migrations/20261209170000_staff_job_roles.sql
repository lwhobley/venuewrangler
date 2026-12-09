-- Staff can hold several job roles (e.g. Server and Bartender).
--
-- employee_hr_profiles.job_roles: the roles a person works at a venue. Managers set it, like
-- the other employment fields; job_title stays as the free-text headline.
-- venue_job_roles(venue): who holds which roles, readable by any member of the venue (role
-- names only; the rest of the HR profile stays manager-only). The Schedule uses it.
-- Shift swaps: "Shift up for grabs" now reaches teammates who hold the shift's role or have
-- worked it, and the managers' new-to-role warning only fires when the person taking the
-- shift does neither.

alter table public.employee_hr_profiles
  add column if not exists job_roles text[] not null default '{}';

alter table public.employee_hr_profiles drop constraint if exists employee_hr_profiles_job_roles_check;
alter table public.employee_hr_profiles add constraint employee_hr_profiles_job_roles_check
  check (cardinality(job_roles) <= 10 and char_length(array_to_string(job_roles, '')) <= 600);

-- job_roles is an employment field: only an authorized manager may set or change it.
create or replace function app_hidden.guard_employee_hr_profile()
returns trigger
language plpgsql
security definer
set search_path to ''
as $function$
declare
  employment_fields text[] := array['employee_number','job_title','job_roles','department','hire_date',
    'employment_type','employment_status','hourly_rate_cents','certifications','pto_hours','sick_hours'];
  k text;
  defaults jsonb := '{"certifications": [], "job_roles": [], "pto_hours": 0, "sick_hours": 0}'::jsonb;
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

-- Whether p_user holds p_role at the venue, or has worked a shift in it (other than
-- p_except_shift). Case- and space-insensitive.
create or replace function app_hidden.covers_job_role(
  p_venue uuid, p_user uuid, p_role text, p_except_shift uuid
)
returns boolean
language sql
stable
security definer
set search_path to ''
as $$
  select exists (
    select 1 from public.employee_hr_profiles h, unnest(h.job_roles) r
    where h.venue_id = p_venue and h.user_id = p_user
      and lower(btrim(r)) = lower(btrim(p_role))
  ) or exists (
    select 1 from public.shifts s
    where s.venue_id = p_venue and s.staff_id = p_user
      and (p_except_shift is null or s.id <> p_except_shift)
      and lower(btrim(s.role_label)) = lower(btrim(p_role))
  );
$$;

revoke all on function app_hidden.covers_job_role(uuid, uuid, text, uuid) from public, anon, authenticated;

create or replace function public.venue_job_roles(p_venue_id uuid)
returns table (user_id uuid, job_roles text[])
language plpgsql
stable
security definer
set search_path to ''
as $$
begin
  if not app_hidden.is_venue_member(p_venue_id) then
    raise exception 'not a member of this venue' using errcode = '42501';
  end if;
  return query
    select h.user_id, h.job_roles
    from public.employee_hr_profiles h
    where h.venue_id = p_venue_id and cardinality(h.job_roles) > 0;
end;
$$;

revoke all on function public.venue_job_roles(uuid) from public, anon;
grant execute on function public.venue_job_roles(uuid) to authenticated;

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
      -- Teammates at this venue who hold this job role or have worked it before.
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
          and app_hidden.covers_job_role(new.venue_id, m.user_id, v_role, null)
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
    v_worked := v_role is null
      or app_hidden.covers_job_role(new.venue_id, new.accepted_by, v_role, v_shift.id);
    insert into public.notification_events
      (organization_id, venue_id, target_user_id, audience, kind, title, body, data)
    values
      (new.organization_id, new.venue_id, null, 'venue_managers', 'shift_swap',
        'Shift swap needs approval',
        v_taker || ' wants to take ' || v_requester || '''s ' || coalesce(v_role || ' ', '')
          || 'shift on ' || v_when || '.'
          || case when v_worked then '' else ' ' || v_taker || ' isn''t listed as a ' || v_role
               || ' and hasn''t worked one here before.' end,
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
