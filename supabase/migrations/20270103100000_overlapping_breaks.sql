-- A manager correction could make two breaks overlap, and payroll then took the shared time off
-- twice. The app counts it once now, and a correction that leaves breaks overlapping is refused.

-- One break ending as the next starts is fine. One that was never ended runs into everything
-- after it.
create function app_hidden.time_breaks_overlap(p_breaks jsonb)
returns boolean
language sql
stable
set search_path = ''
as $$
  select exists (
    select 1
    from jsonb_array_elements(p_breaks) with ordinality a (b, n)
    join jsonb_array_elements(p_breaks) with ordinality z (b, n) on a.n < z.n
    where (a.b ->> 'start_at')::timestamptz < coalesce((z.b ->> 'end_at')::timestamptz, 'infinity')
      and (z.b ->> 'start_at')::timestamptz < coalesce((a.b ->> 'end_at')::timestamptz, 'infinity')
  );
$$;
revoke all on function app_hidden.time_breaks_overlap(jsonb) from public, anon, authenticated;

CREATE OR REPLACE FUNCTION public.correct_time_entry(p_entry_id uuid, p_clock_out_at timestamp with time zone DEFAULT NULL::timestamp with time zone, p_breaks jsonb DEFAULT NULL::jsonb, p_reason text DEFAULT NULL::text, p_expected_updated_at timestamp with time zone DEFAULT NULL::timestamp with time zone)
 RETURNS time_entries
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_entry public.time_entries;
  v_before jsonb;
begin
  select * into v_entry from public.time_entries where id = p_entry_id for update;
  if v_entry.id is null then
    raise exception 'forbidden: only managers can correct time entries' using errcode = '42501';
  end if;
  if not app_hidden.has_venue_role(
    v_entry.venue_id,
    array['venue_manager', 'organization_owner', 'organization_admin']::public.app_role[]
  ) then
    raise exception 'forbidden: only managers can correct time entries' using errcode = '42501';
  end if;
  if v_entry.user_id = auth.uid() then
    raise exception 'managers cannot correct their own time entries' using errcode = '42501';
  end if;
  -- Browsers keep time to the millisecond.
  if p_expected_updated_at is not null
     and date_trunc('milliseconds', p_expected_updated_at) <> date_trunc('milliseconds', v_entry.updated_at) then
    raise exception 'this punch changed since it was opened' using errcode = 'PT409';
  end if;
  -- Malformed breaks are refused by the table's own check.
  if app_hidden.time_breaks_valid(p_breaks) and app_hidden.time_breaks_overlap(p_breaks) then
    raise exception 'breaks overlap' using errcode = '22023';
  end if;
  if p_clock_out_at is not null then
    if p_clock_out_at <= v_entry.clock_in_at then
      raise exception 'clock-out must be after clock-in' using errcode = '22023';
    end if;
    if p_clock_out_at > now() + interval '1 minute' then
      raise exception 'clock-out cannot be in the future' using errcode = '22023';
    end if;
  end if;
  v_before := app_hidden.scrub_time_entry_json(to_jsonb(v_entry));
  perform app_hidden.open_privilege_gate('time_entry_correction');
  update public.time_entries
  set
    clock_out_at = coalesce(p_clock_out_at, clock_out_at),
    is_open = case when p_clock_out_at is not null then false else is_open end,
    breaks = coalesce(p_breaks, breaks)
  where id = p_entry_id
  returning * into v_entry;
  perform app_hidden.close_privilege_gate('time_entry_correction');
  insert into public.audit_log (
    organization_id, venue_id, actor_user_id, action, target_table, target_id, metadata
  ) values (
    v_entry.organization_id, v_entry.venue_id, auth.uid(), 'time_entry.correct',
    'time_entries', v_entry.id,
    jsonb_build_object(
      'before', v_before,
      'after', app_hidden.scrub_time_entry_json(to_jsonb(v_entry)),
      'reason', p_reason
    )
  );
  return v_entry;
end;
$function$;
