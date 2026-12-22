-- pgTAP for 20261225130000_review_fixes_operations.
begin;
select no_plan();

create function pg_temp.act_as(p text) returns void language sql as $$
  select set_config('role', 'authenticated', true),
         set_config('request.jwt.claim.sub', p, true);
$$;
grant execute on function pg_temp.act_as(text) to public;
create function pg_temp.can_upload(p text) returns boolean language sql security definer as $$
  select app_hidden.can_upload_incident_evidence(p);
$$;
grant execute on function pg_temp.can_upload(text) to public;

insert into auth.users (id, email, email_confirmed_at)
select ('c1100000-0000-4000-8000-00000000000' || n)::uuid, 'op' || n || '@example.com', now()
from generate_series(1, 4) n;
-- 1 manager, 2 staff, 3 second staff member, 4 staff
insert into public.organizations (id, name) values ('c1200000-0000-4000-8000-000000000001', 'op Org');
insert into public.venues (id, organization_id, name, timezone) values
  ('c1300000-0000-4000-8000-000000000001', 'c1200000-0000-4000-8000-000000000001', 'op Venue', 'America/Chicago');
insert into public.memberships (id, user_id, organization_id, venue_id, role) values
  ('c1400000-0000-4000-8000-000000000001', 'c1100000-0000-4000-8000-000000000001', 'c1200000-0000-4000-8000-000000000001', 'c1300000-0000-4000-8000-000000000001', 'venue_manager'),
  ('c1400000-0000-4000-8000-000000000002', 'c1100000-0000-4000-8000-000000000002', 'c1200000-0000-4000-8000-000000000001', 'c1300000-0000-4000-8000-000000000001', 'staff'),
  ('c1400000-0000-4000-8000-000000000003', 'c1100000-0000-4000-8000-000000000003', 'c1200000-0000-4000-8000-000000000001', 'c1300000-0000-4000-8000-000000000001', 'staff'),
  ('c1400000-0000-4000-8000-000000000004', 'c1100000-0000-4000-8000-000000000004', 'c1200000-0000-4000-8000-000000000001', 'c1300000-0000-4000-8000-000000000001', 'staff');

-- ------------------------------------------------------------------ incidents
select pg_temp.act_as('c1100000-0000-4000-8000-000000000002');
insert into public.incidents (id, venue_id, title, severity, status, resolved_by, resolved_at, created_at)
values ('c1500000-0000-4000-8000-000000000001', 'c1300000-0000-4000-8000-000000000001', 'Spill', 'critical', 'closed',
        'c1100000-0000-4000-8000-000000000001', '2024-01-02', '2024-01-01');
select ok((select status = 'open' and resolved_by is null and resolved_at is null and created_at = now()
           from public.incidents where id = 'c1500000-0000-4000-8000-000000000001'),
  'a new report starts open, unresolved and dated now');
update public.incidents set description = 'mine' where id = 'c1500000-0000-4000-8000-000000000001';
select is((select description from public.incidents where id = 'c1500000-0000-4000-8000-000000000001'), 'mine', 'the reporter can edit it while they work here');
select ok(pg_temp.can_upload('c1200000-0000-4000-8000-000000000001/c1300000-0000-4000-8000-000000000001/c1500000-0000-4000-8000-000000000001/a.jpg'),
  'and add evidence');
select pg_temp.act_as('c1100000-0000-4000-8000-000000000001');
select public.remove_member('c1400000-0000-4000-8000-000000000002');
select pg_temp.act_as('c1100000-0000-4000-8000-000000000002');
select is((select count(*)::int from public.incidents), 0, 'after leaving they cannot read it');
update public.incidents set description = 'changed';
select throws_ok(
  $$ insert into public.incident_attachments (incident_id, venue_id, organization_id, storage_path) values ('c1500000-0000-4000-8000-000000000001', 'c1300000-0000-4000-8000-000000000001', 'c1200000-0000-4000-8000-000000000001', 'c1200000-0000-4000-8000-000000000001/c1300000-0000-4000-8000-000000000001/c1500000-0000-4000-8000-000000000001/x.jpg') $$,
  '42501', null, 'or attach to it');
select ok(not pg_temp.can_upload('c1200000-0000-4000-8000-000000000001/c1300000-0000-4000-8000-000000000001/c1500000-0000-4000-8000-000000000001/a.jpg'),
  'or upload evidence');
reset role;
select is((select description from public.incidents), 'mine', 'or change it');

-- ------------------------------------------------------------------ guest erasure and retention
insert into public.guests (id, organization_id, venue_id, full_name, phone)
values ('c1600000-0000-4000-8000-000000000001', 'c1200000-0000-4000-8000-000000000001', 'c1300000-0000-4000-8000-000000000001', 'Ann Lee', '555');
insert into public.crm_leads (id, organization_id, venue_id, full_name, phone, last_activity_at)
values ('c1700000-0000-4000-8000-000000000001', 'c1200000-0000-4000-8000-000000000001', 'c1300000-0000-4000-8000-000000000001', 'Ann Lee', '555', now()),
       ('c1700000-0000-4000-8000-000000000002', 'c1200000-0000-4000-8000-000000000001', 'c1300000-0000-4000-8000-000000000001', 'Someone Else', '777', now() - interval '10 days');
insert into public.crm_beos (id, organization_id, venue_id, lead_id, event_name, event_date, special_requirements, internal_notes) values
  ('c1800000-0000-4000-8000-000000000001', 'c1200000-0000-4000-8000-000000000001', 'c1300000-0000-4000-8000-000000000001', 'c1700000-0000-4000-8000-000000000001', 'Ann Lee wedding', '2027-01-01 01:00Z', 'nut allergy', 'call Ann'),
  ('c1800000-0000-4000-8000-000000000002', 'c1200000-0000-4000-8000-000000000001', 'c1300000-0000-4000-8000-000000000001', 'c1700000-0000-4000-8000-000000000002', 'NYE party', '2027-01-01 01:00Z', 'none', null);
insert into public.reservations (id, organization_id, venue_id, guest_id, guest_name, party_size, status, reservation_time, special_requests, notes) values
  ('c1900000-0000-4000-8000-000000000001', 'c1200000-0000-4000-8000-000000000001', 'c1300000-0000-4000-8000-000000000001', 'c1600000-0000-4000-8000-000000000001', 'Ann Lee', 2, 'confirmed', now(), 'nut allergy', 'call 555'),
  ('c1900000-0000-4000-8000-000000000002', 'c1200000-0000-4000-8000-000000000001', 'c1300000-0000-4000-8000-000000000001', null, 'Guest', 2, 'completed', now() - interval '25 months', 'wheelchair', null);

select pg_temp.act_as('c1100000-0000-4000-8000-000000000001');
insert into public.email_templates (id, venue_id, name, subject, body)
values ('c1a00000-0000-4000-8000-000000000001', 'c1300000-0000-4000-8000-000000000001', 'T', 'See you {{event.date}}', 'x');
select is((select t.subject from public.render_email_template('c1a00000-0000-4000-8000-000000000001', null, 'c1800000-0000-4000-8000-000000000002') as t(subject, body)),
  'See you December 31, 2026', 'an evening event keeps its local date in emails');

select public.erase_guest('c1600000-0000-4000-8000-000000000001');
select ok((select special_requests is null and notes is null and guest_name = 'Erased guest' from public.reservations where id = 'c1900000-0000-4000-8000-000000000001'),
  'erasing a guest clears the notes on their bookings');
select results_eq(
  $$ select event_name, special_requirements, internal_notes from public.crm_beos order by id $$,
  $$ values ('Erased event', null, null), ('NYE party', 'none', null) $$,
  'and on their events, leaving other events alone');

-- ------------------------------------------------------------------ leads
update public.crm_leads set status = 'negotiating' where id = 'c1700000-0000-4000-8000-000000000002';
select is((select count(*)::int from public.crm_stale_leads('c1300000-0000-4000-8000-000000000001', 5)), 0, 'moving a lead on counts as activity');

-- ------------------------------------------------------------------ signed contracts
insert into public.crm_contracts (id, venue_id, event_name, fb_minimum_cents, status) values
  ('c1b00000-0000-4000-8000-000000000001', 'c1300000-0000-4000-8000-000000000001', 'Gala', 500000, 'sent'),
  ('c1b00000-0000-4000-8000-000000000002', 'c1300000-0000-4000-8000-000000000001', 'Brunch', 500000, 'sent');
select public.record_contract_signature('c1b00000-0000-4000-8000-000000000001', 'Pat Client', false);
select throws_ok($$ update public.crm_contracts set status = 'draft' where id = 'c1b00000-0000-4000-8000-000000000001' $$, '42501', null, 'a signed contract cannot go back to draft');
select lives_ok($$ update public.crm_contracts set status = 'cancelled' where id = 'c1b00000-0000-4000-8000-000000000001' $$, 'it can be cancelled');
select throws_ok($$ update public.crm_contracts set status = 'draft' where id = 'c1b00000-0000-4000-8000-000000000001' $$, '42501', null, 'but not reopened from there');
select throws_ok($$ update public.crm_contracts set fb_minimum_cents = 1 where id = 'c1b00000-0000-4000-8000-000000000001' $$, '42501', null, 'and its terms stay as signed');
select lives_ok($$ update public.crm_contracts set status = 'draft', fb_minimum_cents = 1 where id = 'c1b00000-0000-4000-8000-000000000002' $$, 'an unsigned contract can still be edited');

-- ------------------------------------------------------------------ tasks
insert into public.operational_tasks (id, venue_id, title, assigned_to) values
  ('c1c00000-0000-4000-8000-000000000001', 'c1300000-0000-4000-8000-000000000001', 'Mop', 'c1100000-0000-4000-8000-000000000003');
select pg_temp.act_as('c1100000-0000-4000-8000-000000000003');
update public.operational_tasks set status = 'completed';
update public.operational_tasks set completed_at = '2020-01-01';
select is((select completed_at from public.operational_tasks), now(), 'the completion time cannot be rewritten');

-- ------------------------------------------------------------------ push tokens
-- Clients register tokens through a server function, not directly.
reset role;
insert into public.push_tokens (organization_id, venue_id, user_id, token, platform)
select 'c1200000-0000-4000-8000-000000000001', 'c1300000-0000-4000-8000-000000000001', 'c1100000-0000-4000-8000-000000000003', 'tok' || n, 'ios' from generate_series(1, 25) n;
select lives_ok(
  $$ insert into public.push_tokens (organization_id, venue_id, user_id, token, platform) values ('c1200000-0000-4000-8000-000000000001', 'c1300000-0000-4000-8000-000000000001', 'c1100000-0000-4000-8000-000000000003', 'tok1', 'ios')
     on conflict (venue_id, token) do update set enabled = true $$,
  'a registered token can be refreshed at the limit');
select throws_ok(
  $$ insert into public.push_tokens (organization_id, venue_id, user_id, token, platform) values ('c1200000-0000-4000-8000-000000000001', 'c1300000-0000-4000-8000-000000000001', 'c1100000-0000-4000-8000-000000000003', 'tok26', 'ios') $$,
  'P0001', null, 'a new one is still refused');

-- ------------------------------------------------------------------ chat preview
reset role;
insert into public.conversations (id, organization_id, venue_id, type, name)
values ('c1d00000-0000-4000-8000-000000000001', 'c1200000-0000-4000-8000-000000000001', 'c1300000-0000-4000-8000-000000000001', 'group', 'G');
insert into public.conversation_members (conversation_id, user_id) values ('c1d00000-0000-4000-8000-000000000001', 'c1100000-0000-4000-8000-000000000003');
insert into public.messages (id, conversation_id, sender_id, text) values ('c1e00000-0000-4000-8000-000000000001', 'c1d00000-0000-4000-8000-000000000001', 'c1100000-0000-4000-8000-000000000003', 'first');
insert into public.messages (id, conversation_id, sender_id, text) values ('c1e00000-0000-4000-8000-000000000002', 'c1d00000-0000-4000-8000-000000000001', 'c1100000-0000-4000-8000-000000000003', 'SECRET oops');
select pg_temp.act_as('c1100000-0000-4000-8000-000000000003');
delete from public.messages where id = 'c1e00000-0000-4000-8000-000000000002';
select is((select last_message_text from public.conversations where id = 'c1d00000-0000-4000-8000-000000000001'), 'first', 'the preview falls back to the previous message');
delete from public.messages where id = 'c1e00000-0000-4000-8000-000000000001';
select ok((select last_message_text is null and last_message_at is null from public.conversations where id = 'c1d00000-0000-4000-8000-000000000001'), 'and is empty when none is left');

-- ------------------------------------------------------------------ retention
reset role;
select set_config('request.jwt.claim.sub', '', true);
select app_hidden.run_retention_cleanup();
select is((select special_requests from public.reservations where id = 'c1900000-0000-4000-8000-000000000002'), null, 'old bookings lose their free text too');

select * from finish();
rollback;
