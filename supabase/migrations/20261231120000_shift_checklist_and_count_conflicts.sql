-- Keep the original sign-off day, including when an offline submission arrives later.
-- Older submissions have no reliable business date.
alter table public.checklist_completions add column business_date date;

-- Eligibility must hold when the assignment is actually changed. Closing old
-- requests on cancellation alone cannot protect against delayed decisions.
create or replace function app_hidden.apply_approved_staff_request()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if new.status = 'approved' and old.status is distinct from 'approved'
     and new.kind in ('drop_shift', 'open_shift', 'add_shift') then
    if new.requested_shift_id is null then
      raise exception 'choose a shift before approving this request' using errcode = '22023';
    end if;
    update public.shifts
       set staff_id = case when new.kind = 'add_shift' then new.user_id end
     where id = new.requested_shift_id and venue_id = new.venue_id
       and status = 'scheduled' and end_time > clock_timestamp()
       and case when new.kind = 'add_shift' then staff_id is null else staff_id = new.user_id end;
    if not found then
      raise exception 'the requested shift changed; review the schedule and request again'
        using errcode = 'PT409';
    end if;
  end if;
  return new;
end;
$$;

-- A mapped shift remains in the schedule after cancellation. Its foreign key
-- does not fire the request cleanup used for a physical delete.
create function app_hidden.close_inactive_shift_requests()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  update public.staff_requests set status = 'cancelled'
   where requested_shift_id = new.id and venue_id = new.venue_id
     and status = 'pending' and kind in ('add_shift','drop_shift','open_shift','shift_swap');
  return new;
end;
$$;
revoke all on function app_hidden.close_inactive_shift_requests() from public, anon, authenticated;
create trigger close_inactive_shift_requests after update of status on public.shifts
  for each row when (new.status in ('cancelled','completed') and new.status is distinct from old.status)
  execute function app_hidden.close_inactive_shift_requests();

-- Only allow a nested closure of an obsolete request. Direct reviews continue
-- through the existing membership, attribution and immutable-field checks.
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
     and exists (select 1 from public.shifts s where s.id = old.requested_shift_id
       and s.venue_id = old.venue_id and s.status in ('cancelled','completed')) then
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

-- Lock the shift while creating or claiming a swap. An approval also checks
-- the original assignee in apply_accepted_shift_swap. Withdrawal stays possible.
create function app_hidden.check_swap_window()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if tg_op = 'UPDATE' and (new.status not in ('claimed', 'accepted')
      or new.status is not distinct from old.status) then
    return new;
  end if;
  perform 1 from public.shifts
    where id = new.shift_id and venue_id = new.venue_id
      and status = 'scheduled' and end_time > clock_timestamp()
    for update nowait;
  if not found then
    raise exception 'This shift is no longer available to swap' using errcode = 'PT409';
  end if;
  return new;
exception when lock_not_available then
  raise exception 'The shift is being edited' using errcode = 'PT409';
end;
$$;
revoke all on function app_hidden.check_swap_window() from public, anon, authenticated;
create trigger validate_swap_window before insert or update of status on public.shift_swaps
  for each row execute function app_hidden.check_swap_window();

create or replace function app_hidden.apply_accepted_shift_swap()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if new.status = 'accepted' and old.status is distinct from 'accepted' then
    update public.shifts set staff_id = new.accepted_by
      where id = old.shift_id and venue_id = old.venue_id
        and status = 'scheduled' and end_time > clock_timestamp()
        and staff_id = old.requested_by;
    if not found then
      raise exception 'shift assignment changed; request a new swap' using errcode = 'PT409';
    end if;
  end if;
  return new;
end;
$$;

-- Stock versions protect inventory balances. This independent revision covers
-- edits to draft quantities and their breakdowns, including clearing a row.
alter table public.inventory_count_items add column edit_revision integer not null default 0;

create or replace function public.inventory_save_count(
  p_count uuid, p_values jsonb default '[]', p_complete boolean default false,
  p_cancel boolean default false
) returns void language plpgsql security definer set search_path = '' as $$
declare
  v_count public.inventory_counts;
  v_value jsonb;
  v_detail jsonb;
  v_line public.inventory_count_items;
begin
  select * into v_count from public.inventory_counts where id = p_count;
  perform app_hidden.inventory_assert_manager(v_count.venue_id);
  perform pg_advisory_xact_lock(hashtextextended(v_count.venue_id::text,0));
  select * into v_count from public.inventory_counts where id = p_count for update;
  if v_count.status in ('completed', 'cancelled') then
    raise exception 'This count is already closed; refresh before saving'
      using errcode = '22023';
  end if;

  -- Every submitted row replaces its breakdown, so a number typed over a bottle count (or sent
  -- by an app version that predates breakdowns) never keeps a breakdown it no longer matches.
  -- Row ownership and the quantity itself are validated by the implementation below; anything
  -- it refuses rolls this back too.
  if p_cancel is not true and jsonb_typeof(p_values) = 'array' then
    for v_value in select value from jsonb_array_elements(p_values) loop
      select * into v_line from public.inventory_count_items
        where id = (v_value ->> 'id')::uuid and count_id = v_count.id for update;
      if not found then
        raise exception 'Count row does not belong to this count' using errcode = '22023';
      end if;
      -- An old client can fill an untouched blank, never replace an existing entry.
      if v_value ->> 'edit_revision' is null then
        if v_line.edit_revision <> 0 or v_line.counted_quantity is not null then
          raise exception 'Update the app and reload the count before editing an existing entry'
            using errcode = '22023';
        end if;
      elsif (v_value ->> 'edit_revision')::integer <> v_line.edit_revision then
        raise exception 'Another manager changed this count entry' using errcode = 'PT409';
      end if;
      v_detail := nullif(v_value -> 'bottles', 'null'::jsonb);
      -- The snapshot stores the actual custom unit, e.g. mL. Never
      -- substitute bottle fractions for quantities measured in that unit.
      if v_detail is not null and coalesce(v_line.count_unit, '') !~*
         '^[[:space:]]*(each|ea|count|ct|units?|bottles?|btls?)[.]?[[:space:]]*$' then
        raise exception 'This count unit does not support bottle fractions' using errcode = '22023';
      end if;
      if v_detail is not null
         and app_hidden.inventory_bottle_detail_quantity(v_detail)
             is distinct from (v_value ->> 'quantity')::numeric then
        raise exception 'The bottles do not add up to the counted quantity'
          using errcode = '22023';
      end if;
      update public.inventory_count_items
      set bottle_detail = v_detail, edit_revision = edit_revision + 1
      where id = v_line.id;
    end loop;
  end if;

  perform public.inventory_save_count_impl(p_count,p_values,p_complete,p_cancel);
end;
$$;
