-- Code review 2 database findings (M2, M5).
--
-- M2: render_email_template raised 23503 ("does not exist") for a missing template but 42501
--     for a template in a venue the caller cannot manage, which let any authenticated user probe
--     which template UUIDs exist in other tenants. Both cases now raise the same 42501 error
--     with the same message, matching the other manager RPCs fixed in 20261125120000 (F14).
--
-- M5: Three SECURITY INVOKER helpers in app_hidden still inherited the caller's search_path
--     (Security Advisor: function_search_path_mutable). Pin it to the empty path; their bodies
--     only use pg_catalog built-ins, which are always searched.

create or replace function public.render_email_template(
  p_template_id uuid,
  p_lead_id uuid default null,
  p_beo_id uuid default null
)
returns table(subject text, body text)
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_template record;
  v_venue record;
  v_lead record;
  v_beo record;
  v_vars jsonb := '{}'::jsonb;
  v_subject text;
  v_body text;
  v_key text;
begin
  select * into v_template from public.email_templates where id = p_template_id;

  -- Missing and not-authorized are deliberately indistinguishable (same errcode and message).
  if v_template.id is null
     or not app_hidden.has_venue_role(
       v_template.venue_id,
       array['venue_manager', 'organization_owner', 'organization_admin']::public.app_role[]
     ) then
    raise exception 'forbidden: insufficient venue permissions' using errcode = '42501';
  end if;

  select name into v_venue from public.venues where id = v_template.venue_id;
  v_vars := jsonb_build_object('venue.name', coalesce(v_venue.name, ''));

  if p_lead_id is not null then
    select * into v_lead from public.crm_leads where id = p_lead_id and venue_id = v_template.venue_id;
    if v_lead.id is not null then
      v_vars := v_vars || jsonb_build_object(
        'lead.name', coalesce(v_lead.full_name, ''),
        'lead.firstName', coalesce(split_part(v_lead.full_name, ' ', 1), ''),
        'lead.email', coalesce(v_lead.email, ''),
        'lead.phone', coalesce(v_lead.phone, ''),
        'lead.company', coalesce(v_lead.company, ''),
        'lead.source', coalesce(v_lead.source, '')
      );
    end if;
  end if;

  if p_beo_id is not null then
    select * into v_beo from public.crm_beos where id = p_beo_id and venue_id = v_template.venue_id;
    if v_beo.id is not null then
      v_vars := v_vars || jsonb_build_object(
        'event.name', coalesce(v_beo.event_name, ''),
        'event.date', coalesce(to_char(v_beo.event_date, 'FMMonth FMDD, YYYY'), ''),
        'event.space', coalesce(v_beo.venue_space, ''),
        'event.guestCount', coalesce(v_beo.guest_count::text, '')
      );
    end if;
  end if;

  v_subject := v_template.subject;
  v_body := v_template.body;
  for v_key in select jsonb_object_keys(v_vars) loop
    v_subject := replace(v_subject, '{{' || v_key || '}}', v_vars ->> v_key);
    v_body := replace(v_body, '{{' || v_key || '}}', v_vars ->> v_key);
  end loop;

  return query select v_subject, v_body;
end;
$function$;

alter function app_hidden.break_entries_equal(jsonb, jsonb) set search_path = '';
alter function app_hidden.break_type_and_start_equal(jsonb, jsonb) set search_path = '';
alter function app_hidden.scrub_time_entry_json(jsonb) set search_path = '';
