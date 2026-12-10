-- Removes staff login PINs entirely. Every issued PIN stops working; staff sign in with
-- email + password. Undeploy the pin-sign-in Edge Function first.
drop trigger if exists revoke_ineligible_staff_login_pin on public.memberships;
drop function if exists app_hidden.revoke_ineligible_staff_login_pin();
drop function if exists public.verify_staff_login_pin(text, text);
drop function if exists public.venue_staff_pin_status(uuid);
drop function if exists public.reset_staff_login_pin(uuid, uuid);
drop function if exists app_hidden.user_is_pin_eligible(uuid);
drop function if exists app_hidden.generate_strong_4digit_pin();
drop table if exists public.staff_login_pin_guard;
drop table if exists public.staff_login_pins;
