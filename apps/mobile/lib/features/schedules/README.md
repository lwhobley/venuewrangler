# features/schedules

Shift scheduling + swaps, backed by `supabase/migrations/20261002120000_schedules_schema.sql`
and `20261002160000_shift_swaps_schema.sql`.

- `domain/shift.dart` — `Shift`, `ShiftStatus`, `ShiftSwap`, `ShiftSwapStatus`.
- `data/schedules_repository.dart` — `SchedulesRepository` interface + Supabase
  implementation: `fetchShiftsForVenue`, `createShift`, `deleteShift`, plus
  `fetchSwapsForVenue`/`requestSwap`/`acceptSwap`/`cancelSwap`/`declineSwap`.
- `application/schedules_providers.dart` — repository + shifts/swaps-for-venue providers.
- `presentation/schedule_list_screen.dart` — routed at `/schedules`: lists shifts for the
  active venue (every venue member can view; only a manager tier can create/delete, per RLS),
  with a manual "Add shift" dialog and a "Suggest coverage" action that calls
  `AiRepository.suggestScheduling` and turns each suggestion into a prefilled "Add shift"
  dialog — the suggestion is never applied directly, satisfying the manual-fallback
  requirement in `features/ai/README.md` by construction.

  Removing a shift calls the server-side `remove_or_cancel_shift` RPC. Local drafts are
  deleted; shifts with POS mapping history are retained as cancelled so a later schedule
  publication can send the provider cancellation.

  Shift swaps appear as a "Swap requests" section above the shift list. A shift's current
  assignee gets a swap icon on their own tile to request one (open to anyone, or targeted —
  targeting isn't exposed in the UI yet, only in the repository). Swaps need a manager's
  approval (`20261209150000_shift_swap_approval_and_notifications.sql`):
  - Another venue member taps "Take shift" (status `claimed`); the shift does not move yet,
    and overlapping claims are refused.
  - Managers see Approve / Reject on a claimed swap, with a warning when the person taking it
    has never worked that role at the venue. Approve sets `accepted`; Reject reopens it.
  - The claimer can Withdraw; the requester can Cancel at any point before approval.
  - Notifications (kind `shift_swap`, opens Schedule): a new swap goes to teammates who have
    worked that role here (all venue staff otherwise), a claim to the managers and the
    requester, and approval/rejection/withdrawal/cancellation to whoever is affected.
  Approval is the only path that changes who a shift is assigned to, and it goes through a
  database trigger (`apply_accepted_shift_swap`) — the app never writes `shifts.staff_id`
  directly for a swap.

**Not implemented yet:** any notion of a staff member seeing only their own shifts — every
venue member currently sees the whole schedule, same breadth as `features/tasks`.
