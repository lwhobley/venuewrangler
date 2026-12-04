-- pgTAP tests for supabase/migrations/20261204000000_review_fixes_db_uniform_errors_and_search_path.sql
-- (code review 2: M2 render_email_template existence oracle, M5 app_hidden helper search_path).
begin;
select plan(13);

insert into auth.users (id, email) values
  ('00000000-0000-0000-0000-0000000000c1', 'a-manager@example.com'),
  ('00000000-0000-0000-0000-0000000000c2', 'a-staff@example.com'),
  ('00000000-0000-0000-0000-0000000000c3', 'b-manager@example.com');

insert into public.organizations (id, name) values
  ('10000000-0000-0000-0000-0000000000c1', 'Org A'),
  ('10000000-0000-0000-0000-0000000000c2', 'Org B');

insert into public.venues (id, organization_id, name) values
  ('20000000-0000-0000-0000-0000000000c1', '10000000-0000-0000-0000-0000000000c1', 'Venue A'),
  ('20000000-0000-0000-0000-0000000000c2', '10000000-0000-0000-0000-0000000000c2', 'Venue B');

insert into public.memberships (user_id, organization_id, venue_id, role) values
  ('00000000-0000-0000-0000-0000000000c1', '10000000-0000-0000-0000-0000000000c1', '20000000-0000-0000-0000-0000000000c1', 'venue_manager'),
  ('00000000-0000-0000-0000-0000000000c2', '10000000-0000-0000-0000-0000000000c1', '20000000-0000-0000-0000-0000000000c1', 'staff'),
  ('00000000-0000-0000-0000-0000000000c3', '10000000-0000-0000-0000-0000000000c2', '20000000-0000-0000-0000-0000000000c2', 'venue_manager');

insert into public.email_templates (id, organization_id, venue_id, name, subject, body) values
  ('70000000-0000-0000-0000-0000000000c1', '10000000-0000-0000-0000-0000000000c1',
   '20000000-0000-0000-0000-0000000000c1', 'Welcome', 'Hello from {{venue.name}}', 'Body for {{venue.name}}');

-- M2: an authorized manager still gets a rendered template.
set local role authenticated;
set local "request.jwt.claim.sub" to '00000000-0000-0000-0000-0000000000c1';

select is(
  (select subject from public.render_email_template('70000000-0000-0000-0000-0000000000c1')),
  'Hello from Venue A',
  'venue manager can render their own venue template'
);

-- M2: a manager of another tenant, a same-venue staff member and a missing id are
-- indistinguishable.
reset role;
set local role authenticated;
set local "request.jwt.claim.sub" to '00000000-0000-0000-0000-0000000000c3';

select throws_ok(
  $$ select * from public.render_email_template('70000000-0000-0000-0000-0000000000c1') $$,
  '42501',
  'forbidden: insufficient venue permissions',
  'existing template in another tenant raises uniform 42501'
);

select throws_ok(
  $$ select * from public.render_email_template('70000000-0000-0000-0000-0000000000ff') $$,
  '42501',
  'forbidden: insufficient venue permissions',
  'missing template raises the same uniform 42501'
);

reset role;
set local role authenticated;
set local "request.jwt.claim.sub" to '00000000-0000-0000-0000-0000000000c2';

select throws_ok(
  $$ select * from public.render_email_template('70000000-0000-0000-0000-0000000000c1') $$,
  '42501',
  'forbidden: insufficient venue permissions',
  'same-venue staff raises uniform 42501'
);

select throws_ok(
  $$ select * from public.render_email_template('70000000-0000-0000-0000-0000000000ff') $$,
  '42501',
  'forbidden: insufficient venue permissions',
  'staff probing a missing template gets the same uniform 42501'
);

reset role;

-- M2: no 23503 path remains in the function body.
select ok(
  position('23503' in pg_get_functiondef('public.render_email_template(uuid, uuid, uuid)'::regprocedure)) = 0,
  'render_email_template no longer raises 23503'
);

-- M5: every helper pins an empty search_path.
select is(
  (select p.proconfig from pg_proc p where p.oid = 'app_hidden.break_entries_equal(jsonb, jsonb)'::regprocedure),
  array['search_path=""'],
  'break_entries_equal pins an empty search_path'
);
select is(
  (select p.proconfig from pg_proc p where p.oid = 'app_hidden.break_type_and_start_equal(jsonb, jsonb)'::regprocedure),
  array['search_path=""'],
  'break_type_and_start_equal pins an empty search_path'
);
select is(
  (select p.proconfig from pg_proc p where p.oid = 'app_hidden.scrub_time_entry_json(jsonb)'::regprocedure),
  array['search_path=""'],
  'scrub_time_entry_json pins an empty search_path'
);

-- M5: behaviour is unchanged under a pinned path.
select ok(
  app_hidden.break_entries_equal(
    '{"type":"meal","start_at":"2026-12-04T10:00:00Z","end_at":"2026-12-04T10:30:00Z"}'::jsonb,
    '{"type":"meal","start_at":"2026-12-04T05:00:00-05:00","end_at":"2026-12-04T05:30:00-05:00"}'::jsonb
  ),
  'break_entries_equal compares timestamps by instant'
);
select ok(
  not app_hidden.break_entries_equal(
    '{"type":"meal","start_at":"not-a-timestamp"}'::jsonb,
    '{"type":"meal","start_at":"2026-12-04T10:00:00Z"}'::jsonb
  ),
  'break_entries_equal treats garbage timestamps as unequal'
);
select ok(
  app_hidden.break_type_and_start_equal(
    '{"type":"rest","start_at":"2026-12-04T10:00:00Z","end_at":"2026-12-04T10:10:00Z"}'::jsonb,
    '{"type":"rest","start_at":"2026-12-04T10:00:00Z"}'::jsonb
  ),
  'break_type_and_start_equal ignores end_at'
);
select is(
  app_hidden.scrub_time_entry_json('{"id":"x","clock_in_lat":1,"clock_out_lng":2,"note":"n"}'::jsonb),
  '{"id":"x","note":"n"}'::jsonb,
  'scrub_time_entry_json strips raw GPS fields'
);

select * from finish();
rollback;
