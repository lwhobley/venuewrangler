-- Toast API connection (machine-client credentials). Stores one set of credentials per venue so a
-- later sync can call the Toast API for that venue's restaurant.
--
-- Same "derive, don't trust" shape as brighthr_connections:
--  * every write goes through the `toast` Edge Function (service role); `authenticated` has no
--    insert/update/delete grant;
--  * a venue's manager tier can read the non-secret columns; the encrypted client secret is
--    excluded by a column-level grant, so not even a manager can select it.
--
-- Toast's login needs a hostname, client id, client secret and user access type, and every data
-- call needs the restaurant's GUID. The hostname is validated against *.toasttab.com in the Edge
-- Function and again here, so a stored row can never point the server at another host.

create table public.toast_connections (
  id uuid primary key default gen_random_uuid(),
  organization_id uuid not null references public.organizations (id) on delete cascade,
  venue_id uuid not null unique references public.venues (id) on delete cascade,
  status text not null default 'connected' check (status in ('connected', 'error')),
  api_hostname text not null check (api_hostname ~ '^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)*\.toasttab\.com$'),
  client_id text not null check (length(trim(client_id)) between 1 and 200),
  user_access_type text not null check (user_access_type in ('TOAST_MACHINE_CLIENT')),
  restaurant_guid uuid not null,
  -- AES-256-GCM, bound to `${venue_id}:toast` (see supabase/functions/_shared/crypto.ts).
  encrypted_client_secret text not null,
  last_verified_at timestamptz,
  last_error text check (char_length(last_error) <= 500),
  connected_by uuid references auth.users (id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index toast_connections_organization_id_idx on public.toast_connections (organization_id);

create or replace function app_hidden.prepare_toast_connection()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_org_id uuid;
begin
  select organization_id into v_org_id from public.venues where id = new.venue_id;
  if v_org_id is null then
    raise exception 'venue % does not exist', new.venue_id;
  end if;
  new.organization_id := v_org_id;
  new.updated_at := now();
  return new;
end;
$$;

revoke all on function app_hidden.prepare_toast_connection() from public, anon, authenticated;

create trigger prepare_toast_connection
  before insert or update on public.toast_connections
  for each row execute function app_hidden.prepare_toast_connection();

alter table public.toast_connections enable row level security;
alter table public.toast_connections force row level security;
revoke all on public.toast_connections from public, anon, authenticated;

create policy toast_connections_manager_read on public.toast_connections
  for select to authenticated
  using (
    app_hidden.has_venue_role(
      venue_id,
      array['venue_manager', 'organization_owner', 'organization_admin']::public.app_role[]
    )
  );

grant select (
  id, organization_id, venue_id, status, api_hostname, client_id, user_access_type,
  restaurant_guid, last_verified_at, last_error, connected_by, created_at, updated_at
) on public.toast_connections to authenticated;
grant select, insert, update, delete on public.toast_connections to service_role;
