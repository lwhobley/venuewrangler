-- Reject NaN/Infinity in toast_time_entries numeric hour columns (used in labor_cost_estimate).
alter table public.toast_time_entries
  add constraint toast_time_entries_hours_finite_check check (
    regular_hours::text not in ('NaN', 'Infinity', '-Infinity')
    and overtime_hours::text not in ('NaN', 'Infinity', '-Infinity')
  );
