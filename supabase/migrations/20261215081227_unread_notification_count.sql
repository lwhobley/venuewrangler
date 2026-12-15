create function public.unread_notification_count_for_me(p_venue_id uuid)
returns bigint
language sql stable security invoker set search_path = ''
as $$
  select count(*)
  from public.notification_events e
  left join public.notification_reads r
    on r.event_id = e.id and r.user_id = auth.uid()
  where e.venue_id = p_venue_id and auth.uid() is not null
    and exists (select 1 from public.venues v where v.id = p_venue_id)
    and (case when e.target_user_id is null then r.read_at else e.read_at end) is null;
$$;

revoke all on function public.unread_notification_count_for_me(uuid) from public, anon;
grant execute on function public.unread_notification_count_for_me(uuid) to authenticated;
