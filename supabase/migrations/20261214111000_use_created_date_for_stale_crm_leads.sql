CREATE OR REPLACE FUNCTION public.crm_stale_leads(p_venue_id uuid, p_days integer DEFAULT 5)
 RETURNS TABLE(id uuid, full_name text, status text, last_activity_at timestamp with time zone, days_since_activity integer)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select
    l.id,
    l.full_name,
    l.status,
    l.last_activity_at,
    floor(extract(epoch from (now() - coalesce(l.last_activity_at, l.created_at))) / 86400)::integer as days_since_activity
  from public.crm_leads l
  where l.venue_id = p_venue_id
    and l.deleted_at is null
    and l.status in ('new', 'contacted', 'qualified', 'proposal_sent', 'negotiating')
    and coalesce(l.last_activity_at, l.created_at) < now() - make_interval(days => greatest(1, least(60, p_days)))
    and app_hidden.has_venue_role(
      p_venue_id,
      array['venue_manager', 'organization_owner', 'organization_admin']::public.app_role[]
    )
  order by coalesce(l.last_activity_at, l.created_at) asc
  limit 50;
$function$;
