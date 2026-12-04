-- Return the lease expiry to the claiming worker so only that worker can finish it.
create function public.claim_brighthr_sync_lease(
  p_limit integer,
  p_connection_id uuid default null
)
returns table (connection_id uuid, lease_until timestamptz)
language sql
security definer
set search_path = ''
as $$
  update public.brighthr_connections c
  set sync_lease_until = now() + interval '10 minutes'
  where c.id in (
    select candidate.id
    from public.brighthr_connections candidate
    where ((p_connection_id is null and candidate.next_sync_at <= now())
          or candidate.id = p_connection_id)
      and (candidate.sync_lease_until is null or candidate.sync_lease_until <= now())
    order by candidate.next_sync_at, candidate.id
    limit greatest(1, least(coalesce(p_limit, 10), 50))
    for update skip locked
  )
  returning c.id, c.sync_lease_until;
$$;

-- Save credentials and claim the first run together. If the provider account changes,
-- replace the connection and its cached data in the same transaction.
create function public.connect_brighthr_for_sync(
  p_venue_id uuid,
  p_client_id text,
  p_encrypted_secret text,
  p_connected_by uuid
)
returns table (connection_id uuid, lease_until timestamptz)
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_connection public.brighthr_connections;
  v_lease_until timestamptz := now() + interval '10 minutes';
begin
  perform 1 from public.venues where id = p_venue_id for update;
  select * into v_connection from public.brighthr_connections
  where venue_id = p_venue_id for update;
  if v_connection.sync_lease_until > now() then
    return;
  end if;
  if v_connection.client_id is distinct from p_client_id then
    delete from public.brighthr_connections where id = v_connection.id;
  end if;

  return query
  insert into public.brighthr_connections as c (
    venue_id, client_id, encrypted_client_secret, status, last_error,
    next_sync_at, connected_by, sync_lease_until
  ) values (
    p_venue_id, p_client_id, p_encrypted_secret, 'connected', null,
    now(), p_connected_by, v_lease_until
  )
  on conflict (venue_id) do update
  set encrypted_client_secret = excluded.encrypted_client_secret,
    status = excluded.status, last_error = excluded.last_error,
    next_sync_at = excluded.next_sync_at, connected_by = excluded.connected_by,
    sync_lease_until = excluded.sync_lease_until
  returning c.id, c.sync_lease_until;
end;
$$;

-- Check live links in the database. Sync pagination and concurrent link changes cannot
-- turn an omitted employee into a candidate for deletion.
create function public.prune_brighthr_sync_cache(
  p_connection_id uuid,
  p_lease_until timestamptz,
  p_cutoff date
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform 1 from public.brighthr_connections
  where id = p_connection_id and sync_lease_until = p_lease_until
    and sync_lease_until > clock_timestamp()
  for update;
  if not found then
    raise exception 'BrightHR sync lease lost' using errcode = '55000';
  end if;

  delete from public.brighthr_absences a
  where a.connection_id = p_connection_id and (
    a.end_date < p_cutoff or not exists (
      select 1 from public.brighthr_employee_mappings m
      where m.connection_id = a.connection_id
        and m.external_employee_id = a.external_employee_id
    )
  );

  delete from public.brighthr_clockings c
  where c.connection_id = p_connection_id and (
    c.clock_in_at < (p_cutoff::timestamp at time zone 'UTC') or not exists (
      select 1 from public.brighthr_employee_mappings m
      where m.connection_id = c.connection_id
        and m.external_employee_id = c.external_employee_id
    )
  );
end;
$$;

revoke all on function public.claim_brighthr_sync_lease(integer, uuid)
  from public, anon, authenticated;
revoke all on function public.connect_brighthr_for_sync(uuid, text, text, uuid)
  from public, anon, authenticated;
revoke all on function public.prune_brighthr_sync_cache(uuid, timestamptz, date)
  from public, anon, authenticated;
grant execute on function public.claim_brighthr_sync_lease(integer, uuid) to service_role;
grant execute on function public.connect_brighthr_for_sync(uuid, text, text, uuid) to service_role;
grant execute on function public.prune_brighthr_sync_cache(uuid, timestamptz, date) to service_role;
