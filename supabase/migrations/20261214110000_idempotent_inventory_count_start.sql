create function public.inventory_start_count_once(p_request_id uuid,p_venue uuid,p_type text default 'full',p_area uuid default null,
 p_category uuid default null,p_subcategory uuid default null,p_notes text default null)
returns uuid language plpgsql security definer set search_path = '' as $$
declare cid uuid; org uuid; existing public.inventory_counts;
begin
  perform app_hidden.inventory_assert_manager(p_venue);
  perform pg_advisory_xact_lock(hashtextextended(p_venue::text,0));
  if p_request_id is null then
    raise exception 'Count request ID is required' using errcode='22023';
  end if;
  select * into existing from public.inventory_counts where id=p_request_id;
  if found then
    if existing.venue_id is distinct from p_venue
      or existing.started_by is distinct from auth.uid()
      or existing.area_id is distinct from p_area
      or existing.category_id is distinct from p_category
      or existing.subcategory_id is distinct from p_subcategory
      or existing.count_type is distinct from p_type
      or existing.notes is distinct from p_notes
    then
      raise exception 'The count request was already used' using errcode='23505';
    end if;
    return existing.id;
  end if;
  select organization_id into org from public.venues where id=p_venue;
  if (p_area is not null and not exists(select 1 from public.inventory_areas where id=p_area and venue_id=p_venue and is_active))
    or (p_category is not null and not exists(select 1 from public.inventory_categories where id=p_category and organization_id=org and is_active))
    or (p_subcategory is not null and not exists(select 1 from public.inventory_subcategories where id=p_subcategory and organization_id=org and (p_category is null or category_id=p_category) and is_active))
  then raise exception 'Invalid count scope' using errcode='22023'; end if;
  insert into public.inventory_counts(id,organization_id,venue_id,area_id,category_id,subcategory_id,count_type,started_by,notes)
  values(p_request_id,org,p_venue,p_area,p_category,p_subcategory,p_type,auth.uid(),p_notes) returning id into cid;
  insert into public.inventory_count_items(organization_id,venue_id,count_id,inventory_item_id,stock_id,item_name,location_name,count_unit,size_label,previous_quantity,stock_version,unit_cost_snapshot)
  select org,p_venue,cid,i.id,s.id,i.name,a.name||coalesce(' / '||sa.name,''),
    case when i.count_unit='Custom' then i.custom_count_unit else i.count_unit end,
    case when i.size_amount is not null then i.size_amount::text||' '||i.size_unit end,s.quantity,s.version,i.unit_cost_usd
  from public.inventory_stock s join public.inventory_items i on i.id=s.inventory_item_id
  join public.inventory_areas a on a.id=s.area_id left join public.inventory_sub_areas sa on sa.id=s.sub_area_id
  where s.venue_id=p_venue and i.is_active and a.is_active and (sa.id is null or sa.is_active)
    and (p_area is null or s.area_id=p_area) and (p_category is null or i.category_id=p_category)
    and (p_subcategory is null or i.subcategory_id=p_subcategory);
  if not found then raise exception 'No active stock locations match this count' using errcode='22023'; end if;
  return cid;
end $$;
revoke all on function public.inventory_start_count_once(uuid,uuid,text,uuid,uuid,uuid,text)
  from public, anon;
grant execute on function public.inventory_start_count_once(uuid,uuid,text,uuid,uuid,uuid,text)
  to authenticated;
