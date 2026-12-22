-- Review fixes: incidents, guests, CRM, chat, tasks, notifications and inventory.

-- ---------------------------------------------------------------------------
-- Incidents: reporting one gives access only while the reporter still works at the venue, and a
-- new report always starts open.
-- ---------------------------------------------------------------------------
create or replace function app_hidden.can_read_incident(p_venue uuid, p_reporter uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select (p_reporter = (select auth.uid()) and app_hidden.is_venue_member(p_venue))
     or app_hidden.has_venue_role(
          p_venue,
          array['supervisor', 'venue_manager', 'organization_owner', 'organization_admin']::public.app_role[]
        );
$$;

drop policy incidents_update_managers_or_reporter_while_open on public.incidents;
create policy incidents_update_managers_or_reporter_while_open on public.incidents
  for update to authenticated
  using (
    app_hidden.has_venue_role(venue_id, array['venue_manager', 'organization_owner', 'organization_admin']::public.app_role[])
    or (reported_by = (select auth.uid()) and status = 'open' and app_hidden.is_venue_member(venue_id))
  )
  with check (
    app_hidden.has_venue_role(venue_id, array['venue_manager', 'organization_owner', 'organization_admin']::public.app_role[])
    or (reported_by = (select auth.uid()) and app_hidden.is_venue_member(venue_id))
  );

-- Only someone who can read the incident can have attached to it, so its own policy is enough.
drop policy incident_attachments_select_reporter_or_supervisors on public.incident_attachments;
create policy incident_attachments_select_reporter_or_supervisors on public.incident_attachments
  for select to authenticated
  using (exists (select 1 from public.incidents i where i.id = incident_attachments.incident_id));


CREATE OR REPLACE FUNCTION app_hidden.prepare_incident_insert()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$

declare

  v_org_id uuid;

begin

  select organization_id into v_org_id from public.venues where id = new.venue_id;

  if v_org_id is null then

    raise exception 'venue % does not exist', new.venue_id;

  end if;

  new.organization_id := v_org_id;

  new.reported_by := auth.uid();
  if auth.uid() is not null then
    new.status := 'open';
    new.resolved_by := null;
    new.resolved_at := null;
    new.created_at := now();
    new.updated_at := now();
  end if;

  return new;

end;

$function$;


-- ---------------------------------------------------------------------------
-- Guest erasure and retention also clear free text, which can hold health details.
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.erase_guest(p_guest_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_g public.guests;
  v_leads uuid[];
  v_beos uuid[];
begin
  select * into v_g from public.guests where id = p_guest_id for update;
  if not found then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  if auth.uid() is null or not app_hidden.has_venue_role(
    v_g.venue_id, array['venue_manager', 'organization_owner', 'organization_admin']::public.app_role[]
  ) then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  select coalesce(array_agg(r.beo_id) filter (where r.beo_id is not null), '{}') into v_beos
  from public.reservations r
  where r.venue_id = v_g.venue_id
    and (
      r.guest_id = v_g.id
      or (v_g.phone is not null and r.guest_phone = v_g.phone)
      or (v_g.email is not null and lower(r.guest_email) = lower(v_g.email))
    );
  update public.reservations r
     set guest_name = 'Erased guest', guest_phone = null, guest_email = null,
         special_requests = null, notes = null
   where r.venue_id = v_g.venue_id
     and (
       r.guest_id = v_g.id
       or (v_g.phone is not null and r.guest_phone = v_g.phone)
       or (v_g.email is not null and lower(r.guest_email) = lower(v_g.email))
     );
  select coalesce(array_agg(l.id), '{}') into v_leads
  from public.crm_leads l
  where l.venue_id = v_g.venue_id
    and (
      l.guest_id = v_g.id
      or (v_g.phone is not null and l.phone = v_g.phone)
      or (v_g.email is not null and lower(l.email) = lower(v_g.email))
    );
  update public.crm_beos b
     set event_name = 'Erased event', special_requirements = null, internal_notes = null
   where b.venue_id = v_g.venue_id
     and (b.lead_id = any (v_leads) or b.id = any (v_beos));
  delete from public.crm_notes where lead_id = any (v_leads);
  delete from public.crm_activity_log where lead_id = any (v_leads);
  update public.crm_leads
     set full_name = 'Erased lead', email = null, phone = null, company = null,
         tags = '{}', marketing_opt_in = false, deleted_at = coalesce(deleted_at, now())
   where id = any (v_leads);
  delete from public.guest_household_links where from_guest_id = v_g.id or to_guest_id = v_g.id;
  -- POS integrations do not link checks to guests yet, so most checks only carry the name the
  -- POS sent. Linked checks are matched by id (never another guest's); unlinked ones fall back
  -- to the display-name match, erring toward scrubbing for an erasure request.
  perform app_hidden.open_privilege_gate('pos_retention');
  update public.pos_checks
     set guest_name = null, raw_payload = null, guest_id = null
   where venue_id = v_g.venue_id
     and (
       guest_id = v_g.id
       or (
         guest_id is null
         and nullif(trim(v_g.full_name), '') is not null
         and lower(trim(guest_name)) = lower(trim(v_g.full_name))
       )
     );
  perform app_hidden.close_privilege_gate('pos_retention');
  delete from public.guests where id = v_g.id;
  perform app_hidden.audit_event(
    v_g.organization_id, v_g.venue_id, 'guest.erase', 'guests', v_g.id,
    jsonb_build_object('leads_anonymized', coalesce(array_length(v_leads, 1), 0))
  );
end;
$function$;

CREATE OR REPLACE FUNCTION app_hidden.run_retention_cleanup()
 RETURNS TABLE(audit_log_deleted bigint, attestation_challenges_deleted bigint, retained_time_entries_deleted bigint)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_audit bigint;
  v_audit_corrections bigint;
  v_challenges bigint;
  v_wage bigint;
  v_gps_days integer;
begin
  delete from public.audit_log
    where action not in ('time_entry.correct', 'time_entry.void')
      and created_at < now() - interval '365 days';
  get diagnostics v_audit = row_count;

  delete from public.audit_log
    where action in ('time_entry.correct', 'time_entry.void')
      and created_at < now() - interval '3 years';
  get diagnostics v_audit_corrections = row_count;
  v_audit := v_audit + v_audit_corrections;

  delete from public.attestation_challenges where expires_at < now() - interval '1 hour';
  get diagnostics v_challenges = row_count;

  delete from public.retained_time_entries
    where coalesce(clock_out_at, clock_in_at) < now() - interval '3 years';
  get diagnostics v_wage = row_count;

  delete from public.retained_wage_profiles where retained_at < now() - interval '3 years';

  perform app_hidden.open_privilege_gate('pos_retention');
  update public.pos_checks set raw_payload = null
    where raw_payload is not null and created_at < now() - interval '90 days';
  perform app_hidden.close_privilege_gate('pos_retention');

  update public.reservations
     set guest_name = 'Guest', guest_phone = null, guest_email = null,
         special_requests = null, notes = null
   where status in ('completed', 'cancelled', 'no_show')
     and reservation_time < now() - interval '24 months'
     and (guest_phone is not null or guest_email is not null or guest_name <> 'Guest'
          or special_requests is not null or notes is not null);

  delete from public.invites
    where (status <> 'pending' and created_at < now() - interval '90 days')
       or (status = 'pending' and expires_at < now() - interval '30 days');

  delete from public.notification_events where created_at < now() - interval '180 days';

  delete from app_hidden.rate_limit_counters where window_start < now() - interval '2 days';

  select s.gps_retention_days into v_gps_days from app_hidden.platform_settings s;
  if v_gps_days is not null then
    perform app_hidden.open_privilege_gate('gps_purge');
    update public.time_entries
       set clock_in_lat = null, clock_in_lng = null, clock_in_accuracy_m = null,
           clock_out_lat = null, clock_out_lng = null, clock_out_accuracy_m = null
     where not is_open
       and clock_out_at < now() - make_interval(days => v_gps_days)
       and (clock_in_lat is not null or clock_out_lat is not null);
    perform app_hidden.close_privilege_gate('gps_purge');
  end if;

  return query select v_audit, v_challenges, v_wage;
end;
$function$;


-- ---------------------------------------------------------------------------
-- A contract that carries a client signature keeps its terms, whatever its status is now. It can
-- only be disputed or cancelled; moving it back to draft let the terms change under the signature.
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION app_hidden.guard_contract_signature()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_signing boolean := app_hidden.privilege_gate_is_open('contract_signing');
  v_terms_old jsonb;
  v_terms_new jsonb;
begin
  if app_hidden.account_deletion_in_progress() then
    return new;
  end if;

  if tg_op = 'INSERT' then
    if not v_signing and (
      new.status in ('partially_signed', 'fully_signed')
      or new.client_signature_name is not null
      or new.client_signature_date is not null
    ) then
      raise exception 'contracts are signed through record_contract_signature' using errcode = '42501';
    end if;
    return new;
  end if;

  if not v_signing then
    if new.client_signature_name is distinct from old.client_signature_name
       or new.client_signature_date is distinct from old.client_signature_date
       or (new.status in ('partially_signed', 'fully_signed') and new.status is distinct from old.status) then
      raise exception 'contracts are signed through record_contract_signature' using errcode = '42501';
    end if;

    if old.status = 'fully_signed' and new.status not in ('fully_signed', 'disputed', 'cancelled') then
      raise exception 'a fully signed contract can only be disputed or cancelled' using errcode = '42501';
    end if;

    if old.client_signature_date is not null
       and new.status is distinct from old.status
       and new.status not in ('disputed', 'cancelled') then
      raise exception 'a signed contract can only be disputed or cancelled' using errcode = '42501';
    end if;

    if old.client_signature_date is not null
       or old.status in ('partially_signed', 'fully_signed') then
      v_terms_old := to_jsonb(old) - 'status' - 'updated_at';
      v_terms_new := to_jsonb(new) - 'status' - 'updated_at';
      if v_terms_old is distinct from v_terms_new then
        raise exception 'the terms of a signed contract cannot be changed' using errcode = '42501';
      end if;
    end if;
  end if;

  return new;
end;
$function$;


-- Event dates in customer emails use the venue's time zone; an evening event read as the next day.

CREATE OR REPLACE FUNCTION public.render_email_template(p_template_id uuid, p_lead_id uuid DEFAULT NULL::uuid, p_beo_id uuid DEFAULT NULL::uuid)
 RETURNS TABLE(subject text, body text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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

  select name, timezone into v_venue from public.venues where id = v_template.venue_id;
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
        'event.date', coalesce(to_char(
          v_beo.event_date at time zone case
            when exists (select 1 from pg_timezone_names z where z.name = v_venue.timezone)
              then v_venue.timezone
            else 'UTC'
          end,
          'FMMonth FMDD, YYYY'
        ), ''),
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


-- Moving a lead to another stage is activity.

CREATE OR REPLACE FUNCTION app_hidden.crm_leads_derive()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_org_id uuid;
begin
  if tg_op = 'INSERT' then
    select organization_id into v_org_id from public.venues where id = new.venue_id;
    if v_org_id is null then
      raise exception 'invalid_venue_id: venue does not exist' using errcode = '23503';
    end if;
    new.organization_id := v_org_id;
    new.created_at := now();
    new.updated_at := now();
    return new;
  elsif tg_op = 'UPDATE' then
    if new.venue_id <> old.venue_id then
      raise exception 'venue_id cannot be modified once set' using errcode = '42501';
    end if;
    if new.organization_id <> old.organization_id then
      raise exception 'organization_id cannot be modified once set' using errcode = '42501';
    end if;
    if new.status is distinct from old.status then
      new.last_activity_at := now();
    end if;
    new.updated_at := now();
    return new;
  end if;
  return new;
end;
$function$;


-- ---------------------------------------------------------------------------
-- Chat: deleting the latest message refreshes the conversation preview, which kept its text.
-- ---------------------------------------------------------------------------
create or replace function app_hidden.refresh_conversation_preview()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_last record;
begin
  select m.created_at, coalesce(m.text, '[Attachment]') as preview into v_last
  from public.messages m
  where m.conversation_id = old.conversation_id
  order by m.created_at desc, m.id desc
  limit 1;
  update public.conversations c
     set last_message_at = v_last.created_at, last_message_text = v_last.preview
   where c.id = old.conversation_id
     and c.last_message_at is not null
     and c.last_message_at <= old.created_at;
  return old;
end;
$$;
revoke all on function app_hidden.refresh_conversation_preview() from public, anon, authenticated;
create trigger trg_messages_delete_refresh_preview
  after delete on public.messages
  for each row execute function app_hidden.refresh_conversation_preview();

-- An unchanged completed task keeps its completion time.

CREATE OR REPLACE FUNCTION app_hidden.sync_task_timestamps()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$

begin

  new.updated_at := now();

  if new.status = 'completed' and old.status is distinct from 'completed' then

    new.completed_at := now();
  elsif new.status = 'completed' then
    new.completed_at := old.completed_at;

  elsif new.status <> 'completed' then

    new.completed_at := null;

  end if;

  return new;

end;

$function$;


-- Refreshing a token that is already registered does not add one, so the cap does not apply.

CREATE OR REPLACE FUNCTION app_hidden.cap_push_tokens_per_user()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if exists (
    select 1 from public.push_tokens t
    where t.venue_id = new.venue_id and t.token = new.token and t.user_id = new.user_id
  ) then
    return new;
  end if;
  if (select count(*) from public.push_tokens t where t.user_id = new.user_id) >= 25 then
    -- Prefer recycling the stalest disabled token before refusing.
    delete from public.push_tokens where id = (
      select t.id from public.push_tokens t
      where t.user_id = new.user_id and not t.enabled
      order by t.last_seen_at nulls first limit 1
    );
    if (select count(*) from public.push_tokens t where t.user_id = new.user_id) >= 25 then
      raise exception 'push token limit reached' using errcode = 'P0001';
    end if;
  end if;
  return new;
end;
$function$;


-- Stock actions lock the venue and then update the item. An item edit holds the row first, so
-- waiting for the venue lock could deadlock. Only edits that depend on current stock need it.

CREATE OR REPLACE FUNCTION app_hidden.inventory_item_v2_guard()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if tg_op='INSERT' or (new.count_unit, new.custom_count_unit, new.size_amount, new.size_unit,
      new.unit_cost_usd, new.is_active, new.venue_id) is distinct from
     (old.count_unit, old.custom_count_unit, old.size_amount, old.size_unit,
      old.unit_cost_usd, old.is_active, old.venue_id) then
    perform pg_advisory_xact_lock(hashtextextended(new.venue_id::text,0));
  end if;
  if tg_op='UPDATE' and new.venue_id is distinct from old.venue_id then raise exception 'Venue is immutable' using errcode='22023'; end if;
  select organization_id into new.organization_id from public.venues where id=new.venue_id;
  if new.category_id is null then select id into new.category_id from public.inventory_categories where organization_id=new.organization_id and is_default; end if;
  if (tg_op='INSERT' or new.unit_cost_usd is distinct from old.unit_cost_usd)
    and new.unit_cost_usd is not null and (new.unit_cost_usd<0 or new.unit_cost_usd::text in ('NaN','Infinity','-Infinity'))
  then raise exception 'Use a finite, nonnegative unit cost' using errcode='22023'; end if;
  if tg_op='INSERT' and new.unit is not null and new.count_unit='Each' then
    new.count_unit:=app_hidden.inventory_normalize_unit(new.unit);
    if new.count_unit='Custom' then new.custom_count_unit:=new.unit; end if;
  end if;
  if tg_op='UPDATE' and exists(select 1 from public.inventory_stock where inventory_item_id=old.id and quantity is not null and quantity<>0)
    and (new.count_unit is distinct from old.count_unit or new.custom_count_unit is distinct from old.custom_count_unit or new.size_amount is distinct from old.size_amount or new.size_unit is distinct from old.size_unit)
  then raise exception 'Create a separate item variant, or correct balances to zero before changing size or count unit' using errcode='22023'; end if;
  return new;
end $function$;


-- Leftover debugging helper that exists only in production.
drop function if exists app_hidden.test_storage_delete();
