-- Toast labor sync: the Toast employee directory, manager/auto links to team members, and clock-in
-- time entries (hours only).
--
-- Privacy: Toast also returns hourly wages, tips, sales and gratuity per time entry. Those are
-- payroll and financial data the app has no need to hold here, so they are never stored. Employees
-- keep names and email (needed to link them) but not phone numbers or wage overrides.
--
-- Same shape as the BrightHR tables: every write goes through the `toast` Edge Function (service
-- role) or the SECURITY DEFINER link RPC; `authenticated` can only read, and only a venue's
-- manager tier.

alter table public.toast_connections
  add column last_sync_at timestamptz,
  add column last_sync_status text check (last_sync_status in ('succeeded', 'partial', 'failed')),
  add column sync_lease_until timestamptz;

grant select (last_sync_at, last_sync_status) on public.toast_connections to authenticated;

create table public.toast_employees (
  connection_id uuid not null references public.toast_connections (id) on delete cascade,
  employee_guid text not null check (length(trim(employee_guid)) between 1 and 100),
  first_name text check (char_length(first_name) <= 200),
  last_name text check (char_length(last_name) <= 200),
  chosen_name text check (char_length(chosen_name) <= 200),
  email text check (char_length(email) <= 320),
  deleted boolean not null default false,
  synced_at timestamptz not null default now(),
  primary key (connection_id, employee_guid)
);

create table public.toast_employee_mappings (
  connection_id uuid not null references public.toast_connections (id) on delete cascade,
  employee_guid text not null,
  staff_id uuid not null references auth.users (id) on delete cascade,
  -- null for a link the sync made by exact email match.
  linked_by uuid references auth.users (id) on delete set null,
  auto_linked boolean not null default false,
  linked_at timestamptz not null default now(),
  primary key (connection_id, employee_guid),
  unique (connection_id, staff_id),
  foreign key (connection_id, employee_guid)
    references public.toast_employees (connection_id, employee_guid) on delete cascade
);

create index toast_employee_mappings_staff_id_idx on public.toast_employee_mappings (staff_id);

create table public.toast_time_entries (
  connection_id uuid not null references public.toast_connections (id) on delete cascade,
  time_entry_guid text not null check (length(trim(time_entry_guid)) between 1 and 100),
  employee_guid text not null,
  business_date date not null,
  clock_in_at timestamptz not null,
  clock_out_at timestamptz,
  regular_hours numeric not null default 0 check (regular_hours >= 0),
  overtime_hours numeric not null default 0 check (overtime_hours >= 0),
  break_minutes integer not null default 0 check (break_minutes >= 0),
  auto_clocked_out boolean not null default false,
  synced_at timestamptz not null default now(),
  primary key (connection_id, time_entry_guid),
  check (clock_out_at is null or clock_out_at >= clock_in_at)
);

create index toast_time_entries_employee_idx
  on public.toast_time_entries (connection_id, employee_guid, clock_in_at desc);
create index toast_time_entries_date_idx
  on public.toast_time_entries (connection_id, business_date desc);

do $$ declare t text; begin
  foreach t in array array['toast_employees', 'toast_employee_mappings', 'toast_time_entries'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('alter table public.%I force row level security', t);
    execute format('revoke all on public.%I from public, anon, authenticated', t);
    execute format('create policy %I on public.%I for select to authenticated using (exists
      (select 1 from public.toast_connections c where c.id = connection_id and
       app_hidden.has_venue_role(c.venue_id,
         array[''venue_manager'', ''organization_owner'', ''organization_admin'']::public.app_role[])))',
      t || '_manager_read', t);
    execute format('grant select on public.%I to authenticated', t);
    execute format('grant select, insert, update, delete on public.%I to service_role', t);
  end loop;
end $$;

-- Claims the sync for a venue: succeeds for one caller at a time, using the database clock.
create or replace function public.claim_toast_sync(p_venue_id uuid)
returns table (connection_id uuid, lease_until timestamptz)
language sql
security definer
set search_path = ''
as $$
  update public.toast_connections c
  set sync_lease_until = now() + interval '10 minutes'
  where c.venue_id = p_venue_id
    and (c.sync_lease_until is null or c.sync_lease_until <= now())
  returning c.id, c.sync_lease_until;
$$;

revoke all on function public.claim_toast_sync(uuid) from public, anon, authenticated;
grant execute on function public.claim_toast_sync(uuid) to service_role;

-- Manager-reviewed link between a Toast employee and a venue team member. Null unlinks.
create or replace function public.link_toast_employee(
  p_connection_id uuid,
  p_employee_guid text,
  p_staff_id uuid
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_venue_id uuid;
  v_org_id uuid;
begin
  select c.venue_id, c.organization_id into v_venue_id, v_org_id
  from public.toast_connections c
  where c.id = p_connection_id;

  if auth.uid() is null or v_venue_id is null or not app_hidden.has_venue_role(
    v_venue_id,
    array['venue_manager', 'organization_owner', 'organization_admin']::public.app_role[]
  ) then
    raise exception 'Not allowed to manage this Toast connection' using errcode = '42501';
  end if;

  if not exists (
    select 1 from public.toast_employees e
    where e.connection_id = p_connection_id and e.employee_guid = p_employee_guid
  ) then
    raise exception 'Unknown Toast employee' using errcode = 'P0002';
  end if;

  if p_staff_id is null then
    delete from public.toast_employee_mappings
    where connection_id = p_connection_id and employee_guid = p_employee_guid;
    return;
  end if;

  if not exists (
    select 1 from public.memberships m
    where m.user_id = p_staff_id
      and m.organization_id = v_org_id
      and (m.venue_id = v_venue_id
           or (m.venue_id is null and m.role in ('organization_owner', 'organization_admin')))
  ) then
    raise exception 'That person is not a member of this venue' using errcode = '22023';
  end if;

  -- A team member maps to at most one Toast employee: moving a link replaces the old one.
  delete from public.toast_employee_mappings
  where connection_id = p_connection_id
    and staff_id = p_staff_id
    and employee_guid <> p_employee_guid;

  insert into public.toast_employee_mappings
    (connection_id, employee_guid, staff_id, linked_by, auto_linked, linked_at)
  values (p_connection_id, p_employee_guid, p_staff_id, auth.uid(), false, now())
  on conflict (connection_id, employee_guid) do update
    set staff_id = excluded.staff_id,
        linked_by = excluded.linked_by,
        auto_linked = false,
        linked_at = excluded.linked_at;
end;
$$;

revoke all on function public.link_toast_employee(uuid, text, uuid) from public, anon;
grant execute on function public.link_toast_employee(uuid, text, uuid) to authenticated;

-- A removed team member must not stay linked (their Toast hours would keep showing for them).
create or replace function app_hidden.unlink_toast_on_membership_delete()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  delete from public.toast_employee_mappings tm
  using public.toast_connections c
  where tm.connection_id = c.id
    and tm.staff_id = old.user_id
    and c.organization_id = old.organization_id
    and (old.venue_id is null or c.venue_id = old.venue_id)
    and not exists (
      select 1 from public.memberships m
      where m.user_id = old.user_id
        and m.organization_id = c.organization_id
        and m.id <> old.id
        and (m.venue_id = c.venue_id
             or (m.venue_id is null and m.role in ('organization_owner', 'organization_admin')))
    );
  return old;
end;
$$;

revoke all on function app_hidden.unlink_toast_on_membership_delete() from public, anon, authenticated;

create trigger unlink_toast_on_membership_delete
  after delete on public.memberships
  for each row execute function app_hidden.unlink_toast_on_membership_delete();

-- Links Toast employees to team members by exact email match, only when exactly one unlinked
-- Toast employee and one unlinked venue member share that address. Anything ambiguous is left for
-- a manager. Run by the sync after the directory is refreshed.
create or replace function public.toast_auto_link(p_connection_id uuid)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_venue_id uuid;
  v_org_id uuid;
  v_linked integer;
begin
  select c.venue_id, c.organization_id into v_venue_id, v_org_id
  from public.toast_connections c where c.id = p_connection_id;
  if v_venue_id is null then
    return 0;
  end if;

  with members as (
    select distinct m.user_id, lower(u.email) as email
    from public.memberships m
    join auth.users u on u.id = m.user_id
    where m.organization_id = v_org_id
      and (m.venue_id = v_venue_id
           or (m.venue_id is null and m.role in ('organization_owner', 'organization_admin')))
      and u.email is not null
  ),
  candidates as (
    select e.employee_guid, mb.user_id
    from public.toast_employees e
    join members mb on mb.email = e.email
    where e.connection_id = p_connection_id
      and not e.deleted
      and e.email is not null
      and not exists (select 1 from public.toast_employee_mappings tm
                      where tm.connection_id = p_connection_id
                        and (tm.employee_guid = e.employee_guid or tm.staff_id = mb.user_id))
  ),
  unique_pairs as (
    select employee_guid, user_id from candidates
    where employee_guid in (select employee_guid from candidates group by 1 having count(*) = 1)
      and user_id in (select user_id from candidates group by 1 having count(*) = 1)
  ),
  inserted as (
    insert into public.toast_employee_mappings
      (connection_id, employee_guid, staff_id, linked_by, auto_linked, linked_at)
    select p_connection_id, employee_guid, user_id, null, true, now() from unique_pairs
    returning 1
  )
  select count(*)::integer into v_linked from inserted;
  return v_linked;
end;
$$;

revoke all on function public.toast_auto_link(uuid) from public, anon, authenticated;
grant execute on function public.toast_auto_link(uuid) to service_role;
