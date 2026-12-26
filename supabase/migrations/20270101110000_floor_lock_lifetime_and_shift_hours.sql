-- Supersede the session locks in 20270101100000 for existing databases.
create or replace function app_hidden.promote_due_floor_holds(p_table_id uuid default null)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_hold record;
  v_ids uuid[];
  v_only uuid[];
  v_table uuid;
  v_lock_key integer;
  v_rows integer;
  v_total integer := 0;
begin
  if p_table_id is not null then
    select app_hidden.floor_group_ids(t.venue_id, array[t.id]) into v_only
    from public.floor_tables t where t.id = p_table_id;
    if v_only is null then
      return 0;
    end if;
  end if;

  for v_hold in
    select distinct a.table_id, a.venue_id
    from public.floor_table_assignments a
    join public.floor_tables t on t.id = a.table_id
    where a.released_at is null and a.ends_at > now()
      and a.starts_at <= now() + interval '30 minutes'
      -- Only tables with something to change are locked.
      and (t.status = 'available' or exists (
        select 1 from public.floor_tables member
        where member.venue_id = t.venue_id and member.merge_group_id = t.merge_group_id
          and member.status = 'available'
      ))
      and (v_only is null or a.table_id = any (v_only))
    order by a.table_id
  loop
    v_ids := app_hidden.floor_group_ids(v_hold.venue_id, array[v_hold.table_id]);
    -- The exception block is a subtransaction. Roll back this group's
    -- partial acquisition on contention. Successful locks last through
    -- commit and PostgreSQL releases them even on timeout or cancellation.
    begin
      for v_table in
        select m.id from unnest(v_ids) as m(id) order by m.id
      loop
        v_lock_key := hashtext('floor-table:' || v_hold.venue_id::text || ':' || v_table::text);
        if not pg_try_advisory_xact_lock(v_lock_key) then
          raise exception 'floor group busy' using errcode = 'VW001';
        end if;
      end loop;
    exception when sqlstate 'VW001' then
      continue;
    end;

    -- A booking due on one member reserves the whole joined table.
    update public.floor_tables t
    set status = 'reserved', last_activity_at = now(), updated_at = now()
    where t.venue_id = v_hold.venue_id and t.id = any (v_ids) and t.status = 'available'
      and exists (
        select 1 from public.floor_table_assignments a
        where a.table_id = any (v_ids)
          and a.released_at is null and a.ends_at > now()
          and a.starts_at <= now() + interval '30 minutes'
          and (a.reservation_id is null or exists (
            select 1 from public.reservations r
            where r.id = a.reservation_id and r.venue_id = t.venue_id
              and r.status not in ('completed', 'cancelled', 'no_show')
          ))
      );
    get diagnostics v_rows = row_count;
    v_total := v_total + v_rows;
  end loop;
  return v_total;
end;
$$;

-- Allow a nested status-only cancellation by the rescheduling trigger.
-- Keep the same role, immutable-field and reviewer rules for client updates.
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
  if pg_trigger_depth() > 1 and old.status = 'pending' and new.status = 'cancelled'
     and to_jsonb(new) - 'status' = to_jsonb(old) - 'status'
     and (app_hidden.privilege_gate_is_open('shift_hours_changed')
       or exists (select 1 from public.shifts s where s.id = old.requested_shift_id
         and s.venue_id = old.venue_id and s.status in ('cancelled','completed'))) then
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

-- Serialize a new request with edits to its shift. The swap insert already
-- takes this lock in check_swap_window. Fail fast instead of waiting for a
-- concurrent edit and silently attaching the request to different hours.
create function app_hidden.lock_requested_shift_hours()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  perform 1 from public.shifts
    where id = new.requested_shift_id and venue_id = new.venue_id
    for share nowait;
  return new;
exception when lock_not_available then
  raise exception 'The shift is being edited' using errcode = 'PT409';
end;
$$;
revoke all on function app_hidden.lock_requested_shift_hours() from public, anon, authenticated;
create trigger lock_requested_shift_hours before insert on public.staff_requests
  for each row when (new.requested_shift_id is not null
    and new.kind in ('add_shift','drop_shift','open_shift','shift_swap'))
  execute function app_hidden.lock_requested_shift_hours();

create function app_hidden.close_rescheduled_shift_requests()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  -- Expired swaps already reject claims and approvals, but still permit
  -- withdrawal. Moving them back into the future invalidates them here.
  if new.end_time > clock_timestamp() and exists (
    select 1 from public.shift_swaps
    where shift_id = new.id and status in ('pending','claimed')
  ) then
    perform app_hidden.open_privilege_gate('swap_superseded');
    update public.shift_swaps set status = 'cancelled'
      where shift_id = new.id and status in ('pending','claimed');
    perform app_hidden.close_privilege_gate('swap_superseded');
  end if;

  if exists (
    select 1 from public.staff_requests
    where requested_shift_id = new.id and venue_id = new.venue_id
      and status = 'pending' and kind in ('add_shift','drop_shift','open_shift','shift_swap')
  ) then
    perform app_hidden.open_privilege_gate('shift_hours_changed');
    update public.staff_requests set status = 'cancelled'
      where requested_shift_id = new.id and venue_id = new.venue_id
        and status = 'pending' and kind in ('add_shift','drop_shift','open_shift','shift_swap');
    perform app_hidden.close_privilege_gate('shift_hours_changed');
  end if;
  return new;
end;
$$;
revoke all on function app_hidden.close_rescheduled_shift_requests() from public, anon, authenticated;
create trigger close_rescheduled_shift_requests after update on public.shifts
  for each row when (old.start_time is distinct from new.start_time
    or old.end_time is distinct from new.end_time)
  execute function app_hidden.close_rescheduled_shift_requests();
