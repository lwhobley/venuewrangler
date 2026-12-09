-- Validates every floor_plans.labels element, not just that the column is an array, so a
-- manager's direct write cannot store labels the app silently drops or an unbounded list
-- every staff device must render. Shape: {"text": 1-60 chars, "x": number, "y": number,
-- "width": number > 0, "height": number > 0}, at most 50 labels.
create or replace function app_hidden.valid_floor_plan_labels(p_labels jsonb)
returns boolean
language plpgsql
immutable
set search_path to ''
as $$
declare
  l jsonb;
begin
  if p_labels is null or jsonb_typeof(p_labels) <> 'array' then return false; end if;
  if jsonb_array_length(p_labels) > 50 then return false; end if;
  for l in select value from jsonb_array_elements(p_labels) loop
    if jsonb_typeof(l) <> 'object'
       or jsonb_typeof(l->'text') is distinct from 'string'
       or char_length(btrim(l->>'text')) not between 1 and 60
       or jsonb_typeof(l->'x') is distinct from 'number'
       or jsonb_typeof(l->'y') is distinct from 'number'
       or jsonb_typeof(l->'width') is distinct from 'number'
       or jsonb_typeof(l->'height') is distinct from 'number'
       or (l->>'width')::double precision <= 0
       or (l->>'height')::double precision <= 0 then
      return false;
    end if;
  end loop;
  return true;
end;
$$;

-- A CHECK constraint's function runs as the inserting role, and new functions get no execute
-- grant by default (20261017100000), so floor_plans writers need it explicitly. It only
-- inspects the value it is given.
grant execute on function app_hidden.valid_floor_plan_labels(jsonb) to authenticated, service_role;

alter table public.floor_plans drop constraint if exists floor_plans_labels_is_array;
alter table public.floor_plans drop constraint if exists floor_plans_labels_valid;
alter table public.floor_plans
  add constraint floor_plans_labels_valid check (app_hidden.valid_floor_plan_labels(labels));
