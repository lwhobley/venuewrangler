-- The API (PostgREST 14) runs a request again, without limit, when a function fails with SQLSTATE
-- 40001. These functions used it to say "someone else changed this", which never becomes true by
-- trying again, so one tap could keep the database busy for hours. They now answer PT409, which the
-- API returns once, as HTTP 409. See https://github.com/PostgREST/postgrest/issues/3673.
--
-- Each function is rewritten from its current definition, changing only that code.
do $$
declare
  v_fn record;
begin
  for v_fn in
    select p.oid from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname in ('public', 'app_hidden') and p.prosrc like '%''40001''%'
      and p.proname <> 'inventory_save_count_impl'
  loop
    execute replace(pg_get_functiondef(v_fn.oid), '''40001''', '''PT409''');
  end loop;
end;
$$;

-- Finishing an inventory count. 22023, because every version of the app shows its message as is.
CREATE OR REPLACE FUNCTION public.inventory_save_count_impl(p_count uuid, p_values jsonb DEFAULT '[]'::jsonb, p_complete boolean DEFAULT false, p_cancel boolean DEFAULT false)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare c public.inventory_counts; v jsonb; q numeric; r record; v_units text; v_changed text;
begin
  select * into c from public.inventory_counts where id=p_count;
  perform app_hidden.inventory_assert_manager(c.venue_id);
  perform pg_advisory_xact_lock(hashtextextended(c.venue_id::text,0));
  select * into c from public.inventory_counts where id=p_count for update;
  if c.status='completed' and p_complete then return; end if;
  if c.status='cancelled' and p_cancel then return; end if;
  if c.status in ('completed','cancelled') then raise exception 'This count is already closed' using errcode='22023'; end if;
  if p_cancel then update public.inventory_counts set status='cancelled',completed_at=now(),completed_by=auth.uid() where id=c.id; return; end if;
  if jsonb_typeof(p_values)<>'array' then raise exception 'Invalid count values' using errcode='22023'; end if;
  for v in select value from jsonb_array_elements(p_values) loop
    q:=(v->>'quantity')::numeric;
    if q is not null and (q<0 or q::text in ('NaN','Infinity','-Infinity') or q<>round(q,4)) then raise exception 'Invalid counted quantity' using errcode='22023'; end if;
    update public.inventory_count_items set counted_quantity=q,counted_by=case when q is not null then auth.uid() end,counted_at=case when q is not null then now() end
    where id=(v->>'id')::uuid and count_id=c.id;
    if not found then raise exception 'Count row does not belong to this count' using errcode='22023'; end if;
  end loop;
  if not p_complete then update public.inventory_counts set status='in_progress' where id=c.id; return; end if;
  if not exists(select 1 from public.inventory_count_items where count_id=c.id and counted_quantity is not null)
    or (c.count_type='full' and exists(select 1 from public.inventory_count_items where count_id=c.id and counted_quantity is null))
  then raise exception 'Count every location for a full count, or use a partial count' using errcode='22023'; end if;
  -- Lock snapshot rows and their stock before checking versions; no partial application can
  -- slip through an unrelated stock deletion or a legacy quantity edit.
  perform 1 from public.inventory_stock s join public.inventory_count_items ci on ci.stock_id=s.id
    where ci.count_id=c.id and ci.counted_quantity is not null order by s.id for update of s;

  -- Stock edited during the count to what was then counted is not a conflict: there is nothing to
  -- overwrite. Take the edited stock as this row's starting point, so it shows no variance twice.
  update public.inventory_count_items ci set previous_quantity=s.quantity,stock_version=s.version
    from public.inventory_stock s join public.inventory_items i on i.id=s.inventory_item_id
    where ci.stock_id=s.id and ci.count_id=c.id and ci.stock_version<>s.version and ci.counted_quantity=s.quantity
      and ci.count_unit=case when i.count_unit='Custom' then i.custom_count_unit else i.count_unit end
      and ci.size_label is not distinct from case when i.size_amount is not null then i.size_amount::text||' '||i.size_unit end;
  -- Name what is left, so one changed item does not mean counting everything again.
  select string_agg(ci.item_name,', ' order by ci.item_name) filter (where d.redefined),
    string_agg(format('%s (counted %s, stock now %s)',ci.item_name,trim_scale(ci.counted_quantity),coalesce(trim_scale(s.quantity)::text,'unknown')),', ' order by ci.item_name) filter (where not d.redefined)
    into v_units,v_changed
    from public.inventory_count_items ci join public.inventory_stock s on s.id=ci.stock_id join public.inventory_items i on i.id=s.inventory_item_id
    cross join lateral (select ci.count_unit is distinct from case when i.count_unit='Custom' then i.custom_count_unit else i.count_unit end
      or ci.size_label is distinct from case when i.size_amount is not null then i.size_amount::text||' '||i.size_unit end as redefined) d
    where ci.count_id=c.id and ci.counted_quantity is not null and ci.stock_version<>s.version;
  if v_units is not null then raise exception 'The unit or size changed after this count started: %. Cancel and start a new count.',left(v_units,400) using errcode='22023'; end if;
  if v_changed is not null then raise exception 'Stock changed after this count started: %. Check these, make the count match the stock, then finish.',left(v_changed,400) using errcode='22023'; end if;
  for r in select ci.*,s.quantity as live_quantity,s.version as live_version,i.is_active as item_active,a.is_active as area_active,
    coalesce(sa.is_active,true) as sub_active
    from public.inventory_count_items ci left join public.inventory_stock s on s.id=ci.stock_id
    left join public.inventory_items i on i.id=s.inventory_item_id left join public.inventory_areas a on a.id=s.area_id
    left join public.inventory_sub_areas sa on sa.id=s.sub_area_id
    where ci.count_id=c.id and ci.counted_quantity is not null order by ci.stock_id loop
    if r.stock_id is null or not coalesce(r.item_active and r.area_active and r.sub_active,false) then raise exception 'An item or location was removed or made inactive; cancel and start a new count' using errcode='22023'; end if;
    if r.live_version<>r.stock_version then raise exception 'Stock changed after this count started; cancel and recount to avoid overwriting it' using errcode='22023'; end if;
    update public.inventory_stock set quantity=r.counted_quantity where id=r.stock_id;
    perform app_hidden.inventory_write_history(r.stock_id,'COUNT',r.previous_quantity,r.counted_quantity,'Physical count',c.notes,c.id,'count');
    -- Count valuation must use its start-time cost snapshot, even if the master cost changed.
    update public.inventory_history set unit_cost_snapshot=r.unit_cost_snapshot where reference_id=c.id and stock_id=r.stock_id and action_type='COUNT';
  end loop;
  update public.inventory_counts set status='completed',completed_at=now(),completed_by=auth.uid() where id=c.id;
end $function$;
