-- Review fixes for later table bookings: a hold that is about to start must show on the table.
--
-- 20261216110000 leaves a table 'available' when its booking is more than 30 minutes away, and
-- 20261216100000/20261217100000 keep later holds attached when a table is cleared. Nothing
-- turned the table 'reserved' as the booking came due, so (a) staff saw a free table minutes
-- before a booking and (b) clearing a table with a booking due soon dropped the reserved
-- marker.
--
-- 1. app_hidden.promote_due_floor_holds: marks 'available' tables 'reserved' when an
--    unreleased hold on them starts within the 30-minute lead window (or has started). Run
--    every minute by pg_cron where available, and by update_floor_table_status for the table
--    it just cleared.
-- 2. update_floor_table_status: clearing a table to 'available' keeps it 'reserved' while a
--    hold is due within the lead window.

create or replace function app_hidden.promote_due_floor_holds(p_table_id uuid default null)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_rows integer;
begin
  update public.floor_tables as t
  set status = 'reserved',
      last_activity_at = now(),
      updated_at = now()
  where t.status = 'available'
    and (p_table_id is null or t.id = p_table_id)
    and exists (
      select 1 from public.floor_table_assignments a
      where a.table_id = t.id
        and a.released_at is null
        and a.ends_at > now()
        and a.starts_at <= now() + interval '30 minutes'
    );
  get diagnostics v_rows = row_count;
  return v_rows;
end;
$$;

revoke all on function app_hidden.promote_due_floor_holds(uuid) from public, anon, authenticated;

create or replace function public.update_floor_table_status(
  p_venue_id uuid,
  p_table_id uuid,
  p_status text
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_rows integer;
begin
  if not app_hidden.has_venue_role(
    p_venue_id,
    array['staff', 'supervisor', 'venue_manager', 'organization_owner', 'organization_admin']::public.app_role[]
  ) then
    raise exception 'forbidden: insufficient venue permissions' using errcode = '42501';
  end if;

  if p_status not in ('available', 'seated', 'dirty', 'reserved', 'held', 'out_of_service') then
    raise exception 'invalid_table_status' using errcode = '22023';
  end if;

  perform pg_advisory_xact_lock(hashtext('floor-table:' || p_venue_id::text || ':' || p_table_id::text));

  if p_status in ('available', 'dirty') then
    -- Clearing the table releases every assignment that has started, and the holds of
    -- reservations that are already over. Other holds that start later (tonight's 9pm booking)
    -- stay on the table.
    update public.floor_table_assignments as a
    set released_at = now(),
        released_reason = 'table_status'
    where a.venue_id = p_venue_id
      and a.table_id = p_table_id
      and a.released_at is null
      and (
        a.starts_at <= now()
        or exists (
          select 1 from public.reservations r
          where r.id = a.reservation_id
            and r.status in ('completed', 'cancelled', 'no_show')
        )
      );
  end if;

  update public.floor_tables
  set
    status = p_status,
    seated_at = case when p_status = 'seated' then coalesce(seated_at, now()) else null end,
    last_activity_at = now(),
    updated_at = now()
  where venue_id = p_venue_id and id = p_table_id;
  get diagnostics v_rows = row_count;
  if v_rows = 0 then
    raise exception 'table does not belong to this venue' using errcode = 'P0002';
  end if;

  -- A table cleared with a booking due within the lead window stays reserved for it.
  if p_status = 'available' then
    perform app_hidden.promote_due_floor_holds(p_table_id);
  end if;
end;
$$;

do $cron$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    if exists (select 1 from cron.job where jobname = 'floor-promote-due-holds') then
      perform cron.unschedule('floor-promote-due-holds');
    end if;
    perform cron.schedule(
      'floor-promote-due-holds',
      '* * * * *',
      'select app_hidden.promote_due_floor_holds();'
    );
  end if;
exception when others then
  null;
end;
$cron$;
