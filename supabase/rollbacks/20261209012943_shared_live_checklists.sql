-- Removes live shared checklist checks (checkmarks recorded so far are lost).
drop function if exists public.set_checklist_item_check(uuid, boolean);
drop function if exists public.checklist_business_date(uuid);
drop function if exists app_hidden.checklist_business_date(uuid);
drop table if exists public.checklist_item_checks;
alter table public.checklist_templates drop column if exists per_person;
