// One Toast labor sync pass for one venue connection. Runs with the service client only.
//
// 1. Employees: upsert the full directory (names and email only).
// 2. Auto-link: exact, unambiguous email matches between unlinked Toast employees and venue members.
// 3. Time entries (hours only): clock-ins from the last 30 days up to tomorrow, upserted; rows in
//    that window that Toast no longer returns (deleted or edited out) are removed.
// The connection's lease fences every write to the connection row, so a slow worker whose lease
// expired cannot overwrite a newer worker's result.
import type { SupabaseClient } from "@supabase/supabase-js";
import { decryptToken } from "../_shared/crypto.ts";
import { ToastClient, ToastError, type ToastUserAccessType } from "../_shared/toast.ts";

const WINDOW_DAYS = 30;
const UPSERT_CHUNK = 500;

export interface ToastSyncResult {
  status: "succeeded" | "failed";
  employees: number;
  timeEntries: number;
  autoLinked: number;
  errorCode: string | null;
}

function userFacingError(code: string): string {
  switch (code) {
    case "invalid_credentials":
      return "Toast rejected the stored credentials. Reconnect Toast with new credentials.";
    case "forbidden":
      return "The Toast API client does not have access to labor data.";
    default:
      return "Could not read from Toast. Sync will retry.";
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

export async function syncToastConnection(
  admin: SupabaseClient,
  connectionId: string,
  opts: {
    encryptionKey: string;
    leaseUntil: string;
    now?: () => number;
    makeClient?: (options: ConstructorParameters<typeof ToastClient>[0]) => Pick<ToastClient, "listEmployees" | "listTimeEntries">;
  },
): Promise<ToastSyncResult> {
  const now = opts.now ?? Date.now;
  const result: ToastSyncResult = { status: "succeeded", employees: 0, timeEntries: 0, autoLinked: 0, errorCode: null };

  const { data: connection, error: connectionError } = await admin
    .from("toast_connections")
    .select("id, venue_id, api_hostname, client_id, user_access_type, restaurant_guid, encrypted_client_secret")
    .eq("id", connectionId)
    .eq("sync_lease_until", opts.leaseUntil)
    .maybeSingle();
  if (connectionError) throw connectionError;
  if (!connection) return { ...result, status: "failed", errorCode: "not_found" };

  try {
    const clientSecret = await decryptToken(connection.encrypted_client_secret as string, opts.encryptionKey, {
      venueId: connection.venue_id as string,
      provider: "toast",
    });
    const clientOptions = {
      hostname: connection.api_hostname as string,
      clientId: connection.client_id as string,
      clientSecret,
      userAccessType: connection.user_access_type as ToastUserAccessType,
      restaurantGuid: connection.restaurant_guid as string,
    };
    const client = opts.makeClient ? opts.makeClient(clientOptions) : new ToastClient(clientOptions);

    // 1. Employee directory.
    const employees = await client.listEmployees();
    const employeesSyncedAt = new Date(now()).toISOString();
    await upsertChunks(
      admin,
      "toast_employees",
      employees.map((e) => ({
        connection_id: connectionId,
        employee_guid: e.guid,
        first_name: e.firstName,
        last_name: e.lastName,
        chosen_name: e.chosenName,
        email: e.email,
        deleted: e.deleted,
        synced_at: employeesSyncedAt,
      })),
      "connection_id,employee_guid",
    );
    result.employees = employees.length;

    // 2. Exact-email auto links. Best effort: a failure here never fails the sync.
    const { data: linked, error: linkError } = await admin.rpc("toast_auto_link", { p_connection_id: connectionId });
    if (linkError) {
      console.error("toast: auto-link failed", linkError.code);
    } else if (typeof linked === "number") {
      result.autoLinked = linked;
    }

    // 3. Time entries.
    const windowEnd = new Date(now() + 86_400_000);
    const windowStart = new Date(now() - WINDOW_DAYS * 86_400_000);
    const entries = await client.listTimeEntries(windowStart, windowEnd);
    const entriesSyncedAt = new Date(now()).toISOString();
    await upsertChunks(
      admin,
      "toast_time_entries",
      entries.map((e) => ({
        connection_id: connectionId,
        time_entry_guid: e.guid,
        employee_guid: e.employeeGuid,
        business_date: e.businessDate,
        clock_in_at: e.clockInAt,
        clock_out_at: e.clockOutAt,
        regular_hours: e.regularHours,
        overtime_hours: e.overtimeHours,
        break_minutes: e.breakMinutes,
        auto_clocked_out: e.autoClockedOut,
        synced_at: entriesSyncedAt,
      })),
      "connection_id,time_entry_guid",
    );
    result.timeEntries = entries.length;

    // Anything in the fetched window that Toast did not return again was deleted or edited out.
    const { error: pruneError } = await admin.from("toast_time_entries").delete()
      .eq("connection_id", connectionId)
      .gte("clock_in_at", windowStart.toISOString())
      .lte("clock_in_at", windowEnd.toISOString())
      .lt("synced_at", entriesSyncedAt);
    if (pruneError) throw pruneError;
  } catch (error) {
    result.status = "failed";
    result.errorCode = error instanceof ToastError ? error.code : "internal_error";
    if (!(error instanceof ToastError)) console.error("toast: sync failed", error);
  }

  const credentialFailure = result.errorCode === "invalid_credentials" || result.errorCode === "forbidden";
  const finishedAt = new Date(now()).toISOString();
  // Fence on our exact lease so a worker whose lease expired cannot clear a newer worker's lease.
  const { error: finishError } = await admin.from("toast_connections").update({
    status: credentialFailure ? "error" : "connected",
    last_sync_at: finishedAt,
    last_sync_status: result.status,
    last_error: result.status === "succeeded" || !result.errorCode ? null : userFacingError(result.errorCode),
    sync_lease_until: null,
  })
    .eq("id", connectionId)
    .eq("sync_lease_until", opts.leaseUntil);
  if (finishError) console.error("toast: failed to finalize connection status", finishError);

  return result;
}
