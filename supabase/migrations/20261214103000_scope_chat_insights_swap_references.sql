alter policy "chat_select_conversation_members" on storage.objects
  using (
    bucket_id = 'chat'
    and (
      (
        array_length(string_to_array(name, '/'), 1) = 4
        and (
          app_hidden.is_conversation_member(app_hidden.storage_path_conversation_id(objects.name))
          or exists (
            select 1 from public.conversations c
            where c.id = app_hidden.storage_path_conversation_id(objects.name)
              and c.type = 'all_staff'
              and app_hidden.has_venue_role(
                c.venue_id,
                array['staff', 'supervisor', 'venue_manager', 'organization_owner', 'organization_admin']::public.app_role[]
              )
          )
        )
        -- Path venue must match the conversation's actual venue (no cross-venue aliasing).
        and (
          app_hidden.storage_path_venue_id(objects.name) = (
            select c.venue_id from public.conversations c
            where c.id = app_hidden.storage_path_conversation_id(objects.name)
          )
        )
      )
      or (
        array_length(string_to_array(name, '/'), 1) <= 3
        and app_hidden.has_venue_role(
          app_hidden.storage_path_venue_id(objects.name),
          array['staff', 'supervisor', 'venue_manager', 'organization_owner', 'organization_admin']::public.app_role[]
        )
      )
    )
  );

-- INSERT: new uploads must use the 4-segment conversation form and the caller must
-- belong to that conversation (or the venue for all_staff).
alter policy "chat_insert_conversation_members" on storage.objects
  with check (
    bucket_id = 'chat'
    and array_length(string_to_array(name, '/'), 1) = 4
    and name ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/[a-zA-Z0-9_\-\.]+$'
    and (
      app_hidden.is_conversation_member(app_hidden.storage_path_conversation_id(objects.name))
      or exists (
        select 1 from public.conversations c
        where c.id = app_hidden.storage_path_conversation_id(objects.name)
          and c.type = 'all_staff'
          and app_hidden.has_venue_role(
            c.venue_id,
            array['staff', 'supervisor', 'venue_manager', 'organization_owner', 'organization_admin']::public.app_role[]
          )
      )
    )
    and (
      app_hidden.storage_path_venue_id(objects.name) = (
        select c.venue_id from public.conversations c
        where c.id = app_hidden.storage_path_conversation_id(objects.name)
      )
    )
  );

create or replace function app_hidden.sync_shift_insight_update()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_org_id uuid;
begin
  select organization_id into v_org_id from public.venues where id = new.venue_id;
  if v_org_id is null then
    raise exception 'venue % does not exist', new.venue_id;
  end if;
  if new.shift_id is not null and not exists (
    select 1 from public.shifts where id = new.shift_id and venue_id = new.venue_id
  ) then
    raise exception 'shift does not belong to the insight venue' using errcode = '23514';
  end if;
  new.organization_id := v_org_id;
  new.updated_at := now();
  return new;
end;
$$;


create or replace function app_hidden.guard_shift_swap_recipient()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if new.offered_to is not null and not exists (
    select 1 from public.memberships m
    where m.user_id = new.offered_to and m.venue_id = new.venue_id
  ) then
    raise exception 'shift swap recipient must belong to the venue' using errcode = '23514';
  end if;
  return new;
end;
$$;

revoke all on function app_hidden.guard_shift_swap_recipient() from public, anon, authenticated;
create trigger zz_guard_shift_swap_recipient
before insert or update of offered_to, venue_id on public.shift_swaps
for each row execute function app_hidden.guard_shift_swap_recipient();
