create or replace function public.set_checklist_item_check_for_date(
  p_item_id uuid,
  p_checked boolean,
  p_business_date date
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_venue_id uuid;
begin
  select t.venue_id into v_venue_id
  from public.checklist_template_items i
  join public.checklist_templates t on t.id = i.template_id
  where i.id = p_item_id;
  if v_venue_id is null or not app_hidden.is_venue_member(v_venue_id) then
    raise exception 'checklist item is not available' using errcode = '42501';
  end if;
  if p_business_date is distinct from app_hidden.checklist_business_date(v_venue_id) then
    raise exception 'checklist business date changed' using errcode = '40001';
  end if;
  perform public.set_checklist_item_check(p_item_id, p_checked);
end;
$$;

revoke all on function public.set_checklist_item_check_for_date(uuid, boolean, date)
  from public, anon;
grant execute on function public.set_checklist_item_check_for_date(uuid, boolean, date)
  to authenticated;
