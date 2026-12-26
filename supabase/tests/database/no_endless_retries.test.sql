-- pgTAP for 20261231100000_no_endless_retries.
begin;
select no_plan();

-- PostgREST 14 repeats a request without limit on these codes. Use PT409 for "someone else changed
-- this" and 22023 for "this input is wrong".
select is((select string_agg(n.nspname || '.' || p.proname, ', ') from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname in ('public', 'app_hidden') and p.prosrc ~ '40001|40P01|serialization_failure|deadlock_detected'), null,
  'no function raises an error the API would retry for ever');
select is((select count(*)::int from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname in ('public', 'app_hidden') and p.prosrc like '%''PT409''%'), 12, 'the conflicts are still reported');
select ok((select prosrc like '%''PT409''%' from pg_proc
  where oid = 'app_hidden.lock_requested_shift_hours()'::regprocedure),
  'a concurrent shift edit is reported as a conflict when a request is created');
select ok((select bool_and(p.prosecdef and p.proconfig @> array['search_path=""']) from pg_proc p where p.proname in ('update_floor_table_status', 'seat_reservation_holds')),
  'rewritten functions keep their settings');

insert into auth.users (id, email) values ('b5100000-0000-4000-8000-000000000001', 'retry-manager@test.example');
insert into public.organizations (id, name) values ('b5200000-0000-4000-8000-000000000001', 'Retry Org');
insert into public.venues (id, organization_id, name) values ('b5300000-0000-4000-8000-000000000001', 'b5200000-0000-4000-8000-000000000001', 'Retry Venue');
insert into public.memberships (user_id, organization_id, venue_id, role) values
  ('b5100000-0000-4000-8000-000000000001', 'b5200000-0000-4000-8000-000000000001', 'b5300000-0000-4000-8000-000000000001', 'venue_manager');
create temporary table ids (count_id uuid);
grant all on ids to authenticated;
set local role authenticated;
set local "request.jwt.claim.sub" = 'b5100000-0000-4000-8000-000000000001';
insert into public.inventory_items (id, venue_id, name, quantity, count_unit)
select ('b5600000-0000-4000-8000-00000000000' || n)::uuid, 'b5300000-0000-4000-8000-000000000001', 'Item ' || n, case when n = 4 then 0 else 1.5 end, 'Bottle' from generate_series(1, 4) n;
insert into ids select public.inventory_start_count_once(gen_random_uuid(), 'b5300000-0000-4000-8000-000000000001', 'full');

create function pg_temp.save(n int, p_quantity numeric) returns void language sql as $$
  select public.inventory_save_count((select count_id from ids), (select jsonb_build_array(jsonb_build_object('id', id, 'edit_revision', edit_revision, 'quantity', p_quantity))
    from public.inventory_count_items where count_id = (select count_id from ids) and item_name = 'Item ' || n)) $$;
create function pg_temp.finish_count() returns void language sql as $$ select public.inventory_save_count((select count_id from ids), '[]', true) $$;
create function pg_temp.stock(n int) returns numeric language sql as $$ select quantity from public.inventory_items where name = 'Item ' || n and venue_id = 'b5300000-0000-4000-8000-000000000001' $$;

-- Item 1 is edited to what is counted, item 2 to something else, item 3 not at all.
select pg_temp.save(1, 2), pg_temp.save(2, 0), pg_temp.save(3, 5), pg_temp.save(4, 0);
update public.inventory_items set quantity = 2 where name = 'Item 1';
update public.inventory_items set quantity = 1 where name = 'Item 2';
select throws_ok('select pg_temp.finish_count()', '22023',
  'Stock changed after this count started: Item 2 (counted 0, stock now 1). Check the shelf. If the count is right, open the item and count it there first. If the stock is right, change the count. Then finish.',
  'only the item that really differs is named');
select is(pg_temp.stock(3), 1.5, 'and nothing is applied');
select is((select status from public.inventory_counts where id = (select count_id from ids)), 'in_progress', 'the count stays open');

update public.inventory_items set count_unit = 'Case' where name = 'Item 4';
select throws_ok('select pg_temp.finish_count()', '22023',
  'The unit or size changed after this count started: Item 4. Change it back to finish this count. An item''s stock has to be 0 before its unit or size can change.', 'an equal number in another unit is still refused');
update public.inventory_items set count_unit = 'Bottle' where name = 'Item 4';

select pg_temp.save(2, 1);
select lives_ok('select pg_temp.finish_count()', 'once they match, the count can be finished');
select is(array[pg_temp.stock(1), pg_temp.stock(2), pg_temp.stock(3), pg_temp.stock(4)], array[2, 1, 5, 0]::numeric[], 'and is applied');
select is((select variance_quantity from public.inventory_count_items where count_id = (select count_id from ids) and item_name = 'Item 1'), 0.0,
  'stock already corrected by hand is not counted as a second variance');

select * from finish();
rollback;
