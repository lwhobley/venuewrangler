begin;
select plan(7);

insert into auth.users (id, email, email_confirmed_at) values
  ('d1000000-0000-4000-8000-0000000000d1', 'labor-mgr@example.com', now()),
  ('d1000000-0000-4000-8000-0000000000d2', 'ada@example.com', now()),
  ('d1000000-0000-4000-8000-0000000000d3', 'bob@example.com', now()),
  ('d1000000-0000-4000-8000-0000000000d4', 'outsider@example.com', now()),
  ('d1000000-0000-4000-8000-0000000000d5', 'cy-private@example.com', now());
insert into public.profiles (id, display_name) values
  ('d1000000-0000-4000-8000-0000000000d2', 'Ada Lovelace'),
  ('d1000000-0000-4000-8000-0000000000d3', 'Bob Builder'),
  ('d1000000-0000-4000-8000-0000000000d5', 'Cy Young')
on conflict (id) do update set display_name = excluded.display_name;
insert into public.organizations (id, name) values
  ('d2000000-0000-4000-8000-0000000000d1', 'Labor Org');
insert into public.venues (id, organization_id, name, timezone) values
  ('d3000000-0000-4000-8000-0000000000d1', 'd2000000-0000-4000-8000-0000000000d1', 'Labor Venue', 'America/Chicago');
insert into public.memberships (id, user_id, organization_id, venue_id, role) values
  ('d4000000-0000-4000-8000-0000000000d1', 'd1000000-0000-4000-8000-0000000000d1', 'd2000000-0000-4000-8000-0000000000d1', 'd3000000-0000-4000-8000-0000000000d1', 'venue_manager'),
  ('d4000000-0000-4000-8000-0000000000d2', 'd1000000-0000-4000-8000-0000000000d2', 'd2000000-0000-4000-8000-0000000000d1', 'd3000000-0000-4000-8000-0000000000d1', 'staff'),
  ('d4000000-0000-4000-8000-0000000000d3', 'd1000000-0000-4000-8000-0000000000d3', 'd2000000-0000-4000-8000-0000000000d1', 'd3000000-0000-4000-8000-0000000000d1', 'staff'),
  ('d4000000-0000-4000-8000-0000000000d5', 'd1000000-0000-4000-8000-0000000000d5', 'd2000000-0000-4000-8000-0000000000d1', 'd3000000-0000-4000-8000-0000000000d1', 'staff');

insert into public.toast_connections (id, venue_id, api_hostname, client_id, user_access_type, restaurant_guid, encrypted_client_secret)
values ('d5000000-0000-4000-8000-0000000000d1', 'd3000000-0000-4000-8000-0000000000d1', 'ws-api.toasttab.com', 'c', 'TOAST_MACHINE_CLIENT',
        'a1b2c3d4-0000-4000-8000-000000000001', 'v1.iv.ct');

update public.toast_connections set sync_lease_until = now() + interval '10 minutes'
where id = 'd5000000-0000-4000-8000-0000000000d1';

select ok(not has_function_privilege('authenticated',
  'public.toast_apply_snapshot(uuid,timestamptz,timestamptz,timestamptz,jsonb,jsonb)', 'execute'),
  'only service workers can publish snapshots');

do $$
declare
  cid uuid := 'd5000000-0000-4000-8000-0000000000d1';
  lease timestamptz := now() + interval '10 minutes';
  roster jsonb := '[{"guid":"e1","email":"ada@example.com","first_name":"Ada"}]';
  entries jsonb := '[{"employee_guid":"e1","time_entry_guid":"t1","clock_in_at":"2026-12-13T10:00:00Z",
    "business_date":"2026-12-13","regular_hours":4,"overtime_hours":0,"break_minutes":0,"auto_clocked_out":false,
    "hourly_wage":12,"cash_sales":5,"non_cash_sales":0,"non_cash_tips":0,"declared_cash_tips":0,
    "cash_gratuity":0,"non_cash_gratuity":0,"tips_withheld":0}]';
begin
  perform public.toast_apply_snapshot(cid,lease,'2026-12-01','2026-12-15',roster,entries);
  begin
    perform public.toast_apply_snapshot(cid,lease,'2026-12-01','2026-12-15','[]','[]');
    raise exception 'stale worker accepted';
  exception when sqlstate '55000' then null;
  end;
  update public.toast_connections set sync_lease_until = lease where id = cid;
  begin
    perform public.toast_apply_snapshot(cid,lease,'2026-12-01','2026-12-15',
      jsonb_set(roster,'{0,first_name}','"Wrong"'),jsonb_set(entries,'{0,regular_hours}','-1'));
    raise exception 'invalid hours accepted';
  exception when check_violation then null;
  end;
end;
$$;
select ok((select first_name = 'Ada' from public.toast_employees
  where connection_id = 'd5000000-0000-4000-8000-0000000000d1' and employee_guid = 'e1'),
  'a failed replacement rolls back roster changes');
select ok((select regular_hours = 4 from public.toast_time_entries
  where connection_id = 'd5000000-0000-4000-8000-0000000000d1' and time_entry_guid = 't1'),
  'a failed replacement restores the prior hours');

-- A confirmed deletion plus a replacement is a complete nonempty snapshot.
select ok((public.toast_apply_snapshot(
  'd5000000-0000-4000-8000-0000000000d1',now()+interval '10 minutes','2026-12-01','2026-12-15',
  '[{"guid":"e1","email":"ada@example.com","first_name":"Ada"}]',
  (select jsonb_build_array(jsonb_build_object('time_entry_guid','t1','deleted',true),
     to_jsonb(t) || '{"time_entry_guid":"t2"}'::jsonb) from public.toast_time_entries t
     where connection_id='d5000000-0000-4000-8000-0000000000d1' and time_entry_guid='t1')
)->>'entries')::int=1,'confirmed deletion is distinct from an omitted entry');

update public.toast_connections set client_id = 'rotated' where id = 'd5000000-0000-4000-8000-0000000000d1';
select ok(exists(select 1 from public.toast_employee_mappings where connection_id = 'd5000000-0000-4000-8000-0000000000d1'),
  'same restaurant keeps its links');
update public.toast_connections set restaurant_guid = 'a1b2c3d4-0000-4000-8000-000000000002'
where id = 'd5000000-0000-4000-8000-0000000000d1';
select ok(not exists(select 1 from public.toast_time_entries where connection_id = 'd5000000-0000-4000-8000-0000000000d1')
  and not exists(select 1 from public.toast_employee_mappings where connection_id = 'd5000000-0000-4000-8000-0000000000d1'),
  'switching restaurant removes the old payroll and links');
select ok((select last_sync_at is null and last_successful_sync_at is null and last_sync_status is null and sync_lease_until is null
  from public.toast_connections where id = 'd5000000-0000-4000-8000-0000000000d1'), 'old sync state reset');
select * from finish();
rollback;
