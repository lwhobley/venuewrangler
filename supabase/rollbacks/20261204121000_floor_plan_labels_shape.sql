-- Back to checking only that labels is an array.
alter table public.floor_plans drop constraint if exists floor_plans_labels_valid;
alter table public.floor_plans drop constraint if exists floor_plans_labels_is_array;
alter table public.floor_plans
  add constraint floor_plans_labels_is_array check (jsonb_typeof(labels) = 'array');
drop function if exists app_hidden.valid_floor_plan_labels(jsonb);
