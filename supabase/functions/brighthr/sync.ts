// One BrightHR sync pass for one venue connection. Runs with the service client only.
//
// 1. Employees: upsert the full, validated directory (any malformed record fails the run before
//    anything is pruned); remove unlinked ones BrightHR no longer returns. Linked employees are
//    kept, since deleting one would cascade its link. An empty directory never wipes rows.
// 2. External references: write the linked member's id back to BrightHR where it differs.
// 3. Absences (-30d..+180d) and clockings (-14d..+1d) for linked employees only, least recently
//    synced first, within a time budget; stale rows in each fetched window are removed. The two
//    are saved independently, and an unreadable clocking is skipped (the run is then partial).
// 4. Prune: data for unlinked employees, and anything older than the 90 day retention window.
import type { SupabaseClient } from "@supabase/supabase-js";
import { decryptToken } from "../_shared/crypto.ts";
import { BrightHrClient, BrightHrError, type BrightHrClientOptions } from "../_shared/brighthr.ts";

export type SyncTrigger = "connect" | "manual" | "scheduled";

const SYNC_INTERVAL_MS = 30 * 60 * 1000;
const RETRY_SOON_MS = 5 * 60 * 1000;
const CREDENTIAL_ERROR_BACKOFF_MS = 6 * 60 * 60 * 1000;
const RETENTION_DAYS = 90;
const DEFAULT_TIME_BUDGET_MS = 100_000;
const UPSERT_CHUNK = 500;
const MAPPING_PAGE_SIZE = 250;

type EmployeeMapping = {
  external_employee_id: string;
  staff_id: string;
  external_reference_synced_at: string | null;
  data_synced_at: string | null;
};

export interface SyncResult {
  status: "succeeded" | "partial" | "failed";
  employees: number;
  absences: number;
  clockings: number;
  errorCode: string | null;
}

function isoDate(ms: number): string {
  return new Date(ms).toISOString().slice(0, 10);
}

function userFacingError(code: string): string | null {
  if (code.startsWith("external_reference_")) {
    return code === "external_reference_conflict"
      ? "BrightHR refused an external reference because another employee already uses it. Check the employee links."
      : "Could not update an employee's external reference in BrightHR. Sync will retry.";
  }
  switch (code) {
    case "time_budget_exhausted":
      return null; // Large roster: the next run continues with the remaining employees.
    case "invalid_credentials":
      return "BrightHR rejected the Client ID or Secret. Create a new secret in BrightHR and reconnect.";
    case "forbidden":
      return "The BrightHR API application does not have access to this data.";
    case "clockings_forbidden":
      return "BrightHR did not allow access to clock-ins, so only absences are synced. Check the API application's permissions in BrightHR.";
    case "clockings_incomplete":
      return "Some BrightHR clock-ins could not be read, so clock-ins may be incomplete.";
    case "rate_limited":
      return "BrightHR is rate limiting requests. Sync will retry shortly.";
    default:
      return "Could not reach BrightHR. Sync will retry shortly.";
  }
}

async function upsertChunks(
  admin: SupabaseClient,
  table: string,
  rows: Record<string, unknown>[],
  onConflict: string,
): Promise<void> {
  for (let i = 0; i < rows.length; i += UPSERT_CHUNK) {
    const { error } = await admin.from(table).upsert(rows.slice(i, i + UPSERT_CHUNK), { onConflict });
    if (error) throw error;
  }
}

async function listMappings(admin: SupabaseClient, connectionId: string): Promise<EmployeeMapping[]> {
  const mappings: EmployeeMapping[] = [];
  let cursor: string | undefined;
  for (;;) {
    let query = admin.from("brighthr_employee_mappings")
      .select("external_employee_id, staff_id, external_reference_synced_at, data_synced_at")
      .eq("connection_id", connectionId)
      .order("external_employee_id")
      .limit(MAPPING_PAGE_SIZE);
    if (cursor !== undefined) query = query.gt("external_employee_id", cursor);
    const { data, error } = await query;
    if (error) throw error;
    if (!data?.length) break;
    mappings.push(...data);
    cursor = data[data.length - 1].external_employee_id;
  }
  return mappings.sort((a, b) =>
    (a.data_synced_at ?? "").localeCompare(b.data_synced_at ?? "")
  );
}

export async function syncConnection(
  admin: SupabaseClient,
  connectionId: string,
  trigger: SyncTrigger,
  opts: {
    encryptionKey: string;
    leaseUntil: string;
    clientOptions?: Partial<BrightHrClientOptions>;
    timeBudgetMs?: number;
    now?: () => number;
  },
): Promise<SyncResult> {
  const now = opts.now ?? Date.now;
  const startedAt = now();
  const budget = opts.timeBudgetMs ?? DEFAULT_TIME_BUDGET_MS;
  const result: SyncResult = { status: "succeeded", employees: 0, absences: 0, clockings: 0, errorCode: null };

  const { data: connection, error: connectionError } = await admin
    .from("brighthr_connections")
    .select("id, venue_id, client_id, encrypted_client_secret, venues(timezone)")
    .eq("id", connectionId)
    .eq("sync_lease_until", opts.leaseUntil)
    .maybeSingle();
  if (connectionError) throw connectionError;
  if (!connection) return { ...result, status: "failed", errorCode: "not_found" };

  const venueId = connection.venue_id as string;
  const venue = connection.venues as { timezone?: string } | { timezone?: string }[] | null;
  const venueTimeZone = (Array.isArray(venue) ? venue[0]?.timezone : venue?.timezone) ?? "UTC";

  const { data: run, error: runError } = await admin
    .from("brighthr_sync_runs")
    .insert({ connection_id: connectionId, trigger })
    .select("id")
    .single();

  const markPartial = (code: string) => {
    result.status = "partial";
    // The first problem is reported, except that a refusal of the whole connection outranks it.
    if (!result.errorCode || code === "forbidden") result.errorCode = code;
  };

  try {
    if (runError) throw runError;
    const clientSecret = await decryptToken(connection.encrypted_client_secret as string, opts.encryptionKey, {
      venueId,
      provider: "brighthr",
    });
    const client = new BrightHrClient({
      ...opts.clientOptions,
      clientId: connection.client_id as string,
      clientSecret,
    });

    // 1. Employee directory.
    const employees = await client.listEmployees();
    const syncedAt = new Date(now()).toISOString();
    await upsertChunks(
      admin,
      "brighthr_employees",
      employees.map((e) => ({
        connection_id: connectionId,
        external_employee_id: e.externalEmployeeId,
        given_name: e.givenName,
        family_name: e.familyName,
        email: e.email,
        job_title: e.jobTitle,
        employment_start: e.employmentStart,
        employment_end: e.employmentEnd,
        external_reference: e.externalReference,
        synced_at: syncedAt,
      })),
      "connection_id,external_employee_id",
    );
    result.employees = employees.length;

    // 2 + 3. Linked employees. Prune stale unlinked directory entries atomically in SQL
    // under the sync lease so a concurrent /link call cannot be cascade-deleted.
    if (employees.length > 0) {
      const { error: pruneEmpError } = await admin.rpc("prune_brighthr_stale_employees", {
        p_connection_id: connectionId,
        p_lease_until: opts.leaseUntil,
        p_synced_at: syncedAt,
      });
      if (pruneEmpError) throw pruneEmpError;
    }

    const allMappings = await listMappings(admin, connectionId);

    const referenceById = new Map(employees.map((e) => [e.externalEmployeeId, e.externalReference]));
    // Only employees in this snapshot are written back to or fetched from BrightHR.
    const mappings = allMappings.filter((m) => referenceById.has(m.external_employee_id));

    for (const mapping of mappings) {
      if (now() - startedAt > budget) {
        markPartial("time_budget_exhausted");
        break;
      }
      const { external_employee_id: employeeId, staff_id: staffId } = mapping;
      if (referenceById.get(employeeId) === staffId && mapping.external_reference_synced_at) continue;
      try {
        await client.setExternalReference(employeeId, staffId);
        const { error: mappingRefError } = await admin.from("brighthr_employee_mappings")
          .update({ external_reference_synced_at: new Date(now()).toISOString() })
          .eq("connection_id", connectionId).eq("external_employee_id", employeeId).eq("staff_id", staffId);
        if (mappingRefError) throw mappingRefError;
        const { error: employeeRefError } = await admin.from("brighthr_employees")
          .update({ external_reference: staffId })
          .eq("connection_id", connectionId).eq("external_employee_id", employeeId);
        if (employeeRefError) throw employeeRefError;
      } catch (error) {
        if (error instanceof BrightHrError && error.code === "invalid_credentials") throw error;
        markPartial(error instanceof BrightHrError ? `external_reference_${error.code}` : "external_reference_failed");
      }
    }

    const today = now();
    const absenceFrom = isoDate(today - 30 * 86_400_000);
    const absenceTo = isoDate(today + 180 * 86_400_000);
    const clockingFrom = isoDate(today - 14 * 86_400_000);
    const clockingTo = isoDate(today + 86_400_000);

    const employeeFailed = (error: unknown) => {
      if (error instanceof BrightHrError && error.code === "invalid_credentials") throw error;
      console.error("brighthr: employee data sync failed", error instanceof BrightHrError ? error.code : error);
      markPartial(error instanceof BrightHrError ? error.code : "employee_sync_failed");
    };

    const syncAbsences = async (employeeId: string): Promise<string> => {
      const absences = await client.listAbsences(employeeId, absenceFrom, absenceTo);
      const rowSyncedAt = new Date(now()).toISOString();
      await upsertChunks(admin, "brighthr_absences", absences.map((a) => ({
        connection_id: connectionId,
        external_absence_id: a.externalAbsenceId,
        external_employee_id: employeeId,
        absence_type: a.absenceType,
        display_name: a.displayName,
        start_date: a.startDate,
        start_part: a.startPart,
        end_date: a.endDate,
        end_part: a.endPart,
        duration_days: a.durationDays,
        duration_minutes: a.durationMinutes,
        synced_at: rowSyncedAt,
      })), "connection_id,external_absence_id");
      result.absences += absences.length;

      // Anything in the fetched window that BrightHR did not return again was cancelled/removed.
      const { error } = await admin.from("brighthr_absences").delete()
        .eq("connection_id", connectionId).eq("external_employee_id", employeeId)
        .lte("start_date", absenceTo).gte("end_date", absenceFrom)
        .lt("synced_at", rowSyncedAt);
      if (error) throw error;
      return rowSyncedAt;
    };

    const syncClockings = async (employeeId: string): Promise<string> => {
      const { clockings, complete } = await client.listClockings(employeeId, clockingFrom, clockingTo, venueTimeZone);
      const rowSyncedAt = new Date(now()).toISOString();
      await upsertChunks(admin, "brighthr_clockings", clockings.map((c) => ({
        connection_id: connectionId,
        external_clocking_id: c.externalClockingId,
        external_employee_id: employeeId,
        clock_in_at: c.clockInAt,
        clock_out_at: c.clockOutAt,
        start_time_zone: c.startTimeZone,
        end_time_zone: c.endTimeZone,
        break_periods: c.breakPeriods,
        synced_at: rowSyncedAt,
      })), "connection_id,external_clocking_id");
      result.clockings += clockings.length;

      // An unreadable record may be one already stored, so nothing is removed on its account.
      if (!complete) {
        markPartial("clockings_incomplete");
        return rowSyncedAt;
      }
      const { error } = await admin.from("brighthr_clockings").delete()
        .eq("connection_id", connectionId).eq("external_employee_id", employeeId)
        .gte("clock_in_at", `${clockingFrom}T00:00:00Z`).lt("clock_in_at", `${clockingTo}T00:00:00Z`)
        .lt("synced_at", rowSyncedAt);
      if (error) throw error;
      return rowSyncedAt;
    };

    for (const { external_employee_id: employeeId, staff_id: staffId } of mappings) {
      if (now() - startedAt > budget) {
        markPartial("time_budget_exhausted");
        break;
      }
      // Saved independently: BrightHR grants absences and clock-ins separately, so failing to read
      // one must not discard the other.
      let savedAt: string | null = null;
      try {
        savedAt = await syncAbsences(employeeId);
      } catch (error) {
        employeeFailed(error);
      }
      try {
        savedAt = await syncClockings(employeeId);
      } catch (error) {
        // Not a credential problem: this application was only refused the clock-in data.
        if (error instanceof BrightHrError && error.code === "forbidden") markPartial("clockings_forbidden");
        else employeeFailed(error);
      }
      if (!savedAt) continue;
      // Also after half a sync, so an employee whose clock-ins always fail does not stay at the
      // front of the queue and use up the time budget of those behind them.
      const { error: updateMappingError } = await admin.from("brighthr_employee_mappings")
        .update({ data_synced_at: savedAt })
        .eq("connection_id", connectionId).eq("external_employee_id", employeeId)
        .eq("staff_id", staffId);
      if (updateMappingError) employeeFailed(updateMappingError);
    }

    // 4. Prune unlinked and expired data via the lease-fenced SQL RPC (no string-interpolated
    // PostgREST filters, and checks live employee links in the database).
    const retentionCutoff = isoDate(today - RETENTION_DAYS * 86_400_000);
    const { error: pruneError } = await admin.rpc("prune_brighthr_sync_cache", {
      p_connection_id: connectionId,
      p_lease_until: opts.leaseUntil,
      p_cutoff: retentionCutoff,
    });
    if (pruneError) throw pruneError;
  } catch (error) {
    result.status = "failed";
    const pgCode = typeof error === "object" && error !== null && "code" in error
      ? (error as { code?: unknown }).code
      : undefined;
    result.errorCode = error instanceof BrightHrError
      ? error.code
      : pgCode === "55000"
      ? "lease_lost"
      : "internal_error";
    if (!(error instanceof BrightHrError)) console.error("brighthr: sync failed", error);
  }

  const finishedAt = new Date(now()).toISOString();
  if (run?.id) {
    const { error } = await admin.from("brighthr_sync_runs").update({
      status: result.status,
      employees_synced: result.employees,
      absences_synced: result.absences,
      clockings_synced: result.clockings,
      error_code: result.errorCode,
      finished_at: finishedAt,
    }).eq("id", run.id);
    if (error) {
      console.error("brighthr: could not save sync run", error.code);
      if (result.status === "succeeded") markPartial("sync_run_write_failed");
    }
  }
  const credentialFailure = result.errorCode === "invalid_credentials" || result.errorCode === "forbidden";
  // Neither clock-in problem is fixed by retrying sooner, and the rest of the sync worked.
  const nextSyncMs = result.status === "succeeded" ||
      result.errorCode === "clockings_forbidden" || result.errorCode === "clockings_incomplete"
    ? SYNC_INTERVAL_MS
    : credentialFailure
    ? CREDENTIAL_ERROR_BACKOFF_MS
    : result.errorCode === "time_budget_exhausted"
    ? RETRY_SOON_MS
    : RETRY_SOON_MS * 3;

  // Fence on our exact sync_lease_until so a slow worker whose lease expired cannot clear or
  // overwrite a newer worker's lease.
  const { error: finishConnError } = await admin.from("brighthr_connections").update({
    status: credentialFailure ? "error" : "connected",
    last_sync_at: finishedAt,
    last_sync_status: result.status,
    last_error: result.status === "succeeded" || !result.errorCode ? null : userFacingError(result.errorCode),
    next_sync_at: new Date(now() + nextSyncMs).toISOString(),
    sync_lease_until: null,
  })
    .eq("id", connectionId)
    .eq("sync_lease_until", opts.leaseUntil);
  if (finishConnError) {
    console.error("brighthr: failed to finalize connection status", finishConnError);
  }

  if (run?.id) {
    const { error: finishRunError } = await admin.from("brighthr_sync_runs").update({
      status: result.status,
      employees_synced: result.employees,
      absences_synced: result.absences,
      clockings_synced: result.clockings,
      error_code: result.errorCode,
      finished_at: finishedAt,
    }).eq("id", run.id);
    if (finishRunError) {
      console.error("brighthr: failed to finalize sync run", finishRunError);
    }
  }

  return result;
}
