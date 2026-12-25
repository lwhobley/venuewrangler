-- Bottle breakdowns on count rows (supabase/migrations/20261225140000).
begin;
select plan(26);

insert into auth.users(id,email) values
('91000000-0000-0000-0000-000000000002','bottle-manager@test.example'),
('91000000-0000-0000-0000-000000000003','bottle-staff@test.example'),
('91000000-0000-0000-0000-000000000004','bottle-other@test.example');
insert into public.organizations(id,name) values
('92000000-0000-0000-0000-000000000001','Bottles A'),('92000000-0000-0000-0000-000000000002','Bottles B');
insert into public.venues(id,organization_id,name) values
('93000000-0000-0000-0000-000000000001','92000000-0000-0000-0000-000000000001','Main'),
('93000000-0000-0000-0000-000000000002','92000000-0000-0000-0000-000000000002','Other');
insert into public.memberships(user_id,organization_id,venue_id,role) values
('91000000-0000-0000-0000-000000000002','92000000-0000-0000-0000-000000000001','93000000-0000-0000-0000-000000000001','venue_manager'),
('91000000-0000-0000-0000-000000000003','92000000-0000-0000-0000-000000000001','93000000-0000-0000-0000-000000000001','staff'),
('91000000-0000-0000-0000-000000000004','92000000-0000-0000-0000-000000000002',null,'organization_owner');

create temporary table ids(key text primary key, id uuid);
grant all on ids to authenticated;

set local role authenticated;
set local "request.jwt.claim.sub"='91000000-0000-0000-0000-000000000002';
insert into public.inventory_items(id,venue_id,name,quantity,unit,unit_cost_usd,count_unit) values
('96000000-0000-0000-0000-000000000001','93000000-0000-0000-0000-000000000001','Titos',6,'bottle',18,'Bottle'),
('96000000-0000-0000-0000-000000000002','93000000-0000-0000-0000-000000000001','Campari',1,'bottle',29,'Bottle');
insert into public.inventory_items(venue_id,name,quantity,unit,count_unit,custom_count_unit)
values ('93000000-0000-0000-0000-000000000001','Syrup',750,'mL','Custom','mL');
insert into ids values('count',public.inventory_start_count_once(gen_random_uuid(),'93000000-0000-0000-0000-000000000001','partial'));
insert into ids select 'titos',id from public.inventory_count_items
  where count_id=(select id from ids where key='count') and item_name='Titos';
insert into ids select 'syrup',id from public.inventory_count_items
  where count_id=(select id from ids where key='count') and item_name='Syrup';

create function pg_temp.save(p_quantity numeric, p_bottles jsonb, p_complete boolean default false)
returns void language sql as $$
  select public.inventory_save_count(
    (select id from ids where key='count'),
    jsonb_build_array(jsonb_build_object('id',(select id from ids where key='titos'),
      'edit_revision',(select edit_revision from public.inventory_count_items where id=(select id from ids where key='titos')),
      'quantity',p_quantity,'bottles',p_bottles)), p_complete);
$$;
create function pg_temp.detail() returns jsonb language sql as $$
  select bottle_detail from public.inventory_count_items where id=(select id from ids where key='titos');
$$;

select lives_ok($$ select pg_temp.save(4.95,'{"sealed":4,"open":[{"percent":60,"source":"photo","suggested":55},{"percent":35,"source":"manual"}]}') $$,
  'a breakdown that adds up is saved');
select is(pg_temp.detail()->'open'->0->>'suggested','55','what the photo suggested is kept next to what was confirmed');
select is((select counted_quantity from public.inventory_count_items where id=(select id from ids where key='titos')),4.95,
  'the row still holds one exact quantity');

select throws_ok($$ select pg_temp.save(5,'{"sealed":4,"open":[{"percent":60,"source":"photo"}]}') $$,'22023',
  'The bottles do not add up to the counted quantity','a breakdown that does not add up is refused');
select throws_ok($$ select pg_temp.save(null,'{"sealed":0,"open":[]}') $$,'22023',null,'an uncounted row cannot carry a breakdown');
select throws_ok($$ select pg_temp.save(4.5,'{"sealed":4.5,"open":[]}') $$,'22023','Invalid bottle breakdown','sealed bottles are whole');
select throws_ok($$ select pg_temp.save(-1,'{"sealed":-1,"open":[]}') $$,'22023','Invalid bottle breakdown','sealed bottles are not negative');
select throws_ok($$ select pg_temp.save(1.5,'{"sealed":0,"open":[{"percent":150,"source":"photo"}]}') $$,'22023','Invalid bottle breakdown','an open bottle is at most full');
select throws_ok($$ select pg_temp.save(0.5,'{"sealed":0,"open":[{"percent":50,"source":"guess"}]}') $$,'22023','Invalid bottle breakdown','the source is known');
select throws_ok($$ select pg_temp.save(0.5,'{"sealed":0,"open":[{"percent":50,"source":"photo","suggested":"x"}]}') $$,'22023','Invalid bottle breakdown','the suggestion is a number');
select throws_ok($$ select pg_temp.save(0.5,'{"sealed":0,"open":[{"percent":50,"source":"photo","suggested":48.5}]}') $$,'22023','Invalid bottle breakdown','the suggestion is a whole percent');
select throws_ok($$ select public.inventory_save_count(
  (select id from ids where key='count'),
  jsonb_build_array(jsonb_build_object('id',(select id from ids where key='syrup'),
    'quantity',0.5,'bottles','{"sealed":0,"open":[{"percent":50,"source":"manual"}]}'::jsonb))) $$,
  '22023','This count unit does not support bottle fractions','mL cannot be counted as bottles');
select lives_ok($$ select public.inventory_save_count(
  (select id from ids where key='count'),
  jsonb_build_array(jsonb_build_object('id',(select id from ids where key='syrup'),'quantity',375))) $$,
  'mL can still be counted normally');
select throws_ok($$ select pg_temp.save(1,'{"sealed":1,"open":[],"note":"x"}') $$,'22023','Invalid bottle breakdown','unknown fields are refused');
select throws_ok($$ select pg_temp.save(1,'[1]') $$,'22023','Invalid bottle breakdown','a breakdown is an object');
select is(pg_temp.detail()->>'sealed','4','refused saves change nothing');

select throws_ok($$ update public.inventory_count_items set bottle_detail='{}' $$,'42501',null,'breakdowns are only written through the count function');
select is((select bool_or(has_function_privilege('authenticated',p.oid,'execute') or has_function_privilege('anon',p.oid,'execute'))
  from pg_proc p where p.proname='inventory_bottle_detail_quantity'),false,'the validator is internal');

set local "request.jwt.claim.sub"='91000000-0000-0000-0000-000000000003';
select throws_ok($$ select pg_temp.save(1,'{"sealed":1,"open":[]}') $$,'42501',null,'staff cannot save a count');
set local "request.jwt.claim.sub"='91000000-0000-0000-0000-000000000004';
select throws_ok($$ select pg_temp.save(1,'{"sealed":1,"open":[]}') $$,'42501',null,'another organization cannot save it');

set local "request.jwt.claim.sub"='91000000-0000-0000-0000-000000000002';
select public.inventory_save_count((select id from ids where key='count'),
  jsonb_build_array(jsonb_build_object('id',(select id from ids where key='titos'),'edit_revision',1,'quantity',3)));
select is(pg_temp.detail(),null,'a number typed over a bottle count clears the old breakdown');

-- A second writer read revision 1 before the manual change. Neither a
-- stale breakdown nor an unversioned retry may erase the manual correction.
select throws_ok($$ select public.inventory_save_count((select id from ids where key='count'),
  jsonb_build_array(jsonb_build_object('id',(select id from ids where key='titos'),
    'edit_revision',1,'quantity',2,'bottles','{"sealed":2,"open":[]}'::jsonb)),true) $$,
  'PT409',null,'a stale edit cannot finish the count');
select throws_ok($$ select public.inventory_save_count((select id from ids where key='count'),
  jsonb_build_array(jsonb_build_object('id',(select id from ids where key='titos'),'quantity',1))) $$,
  '22023',null,'a legacy client cannot replace a saved row');
select ok((select counted_quantity=3 and edit_revision=2 and bottle_detail is null
  from public.inventory_count_items where id=(select id from ids where key='titos')),
  'both refusals preserve the manual count and its revision');

select pg_temp.save(2.4,'{"sealed":2,"open":[{"percent":40,"source":"photo","suggested":null}]}',true);
select is((select s.quantity from public.inventory_stock s join public.inventory_count_items c on c.stock_id=s.id
  where c.id=(select id from ids where key='titos')),2.4,'completing applies the total to stock');
select is(pg_temp.detail()->>'sealed','2','the completed count keeps its breakdown');

select * from finish();
rollback;
