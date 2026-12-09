-- Live, venue-shared checklist checkmarks. Ticking an item on one device shows on every device
-- at the venue (Realtime), for the current business day. A template marked per_person is
-- instead ticked by each person for themselves (e.g. every server rolls their own silverware).
--
-- business_date: the venue's local date, rolled back 5 hours so closing duties finished after
-- midnight still count toward the night they belong to.

alter table public.checklist_templates
  add column if not exists per_person boolean not null default false;

create table if not exists public.checklist_item_checks (
  id uuid primary key default gen_random_uuid(),
  organization_id uuid not null references public.organizations(id) on delete cascade,
  venue_id uuid not null references public.venues(id) on delete cascade,
  template_id uuid not null references public.checklist_templates(id) on delete cascade,
  item_id uuid not null references public.checklist_template_items(id) on delete cascade,
  business_date date not null,
  -- null on a shared template; the person the check belongs to on a per_person template.
  owner_id uuid references auth.users(id) on delete cascade,
  checked_by uuid references auth.users(id) on delete set null,
  checked_at timestamptz not null default now(),
  constraint checklist_item_checks_one_per_item
    unique nulls not distinct (item_id, business_date, owner_id)
);

create index if not exists checklist_item_checks_date_venue_idx
  on public.checklist_item_checks (business_date, venue_id);
create index if not exists checklist_item_checks_template_idx
  on public.checklist_item_checks (template_id, business_date);

alter table public.checklist_item_checks enable row level security;
alter table public.checklist_item_checks force row level security;

-- Shared checks are visible to the whole venue. Per-person checks are visible to their owner
-- and to managers. No write policies: changes go through set_checklist_item_check only.
create policy checklist_item_checks_select on public.checklist_item_checks
  for select to authenticated
  using (
    app_hidden.is_venue_member(venue_id)
    and (
      owner_id is null
      or owner_id = (select auth.uid())
      or app_hidden.has_venue_role(
        venue_id,
        array['venue_manager', 'organization_owner', 'organization_admin']::public.app_role[]
      )
    )
  );

revoke insert, update, delete on public.checklist_item_checks from anon, authenticated;
grant select on public.checklist_item_checks to authenticated;

create or replace function app_hidden.checklist_business_date(p_venue_id uuid)
returns date
language sql
stable
security definer
set search_path to ''
as $$
  select ((now() at time zone coalesce(v.timezone, 'UTC')) - interval '5 hours')::date
  from public.venues v
  where v.id = p_venue_id;
$$;

revoke all on function app_hidden.checklist_business_date(uuid) from public, anon, authenticated;

-- The business day a template's checks are currently recorded under, for the app's stream.
create or replace function public.checklist_business_date(p_template_id uuid)
returns date
language plpgsql
stable
security definer
set search_path to ''
as $$
declare
  v_venue uuid;
begin
  select t.venue_id into v_venue from public.checklist_templates t where t.id = p_template_id;
  if v_venue is null or not app_hidden.is_venue_member(v_venue) then
    raise exception 'checklist not found' using errcode = '42501';
  end if;
  return app_hidden.checklist_business_date(v_venue);
end;
$$;

revoke all on function public.checklist_business_date(uuid) from public, anon;
grant execute on function public.checklist_business_date(uuid) to authenticated;

-- Checks or unchecks one item for today. Any venue member may check or uncheck a shared item;
-- on a per_person template the check is the caller's own. Idempotent.
create or replace function public.set_checklist_item_check(p_item_id uuid, p_checked boolean)
returns void
language plpgsql
security definer
set search_path to ''
as $$
declare
  v_uid uuid := auth.uid();
  v_item record;
  v_owner uuid;
  v_date date;
begin
  if v_uid is null then
    raise exception 'not signed in' using errcode = '42501';
  end if;

  select i.id, i.template_id, t.venue_id, t.organization_id, t.per_person
  into v_item
  from public.checklist_template_items i
  join public.checklist_templates t on t.id = i.template_id
  where i.id = p_item_id;

  if v_item.id is null or not app_hidden.is_venue_member(v_item.venue_id) then
    raise exception 'checklist item not found' using errcode = '42501';
  end if;

  v_owner := case when v_item.per_person then v_uid else null end;
  v_date := app_hidden.checklist_business_date(v_item.venue_id);

  if coalesce(p_checked, false) then
    insert into public.checklist_item_checks (
      organization_id, venue_id, template_id, item_id, business_date, owner_id, checked_by
    ) values (
      v_item.organization_id, v_item.venue_id, v_item.template_id, v_item.id, v_date, v_owner, v_uid
    )
    on conflict on constraint checklist_item_checks_one_per_item do nothing;
  else
    delete from public.checklist_item_checks c
    where c.item_id = v_item.id
      and c.business_date = v_date
      and c.owner_id is not distinct from v_owner;
  end if;
end;
$$;

revoke all on function public.set_checklist_item_check(uuid, boolean) from public, anon;
grant execute on function public.set_checklist_item_check(uuid, boolean) to authenticated;

do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime')
     and not exists (
       select 1 from pg_publication_tables
       where pubname = 'supabase_realtime' and schemaname = 'public'
         and tablename = 'checklist_item_checks'
     ) then
    alter publication supabase_realtime add table public.checklist_item_checks;
  end if;
end $$;
