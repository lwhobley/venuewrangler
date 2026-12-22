-- 20261215200000 revoked inventory_start_count from authenticated as cleanup, but every published
-- iOS build before 1.13.1 (10) still calls it, so starting a count failed on those phones. The
-- function checks the caller is a manager of the venue itself. Keep the grant until those builds
-- are retired; current builds use inventory_start_count_once.
grant execute on function public.inventory_start_count(uuid, text, uuid, uuid, uuid, text)
  to authenticated;
