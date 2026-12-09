-- Back to immediate teammate-accepted swaps with no notifications. Swaps waiting for a
-- manager are reopened (claimed -> pending) so the old status check can be restored.
drop trigger if exists notify_shift_swap on public.shift_swaps;
drop function if exists app_hidden.notify_shift_swap();
drop trigger if exists guard_swap_taker_overlap on public.shift_swaps;
drop function if exists app_hidden.guard_swap_taker_overlap();

alter table public.shift_swaps disable trigger enforce_shift_swap_update;
update public.shift_swaps set status = 'pending', accepted_by = null where status = 'claimed';
alter table public.shift_swaps enable trigger enforce_shift_swap_update;

alter table public.shift_swaps drop constraint if exists shift_swaps_status_check;
alter table public.shift_swaps add constraint shift_swaps_status_check
  check (status in ('pending', 'accepted', 'declined', 'cancelled'));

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
    where shift_id = new.shift_id and status = 'pending') then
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
begin
  if app_hidden.account_deletion_in_progress() then
    return new;
  end if;
  if new.organization_id is distinct from old.organization_id
    or new.venue_id is distinct from old.venue_id
    or new.shift_id is distinct from old.shift_id
    or new.requested_by is distinct from old.requested_by
    or new.offered_to is distinct from old.offered_to
    or new.created_at is distinct from old.created_at
  then
    raise exception 'only a swap request''s status and accepted_by may change' using errcode = '42501';
  end if;
  if old.status <> 'pending' then
    raise exception 'this swap request is no longer pending' using errcode = '42501';
  end if;
  if new.status = 'accepted' and new.accepted_by is null then
    raise exception 'an accepted swap must record who accepted it' using errcode = '23514';
  end if;
  if new.status in ('declined', 'cancelled', 'pending')
     and new.accepted_by is distinct from old.accepted_by then
    raise exception 'accepted_by is set only when a swap is accepted' using errcode = '42501';
  end if;
  if app_hidden.has_venue_role(
    new.venue_id,
    array['venue_manager', 'organization_owner', 'organization_admin']::public.app_role[]
  ) then
    return new;
  end if;
  if auth.uid() = old.requested_by then
    if new.status <> 'cancelled' then
      raise exception 'the requester may only cancel their own swap request' using errcode = '42501';
    end if;
  elsif new.status = 'declined' then
    if old.offered_to is null or old.offered_to <> auth.uid() then
      raise exception 'only the person this swap was offered to may decline it' using errcode = '42501';
    end if;
  else
    if new.status <> 'accepted' or new.accepted_by is distinct from auth.uid() then
      raise exception 'you may only accept this swap request as yourself' using errcode = '42501';
    end if;
    if old.offered_to is not null and old.offered_to <> auth.uid() then
      raise exception 'this swap request was offered to someone else' using errcode = '42501';
    end if;
  end if;
  return new;
end;
$function$;
