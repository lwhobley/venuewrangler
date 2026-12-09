-- Shift swaps now need a manager's approval, and everyone involved is notified.
--
-- Flow:
--   pending  -> claimed   a teammate offers to take the shift (accepted_by = themselves)
--   claimed  -> accepted  a manager approves; the existing apply_accepted_shift_swap trigger
--                         then moves the shift to accepted_by
--   claimed  -> pending   a manager rejects the claim, or the claimer withdraws; the swap is
--                         open to others again
--   pending/claimed -> cancelled  the requester (or a manager) withdraws the swap
--   pending  -> declined  the person a swap was offered to turns it down (or a manager)
-- Managers may also approve straight from pending by naming who takes the shift.
--
-- Notifications (kind 'shift_swap', opens the Schedule):
--   new swap          teammates who have worked that role here (all venue staff if the shift
--                     has no role or nobody has); or just the person it was offered to
--   claimed           the venue's managers ("needs approval", with a warning when the
--                     claimer has never worked that role here) and the requester
--   approved          the requester (the new assignee already gets "New shift scheduled")
--   rejected/withdrawn, declined, cancelled  the other person involved

alter table public.shift_swaps drop constraint if exists shift_swaps_status_check;
alter table public.shift_swaps add constraint shift_swaps_status_check
  check (status in ('pending', 'claimed', 'accepted', 'declined', 'cancelled'));

-- One open swap per shift: a claimed swap is still open.
create or replace function app_hidden.guard_duplicate_pending_swap()
returns trigger
language plpgsql
security definer
set search_path to ''
as $function$
begin
  if auth.uid() is null or auth.uid() is distinct from
     (select staff_id from public.shifts where id = new.shift_id) then
    return new;
  end if;
  perform pg_advisory_xact_lock(hashtextextended('swap:' || new.shift_id::text, 0));
  if exists (select 1 from public.shift_swaps
    where shift_id = new.shift_id and status in ('pending', 'claimed')) then
    raise exception 'a pending swap already exists for this shift'
      using errcode = '23505';
  end if;
  return new;
end;
$function$;

create or replace function app_hidden.enforce_shift_swap_update()
returns trigger
language plpgsql
security definer
set search_path to ''
as $function$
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

-- Refuse a claim (or an approval) when the person taking the shift is already working then,
-- so a manager is never asked to approve something the schedule would reject.
create or replace function app_hidden.guard_swap_taker_overlap()
returns trigger
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_shift public.shifts%rowtype;
begin
  if new.status not in ('claimed', 'accepted') or new.accepted_by is null
     or (new.status = old.status and new.accepted_by is not distinct from old.accepted_by) then
    return new;
  end if;
  select * into v_shift from public.shifts where id = new.shift_id;
  if exists (
    select 1 from public.shifts s
    where s.venue_id = v_shift.venue_id and s.id <> v_shift.id
      and s.staff_id = new.accepted_by and s.status = 'scheduled'
      and s.start_time < v_shift.end_time and s.end_time > v_shift.start_time
  ) then
    raise exception 'This person already has an overlapping shift' using errcode = '23P01';
  end if;
  return new;
end;
$function$;

drop trigger if exists guard_swap_taker_overlap on public.shift_swaps;
create trigger guard_swap_taker_overlap
  before update on public.shift_swaps
  for each row execute function app_hidden.guard_swap_taker_overlap();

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
