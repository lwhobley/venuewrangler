-- pgTAP: floor_plans.labels (20261126162243, 20261204121000).

begin;
select plan(7);

insert into public.organizations (id, name) values
  ('10000000-0000-0000-0000-00000000000a', 'Org A');
insert into public.venues (id, organization_id, name) values
  ('20000000-0000-0000-0000-0000000000a1', '10000000-0000-0000-0000-00000000000a', 'Venue A1');
insert into public.floor_plans (id, venue_id, organization_id, name) values
  ('30000000-0000-0000-0000-000000000001', '20000000-0000-0000-0000-0000000000a1',
   '10000000-0000-0000-0000-00000000000a', 'Main');

select is(
  (select labels from public.floor_plans where id = '30000000-0000-0000-0000-000000000001'),
  '[]'::jsonb,
  'labels default to an empty array'
);

select lives_ok(
  $$ update public.floor_plans
     set labels = '[{"text":"Stage","x":10,"y":20,"width":300,"height":100}]'
     where id = '30000000-0000-0000-0000-000000000001' $$,
  'a well-formed label is accepted'
);

select throws_ok(
  $$ update public.floor_plans set labels = '{}'
     where id = '30000000-0000-0000-0000-000000000001' $$,
  '23514', null, 'labels must be an array'
);

select throws_ok(
  $$ update public.floor_plans set labels = '[{"txt":"Stage","x":0,"y":0,"width":1,"height":1}]'
     where id = '30000000-0000-0000-0000-000000000001' $$,
  '23514', null, 'a label without text is refused'
);

select throws_ok(
  $$ update public.floor_plans set labels = '[{"text":"Bar","x":0,"y":0,"width":0,"height":10}]'
     where id = '30000000-0000-0000-0000-000000000001' $$,
  '23514', null, 'a label must have a positive size'
);

select throws_ok(
  $$ update public.floor_plans set labels = '[{"text":"","x":0,"y":0,"width":1,"height":1}]'
     where id = '30000000-0000-0000-0000-000000000001' $$,
  '23514', null, 'blank label text is refused'
);

select throws_ok(
  $$ update public.floor_plans
     set labels = (select jsonb_agg('{"text":"A","x":0,"y":0,"width":1,"height":1}'::jsonb)
                   from generate_series(1, 51))
     where id = '30000000-0000-0000-0000-000000000001' $$,
  '23514', null, 'at most 50 labels'
);

select * from finish();
rollback;
