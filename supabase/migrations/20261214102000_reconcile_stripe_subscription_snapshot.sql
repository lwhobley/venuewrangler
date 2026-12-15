create or replace function public.reconcile_stripe_subscription_state(
  p_expected_event_id text,
  p_customer_id text,
  p_subscription_id text,
  p_price_id text,
  p_status text,
  p_current_period_end timestamptz,
  p_cancel_at_period_end boolean,
  p_event_id text,
  p_event_created bigint
)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_current_event_id text;
  v_current_event_created bigint;
begin
  select last_event_id, last_event_created
    into v_current_event_id, v_current_event_created
    from public.subscriptions
    where stripe_customer_id = p_customer_id
    for update;
  if not found or v_current_event_id = p_event_id or v_current_event_created > p_event_created then
    return false;
  end if;
  if v_current_event_id is distinct from p_expected_event_id then
    raise exception 'stripe_subscription_changed: fetch the current subscription again'
      using errcode = '40001';
  end if;
  return public.apply_stripe_subscription_state(
    null, p_customer_id, p_subscription_id, p_price_id, p_status,
    p_current_period_end, p_cancel_at_period_end, p_event_id, p_event_created
  );
end;
$$;

revoke all on function public.reconcile_stripe_subscription_state(
  text, text, text, text, text, timestamptz, boolean, text, bigint
) from public, anon, authenticated;
grant execute on function public.reconcile_stripe_subscription_state(
  text, text, text, text, text, timestamptz, boolean, text, bigint
) to service_role;
