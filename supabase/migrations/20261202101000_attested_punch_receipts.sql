-- A receipt ties an attested punch to its consumed nonce and exact signed payload.
-- Store only the entry reference. The existing nonce cleanup also removes receipts.
alter table public.punch_nonces
  add column receipt_request_hash text check (char_length(receipt_request_hash) = 64),
  add column receipt_entry_id uuid references public.time_entries(id) on delete set null;

create index punch_nonces_receipt_entry_idx
  on public.punch_nonces (receipt_entry_id) where receipt_entry_id is not null;

create function public.read_attested_punch_receipt(
  p_user_id uuid, p_nonce_hash text, p_request_hash text
)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select to_jsonb(e)
  from public.punch_nonces n
  join public.time_entries e on e.id = n.receipt_entry_id and e.user_id = n.user_id
  where n.user_id = p_user_id and n.nonce_hash = p_nonce_hash
    and n.receipt_request_hash = p_request_hash
    and n.expires_at > now() - interval '1 day'
    and exists (
      select 1 from public.memberships m
      where m.user_id = p_user_id and m.organization_id = e.organization_id
        and (m.venue_id = e.venue_id or m.venue_id is null)
    );
$$;

create function public.record_attested_punch_with_receipt(
  p_user_id uuid, p_venue_id uuid, p_kind text, p_lat double precision,
  p_lng double precision, p_accuracy_m double precision, p_mocked boolean,
  p_attested boolean, p_nonce_hash text, p_request_hash text, p_shift_id uuid default null
)
returns public.time_entries
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_entry public.time_entries;
begin
  perform 1 from public.punch_nonces n
  where n.user_id = p_user_id and n.nonce_hash = p_nonce_hash
    and n.consumed_at is not null and n.receipt_request_hash is null
  for update;
  if not found or p_request_hash is null then
    raise exception 'punch nonce unavailable' using errcode = '22023';
  end if;

  v_entry := public.record_attested_punch(
    p_user_id, p_venue_id, p_kind, p_lat, p_lng, p_accuracy_m, p_mocked, p_attested, p_shift_id
  );
  update public.punch_nonces
  set receipt_request_hash = p_request_hash, receipt_entry_id = v_entry.id
  where nonce_hash = p_nonce_hash;
  return v_entry;
end;
$$;

revoke all on function public.read_attested_punch_receipt(uuid, text, text)
  from public, anon, authenticated;
grant execute on function public.read_attested_punch_receipt(uuid, text, text) to service_role;
revoke all on function public.record_attested_punch_with_receipt(
  uuid, uuid, text, double precision, double precision, double precision, boolean, boolean, text, text, uuid
) from public, anon, authenticated;
grant execute on function public.record_attested_punch_with_receipt(
  uuid, uuid, text, double precision, double precision, double precision, boolean, boolean, text, text, uuid
) to service_role;
