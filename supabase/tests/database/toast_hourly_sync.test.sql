-- pgTAP for 20261229100000_toast_hourly_sync. CI has no Vault, so it is stood in for inside this
-- transaction. pg_net is the real one: it only sends what is committed, and this is rolled back.
begin;
select no_plan();

create schema if not exists vault;
do $$
begin
  if to_regclass('vault.decrypted_secrets') is null then
    create table vault.decrypted_secrets (name text, decrypted_secret text);
  end if;
end;
$$;
create temporary view sent as
  select url, headers, convert_from(body, 'UTF8')::jsonb as body from net.http_request_queue where url = 'https://functions.test/toast-dispatch';

insert into public.organizations (id, name) values ('a3200000-0000-4000-8000-000000000001', 'Hourly Org');
insert into public.venues (id, organization_id, name)
select ('a3300000-0000-4000-8000-00000000000' || n)::uuid, 'a3200000-0000-4000-8000-000000000001', 'V' || n from generate_series(1, 5) n;
insert into public.toast_connections (id, venue_id, api_hostname, client_id, user_access_type, restaurant_guid, encrypted_client_secret,
  status, last_sync_at, sync_lease_until)
select ('a3400000-0000-4000-8000-00000000000' || n)::uuid, ('a3300000-0000-4000-8000-00000000000' || n)::uuid,
  'ws-api.toasttab.com', 'c', 'TOAST_MACHINE_CLIENT', ('a1b2c3d4-0000-4000-8000-00000000003' || n)::uuid, 'v1.iv.ct',
  case when n = 4 then 'error' else 'connected' end,
  case n when 4 then now() - interval '5 hours' when 1 then now() - interval '1 hour' when 2 then null when 3 then now() - interval '10 minutes' else now() - interval '1 day' end,
  case when n = 5 then now() + interval '5 minutes' end
from generate_series(1, 5) n;
-- 1 due, 2 never synced, 3 synced ten minutes ago, 4 refused credentials, 5 syncing now

select is(app_hidden.dispatch_toast_syncs(), 0, 'nothing is sent until the Vault entries exist');
insert into vault.decrypted_secrets values
  ('toast_sync_dispatch_url', 'https://functions.test/toast-dispatch'), ('toast_sync_dispatch_secret', repeat('k', 64));
select is(app_hidden.dispatch_toast_syncs(), 2, 'one request goes out for each connection that is due');
select results_eq($$ select body ->> 'connection_id' from sent order by 1 $$,
  $$ values ('a3400000-0000-4000-8000-000000000001'), ('a3400000-0000-4000-8000-000000000002') $$,
  'not for one just synced, one Toast refused, or one syncing now');
select is((select count(*)::int from sent where url = 'https://functions.test/toast-dispatch' and headers ->> 'x-dispatch-secret' = repeat('k', 64)), 2,
  'with the secret');

set local role service_role;
select throws_ok($$ select * from public.claim_scheduled_toast_sync('a3400000-0000-4000-8000-000000000001', repeat('x', 64)) $$, '42501', 'unauthorized', 'a wrong secret claims nothing');
select throws_ok($$ select * from public.claim_scheduled_toast_sync('a3400000-0000-4000-8000-000000000001', null) $$, '42501', 'unauthorized', 'nor does none');
select is((select count(*)::int from public.claim_scheduled_toast_sync('a3400000-0000-4000-8000-000000000001', repeat('k', 64)) where lease_until > now()), 1, 'the right one takes the lease');
select is((select count(*)::int from public.claim_scheduled_toast_sync('a3400000-0000-4000-8000-000000000001', repeat('k', 64))), 0, 'once');
select is((select count(*)::int from public.claim_toast_sync('a3300000-0000-4000-8000-000000000001')), 0, 'and a manual sync waits for it');
select is((select count(*)::int from generate_series(3, 5) n, lateral public.claim_scheduled_toast_sync(('a3400000-0000-4000-8000-00000000000' || n)::uuid, repeat('k', 64))), 0,
  'connections that are not due cannot be claimed');
reset role;

-- Refused credentials are tried again after six hours, not every hour.
update public.toast_connections set last_sync_at = now() - interval '6 hours' where id = 'a3400000-0000-4000-8000-000000000004';
select is((select count(*)::int from public.claim_scheduled_toast_sync('a3400000-0000-4000-8000-000000000004', repeat('k', 64))), 1,
  'a refused connection is tried again after six hours');

select ok(not has_function_privilege('authenticated', 'public.claim_scheduled_toast_sync(uuid, text)', 'execute')
  and not has_function_privilege('anon', 'public.claim_scheduled_toast_sync(uuid, text)', 'execute')
  and not has_function_privilege('authenticated', 'app_hidden.dispatch_toast_syncs()', 'execute'), 'clients can start neither');

select * from finish();
rollback;
