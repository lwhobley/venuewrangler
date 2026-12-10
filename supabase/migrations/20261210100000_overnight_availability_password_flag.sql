-- Follow-ups from the Dec 10 review.
--
-- 1. Overnight availability. A late-night venue needs windows such as 11 PM – 12:30 AM. The
--    window is still stored on the day it starts, in minutes from that day's midnight, but the
--    end may now run into the next morning: end_minute up to 2880 (midnight of the next day),
--    and a window may be at most 24 hours long.
-- 2. staff_availability_venue_user_date_idx duplicated the index behind the
--    unique (venue_id, user_id, availability_date) constraint.
-- 3. The "change your starting password" flag moves from user_metadata (which users can edit
--    for themselves, so they could clear it without changing their password) to app_metadata
--    (only the server writes it). A trigger on auth.users clears it when the password actually
--    changes, whether through the app or a password-reset email.

-- 1. Overnight availability windows.
alter table public.staff_availability
  drop constraint staff_availability_end_minute_check,
  add constraint staff_availability_end_minute_check
    check (end_minute is null or (end_minute > 0 and end_minute <= 2880));

alter table public.staff_availability
  drop constraint staff_availability_window_check,
  add constraint staff_availability_window_check check (
    (start_minute is null and end_minute is null)
    or (
      start_minute is not null
      and end_minute is not null
      and end_minute > start_minute
      and end_minute - start_minute <= 1440
    )
  );

-- 2. Redundant index (the unique constraint already provides it).
drop index if exists public.staff_availability_venue_user_date_idx;

-- 3. Server-managed must_change_password.
create or replace function app_hidden.clear_must_change_password()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if new.encrypted_password is distinct from old.encrypted_password then
    -- Clears the server copy and the legacy user_metadata copy that older app builds read.
    if coalesce(new.raw_app_meta_data, '{}'::jsonb) ? 'must_change_password' then
      new.raw_app_meta_data := new.raw_app_meta_data - 'must_change_password';
    end if;
    if coalesce(new.raw_user_meta_data, '{}'::jsonb) ? 'must_change_password' then
      new.raw_user_meta_data := new.raw_user_meta_data - 'must_change_password';
    end if;
  end if;
  return new;
end;
$$;

revoke all on function app_hidden.clear_must_change_password()
  from public, anon, authenticated;

drop trigger if exists clear_must_change_password on auth.users;
create trigger clear_must_change_password
  before update of encrypted_password on auth.users
  for each row execute function app_hidden.clear_must_change_password();

-- Carry existing flags over (only accounts still flagged true). The user_metadata copy stays
-- until the password changes, so app builds that still read it keep enforcing it; current
-- builds ignore it.
update auth.users
   set raw_app_meta_data = coalesce(raw_app_meta_data, '{}'::jsonb)
         || jsonb_build_object('must_change_password', true)
 where raw_user_meta_data ->> 'must_change_password' = 'true';
