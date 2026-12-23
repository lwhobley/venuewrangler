-- pgTAP for 20261227100000_remove_brighthr.
begin;
select plan(4);

select is((select count(*)::int from pg_class c join pg_namespace n on n.oid = c.relnamespace
           where n.nspname in ('public', 'app_hidden') and c.relname ilike '%brighthr%'), 0,
  'no BrightHR table or index is left');
select is((select count(*)::int from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname in ('public', 'app_hidden')
             and (p.proname ilike '%brighthr%' or p.prosrc ilike '%brighthr%')), 0,
  'no function is or mentions BrightHR');

-- The rewritten account deletion still runs end to end, and keeps its access rules.
insert into auth.users (id, email, email_confirmed_at)
values ('d1100000-0000-4000-8000-000000000001', 'leaver@test.example', now());
select ok(not has_function_privilege('authenticated', 'public.request_account_deletion_impl(text)', 'execute')
      and not has_function_privilege('anon', 'public.request_account_deletion_impl(text)', 'execute'),
  'account deletion is still only reachable through its public wrapper');
select set_config('request.jwt.claim.sub', 'd1100000-0000-4000-8000-000000000001', true);
select lives_ok($$ select public.request_account_deletion_impl('leaving') $$, 'an account can still be deleted');

select * from finish();
rollback;
