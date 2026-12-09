-- Two-week date-based employee availability.
--
-- Venue-scoped, one row per (venue_id, user_id, availability_date).
-- Employees create, update, and clear their own availability dates.
-- Supervisors, venue managers, organization admins, and organization owners
-- can view all staff availability for their venue while building schedules.
-- organization_id is derived from venue_id and user_id is forced to auth.uid()
-- on insert so a client cannot forge another tenant or another employee's row.

create table public.staff_availability (
  id uuid primary key default gen_random_uuid(),
  organization_id uuid not null references public.organizations (id) on delete cascade,
  venue_id uuid not null references public.venues (id) on delete cascade,
  user_id uuid not null references auth.users (id) on delete cascade,
  availability_date date not null,
  status text not null check (status in ('available', 'preferred', 'unavailable')),
  start_minute smallint check (start_minute is null or (start_minute >= 0 and start_minute < 1440)),
  end_minute smallint check (end_minute is null or (end_minute > 0 and end_minute <= 1440)),
  notes text not null default '' check (char_length(notes) <= 300),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (venue_id, user_id, availability_date),
  constraint staff_availability_window_check check (
    (start_minute is null and end_minute is null)
    or (start_minute is not null and end_minute is not null and end_minute > start_minute)
  ),
  constraint staff_availability_unavailable_no_window_check check (
    status <> 'unavailable' or (start_minute is null and end_minute is null)
  )
);

create index staff_availability_venue_date_idx
  on public.staff_availability (venue_id, availability_date);
create index staff_availability_venue_user_date_idx
  on public.staff_availability (venue_id, user_id, availability_date);
create index staff_availability_organization_id_idx
  on public.staff_availability (organization_id);

create or replace function app_hidden.prepare_staff_availability_insert()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_org_id uuid;
begin
  select v.organization_id into v_org_id
  from public.venues v
  where v.id = new.venue_id;
  if v_org_id is null then
    raise exception 'venue does not exist' using errcode = '23503';
  end if;

  if auth.uid() is not null then
    new.user_id := auth.uid();
  end if;
  new.organization_id := v_org_id;
  new.notes := trim(coalesce(new.notes, ''));
  if new.status = 'unavailable' then
    new.start_minute := null;
    new.end_minute := null;
  end if;
  new.updated_at := now();
  return new;
end;
$$;

revoke all on function app_hidden.prepare_staff_availability_insert()
  from public, anon, authenticated;

create trigger prepare_staff_availability_insert
  before insert on public.staff_availability
  for each row execute function app_hidden.prepare_staff_availability_insert();

create or replace function app_hidden.guard_staff_availability_update()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if new.id is distinct from old.id
     or new.organization_id is distinct from old.organization_id
     or new.venue_id is distinct from old.venue_id
     or new.user_id is distinct from old.user_id
     or new.availability_date is distinct from old.availability_date
     or new.created_at is distinct from old.created_at
  then
    raise exception 'availability ownership and date are immutable' using errcode = '42501';
  end if;

  new.notes := trim(coalesce(new.notes, ''));
  if new.status = 'unavailable' then
    new.start_minute := null;
    new.end_minute := null;
  end if;
  new.updated_at := now();
  return new;
end;
$$;

revoke all on function app_hidden.guard_staff_availability_update()
  from public, anon, authenticated;

create trigger guard_staff_availability_update
  before update on public.staff_availability
  for each row execute function app_hidden.guard_staff_availability_update();

alter table public.staff_availability enable row level security;
alter table public.staff_availability force row level security;

revoke all on table public.staff_availability from public, anon;
grant select, insert, update, delete on table public.staff_availability to authenticated;

create policy staff_availability_select_self_or_managers on public.staff_availability
  for select to authenticated
  using (
    (user_id = auth.uid() and app_hidden.is_venue_member(venue_id))
    or app_hidden.has_venue_role(
      venue_id,
      array['supervisor', 'venue_manager', 'organization_admin', 'organization_owner']::public.app_role[]
    )
  );

create policy staff_availability_insert_self on public.staff_availability
  for insert to authenticated
  with check (
    app_hidden.is_venue_member(venue_id)
    and user_id = auth.uid()
  );

create policy staff_availability_update_self on public.staff_availability
  for update to authenticated
  using (
    user_id = auth.uid()
    and app_hidden.is_venue_member(venue_id)
  )
  with check (
    user_id = auth.uid()
    and app_hidden.is_venue_member(venue_id)
  );

create policy staff_availability_delete_self on public.staff_availability
  for delete to authenticated
  using (
    user_id = auth.uid()
    and app_hidden.is_venue_member(venue_id)
  );
