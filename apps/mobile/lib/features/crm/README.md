# CRM Feature

Port of legacy NestJS `crm` module (`packages/api/src/modules/crm/`) — leads, BEOs (banquet
event orders), contracts, and a pipeline forecast — to Supabase + Flutter.

## Architecture

- **Database** (`supabase/migrations/20261003002000_crm_schema.sql`):
  - `public.crm_leads`: venue-scoped, a 9-value status enum (new/contacted/.../won/lost/...),
    soft-deletable, assignable to a venue member. A trigger logs every status change to
    `crm_activity_log` automatically, so the audit trail can't be skipped by writing around the
    app layer (legacy's activity log is a best-effort app-layer side effect; this is a trigger).
  - `public.crm_notes`: immutable once created (no update/delete policy), same as legacy.
  - `public.crm_beos`: confirming one with an `event_date` transactionally syncs a real
    `public.reservations` row via a `beo_id` FK, and rolls the whole update back if the venue's
    time slot is already held by another confirmed event/BEO — cancelling releases it. This
    replaces legacy's string-tag pseudo-FK (`tags: ['beo:<id>']`) with a real, unique,
    nullable FK, the single highest-value fix flagged in the legacy audit (a tags[] array isn't
    something an RLS policy can cheaply join through). **No deposit tracking**: Stripe is used
    only for the platform app-subscription (see `features/billing`), never for BEO deposits —
    there is no Stripe Connect / connected-account flow in this app, so the deposit due/paid/
    waived columns and the `waive_beo_deposit` RPC that used to live here were removed rather
    than left half-functional with no way to ever collect one.
  - `public.crm_contracts`: once a contract carries a client signature (partial or full), its
    terms are frozen and the only legal next status is `cancelled` or `disputed`, apart from
    recording the remaining signature through `record_contract_signature`. This holds after it
    is disputed or cancelled too, so the terms can never change under a signature. The status
    menu offers only what the database accepts. Lead status is not restricted, and a BEO only
    needs a date to be confirmed.
  - `public.crm_activity_log`: written only by triggers/RPCs, never directly by a client insert.
  - `public.email_templates`: CRUD, `{{var}}` substitution done server-side via
    `render_email_template` (RPC), matching legacy's `CrmTemplateService` variable set exactly.
  - RPCs: `crm_pipeline_forecast`, `crm_source_roi`, `crm_stale_leads` (read-only aggregates,
    legacy's STAGE_PROBABILITY weights copied verbatim), `convert_beo_to_contract` (idempotent —
    a second call on an already-converted BEO returns the existing contract rather than
    duplicating it, matching legacy's explicit double-click fix). A draft contract follows later
    changes to its BEO until it is sent.
- **RLS**: manager-tier only (`venue_manager`/`organization_owner`/`organization_admin`) on
  every table, matching legacy's `canManageVenue` gate on every CRM endpoint including reads —
  staff/supervisor get nothing, not even a read policy.
- **BEO charges** (`supabase/migrations/20261007160000_crm_beo_charges.sql`): itemized
  amounts for food, beverage, room, service, tax, discount, or other charges. Each row
  must match its BEO's venue through a composite foreign key, and manager-tier RLS
  protects reads and writes. Discounts subtract from the recorded total. The food and
  beverage minimum is shown separately because it is a commitment, not another charge.

## Not built here (documented gap, not silently skipped)

- **Resend email delivery** (BEO emails, template sends): no Resend integration exists anywhere
  in this rebuild yet.
- The legacy public leads webhook does **not** feed this module — it writes to `public.guests`
  (a separate, already-ported concept). Confirmed from reading the legacy code, not assumed.

## Flutter

`presentation/crm_screen.dart` — a 4-tab screen (Leads / BEOs / Contracts / Forecast).
The BEO tab opens `presentation/crm_beo_detail_screen.dart`, which displays the order's
event, menu, instructions, and itemized charges. Managers can add and remove charge
lines there, and edit the order's details (`presentation/crm_beo_edit_dialog.dart`), which is
how an undated BEO gets the date it needs before it can be confirmed; tax and service amounts must be entered explicitly rather than inferred.
`presentation/crm_lead_detail_screen.dart` — a lead's notes and activity trail, plus inline
status change. Both rely entirely on RLS for authorization, same as every other feature in this
app — no client-side role check duplicates what the database already enforces.
