-- Rollback for 20261210100000_overnight_availability_password_flag.sql.
--
-- Overnight windows (end_minute > 1440) must be shortened or removed before the old checks can
-- be restored; this clamps them to midnight. The must_change_password flags stay in
-- app_metadata: an older app build reads user_metadata, so copy them back only if that build
-- has to enforce the flag again.

drop trigger if exists clear_must_change_password on auth.users;
drop function if exists app_hidden.clear_must_change_password();

update public.staff_availability set end_minute = 1440 where end_minute > 1440;

alter table public.staff_availability
  drop constraint staff_availability_end_minute_check,
  add constraint staff_availability_end_minute_check
    check (end_minute is null or (end_minute > 0 and end_minute <= 1440));

alter table public.staff_availability
  drop constraint staff_availability_window_check,
  add constraint staff_availability_window_check check (
    (start_minute is null and end_minute is null)
    or (start_minute is not null and end_minute is not null and end_minute > start_minute)
  );

create index if not exists staff_availability_venue_user_date_idx
  on public.staff_availability (venue_id, user_id, availability_date);
