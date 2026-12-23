-- Hourly Toast sync. pg_cron asks the toast-dispatch Edge Function to sync each connection that
-- is due, one request per connection. The shared secret lives only in Vault: the function hands
-- back what it was sent and claim_scheduled_toast_sync checks it, so there is no second copy to
-- keep in step.
--
-- Setup (once per project, see docs/production-operations.md): Vault entries
-- toast_sync_dispatch_url and toast_sync_dispatch_secret. Until both exist nothing is sent.

-- Due: connected, not syncing, and not tried in the last half hour (a manager may have tapped
-- Sync). A connection whose credentials Toast refused waits for a manager to fix them.
create function app_hidden.toast_sync_is_due(p_connection public.toast_connections)
returns boolean language sql stable set search_path = '' as $$
  select p_connection.status = 'connected'
    and (p_connection.sync_lease_until is null or p_connection.sync_lease_until <= now())
    and (p_connection.last_sync_at is null or p_connection.last_sync_at <= now() - interval '30 minutes');
$$;
revoke all on function app_hidden.toast_sync_is_due(public.toast_connections) from public, anon, authenticated;

create function app_hidden.dispatch_toast_syncs()
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_url text;
  v_secret text;
  v_id uuid;
  v_sent integer := 0;
begin
  if not exists (select 1 from public.toast_connections c where app_hidden.toast_sync_is_due(c)) then
    return 0;
  end if;
  select decrypted_secret into v_url from vault.decrypted_secrets where name = 'toast_sync_dispatch_url';
  select decrypted_secret into v_secret from vault.decrypted_secrets where name = 'toast_sync_dispatch_secret';
  if coalesce(v_url, '') = '' or length(coalesce(v_secret, '')) < 32 then
    raise warning 'Toast syncs are due but toast_sync_dispatch_url / toast_sync_dispatch_secret are not set';
    return 0;
  end if;

  for v_id in
    select c.id from public.toast_connections c where app_hidden.toast_sync_is_due(c)
    order by c.last_sync_at nulls first limit 200
  loop
    perform net.http_post(
      url := v_url,
      headers := jsonb_build_object('Content-Type', 'application/json', 'x-dispatch-secret', v_secret),
      body := jsonb_build_object('connection_id', v_id),
      timeout_milliseconds := 10000
    );
    v_sent := v_sent + 1;
  end loop;
  return v_sent;
end;
$$;
revoke all on function app_hidden.dispatch_toast_syncs() from public, anon, authenticated;

-- Takes the same lease as claim_toast_sync, for a request that carries the dispatch secret.
-- No row means there is nothing to do (synced meanwhile, syncing now, or disconnected).
create function public.claim_scheduled_toast_sync(p_connection_id uuid, p_secret text)
returns table (connection_id uuid, lease_until timestamptz)
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_secret text;
begin
  select s.decrypted_secret into v_secret
  from vault.decrypted_secrets s where s.name = 'toast_sync_dispatch_secret';
  -- Digests are compared, so timing says nothing about the secret.
  if length(coalesce(v_secret, '')) < 32 or p_secret is null
     or sha256(convert_to(p_secret, 'UTF8')) <> sha256(convert_to(v_secret, 'UTF8')) then
    raise exception 'unauthorized' using errcode = '42501';
  end if;

  return query
    update public.toast_connections c
    set sync_lease_until = now() + interval '10 minutes'
    where c.id = p_connection_id and app_hidden.toast_sync_is_due(c)
    returning c.id, c.sync_lease_until;
end;
$$;
revoke all on function public.claim_scheduled_toast_sync(uuid, text) from public, anon, authenticated;
grant execute on function public.claim_scheduled_toast_sync(uuid, text) to service_role;

do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.schedule('toast-hourly-sync', '7 * * * *', 'select app_hidden.dispatch_toast_syncs();');
  end if;
end;
$$;
