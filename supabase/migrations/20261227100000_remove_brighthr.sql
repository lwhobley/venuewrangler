-- BrightHR is no longer offered: Toast is the payroll and labor source. This removes the
-- integration's jobs, functions and tables. It was never connected in production; the guard
-- below stops the migration rather than delete imported data if that is not true somewhere.
do $$
begin
  if exists (select 1 from public.brighthr_connections) then
    raise exception 'BrightHR is still connected for a venue. Disconnect it first.';
  end if;
end;
$$;

do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule(jobname) from cron.job
    where jobname in ('brighthr-sync', 'brighthr-sync-runs-cleanup');
  end if;
end;
$$;

-- Account deletion cleared three BrightHR references. Take exactly those lines out of the current
-- function, so nothing else in it can change.
do $$
declare
  v_def text := pg_get_functiondef('public.request_account_deletion_impl(text)'::regprocedure);
begin
  if (select count(*) from regexp_matches(v_def, '\n[^\n]*public\.brighthr_[^\n]*;', 'g')) <> 3 then
    raise exception 'request_account_deletion_impl is not the version this migration expects';
  end if;
  execute regexp_replace(v_def, '\n[^\n]*public\.brighthr_[^\n]*;', '', 'g');
end;
$$;

drop trigger unlink_brighthr_on_membership_delete on public.memberships;
drop function app_hidden.unlink_brighthr_on_membership_delete();
drop function app_hidden.dispatch_brighthr_sync();
drop function app_hidden.cleanup_brighthr_sync_runs();
drop function public.claim_brighthr_sync(integer);
drop function public.claim_brighthr_sync_lease(integer, uuid);
drop function public.connect_brighthr_for_sync(uuid, text, text, uuid);
drop function public.disconnect_brighthr_if_idle(uuid);
drop function public.link_brighthr_employee(uuid, text, uuid);
drop function public.prune_brighthr_stale_employees(uuid, timestamptz, timestamptz);
drop function public.prune_brighthr_sync_cache(uuid, timestamptz, date);

-- No cascade: an unexpected dependent stops the migration.
drop table public.brighthr_clockings;
drop table public.brighthr_absences;
drop table public.brighthr_employee_mappings;
drop table public.brighthr_employees;
drop table public.brighthr_sync_runs;
drop table public.brighthr_connections;
drop function app_hidden.prepare_brighthr_connection();
