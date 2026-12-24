// One Toast labor sync pass for one venue connection, started by a manager (toast /sync) or every
// hour (toast-dispatch). Runs with the service client only.
//
// The sync never creates people. Only Toast employees who worked in the last 30 days AND match
// someone already in the app are kept (public.toast_apply_roster decides the match: an existing
// link, or a unique exact email or full-name match). Everyone else is dropped, and anyone stored
// earlier who stopped working or stopped matching is removed with their hours.
// 1. Read the Toast directory and the last 30 days of clock-ins (in memory only).
//    A stored entry that is missing is looked up by itself: it was deleted, or its clock-in was
//    moved out of the window. So is an employee the directory left out.
// 2. Keep the employees who worked in those 30 days, archived in Toast or not (their hours still
//    count); the database keeps only those who match a member (names and email only). An empty
//    snapshot is sent as it is: the database leaves the stored roster alone in that case.
// 3. Time entries (hours, plus the wage, tips and sales Toast attributes to each entry, which are
//    managers-only) are replaced only when the snapshot accounts for every previously
//    synced entry in the window, including explicit deletions.
// The connection's lease fences every write to the connection row, so a slow worker whose lease
// expired cannot overwrite a newer worker's result.
import type { SupabaseClient } from "@supabase/supabase-js";
import { decryptToken } from "../_shared/crypto.ts";
import { ToastClient, ToastError, type ToastUserAccessType } from "../_shared/toast.ts";

/** Days of clock-ins fetched. An employee with no clock-in in this many days is dropped from the app. */
const WINDOW_DAYS = 30;
const DAY = 86_400_000;
/** More gaps than this is an incomplete answer from Toast, not a few edited punches. */
const MAX_LOOKUPS = 25;
/** Rows read at a time; the API returns at most 1,000. */
const PAGE = 500;

export type ToastSyncClient = Pick<ToastClient, "listEmployees" | "listTimeEntries" | "getTimeEntry">;

export interface ToastSyncResult {
  status: "succeeded" | "partial" | "failed";
  /** People kept: recently active and already in the app. */
  employees: number;
  /** Recently active Toast employees dropped because nobody in the app matches them. */
  unmatched: number;
  timeEntries: number;
  errorCode: string | null;
}

function userFacingError(code: string): string {
  switch (code) {
    case "invalid_credentials":
      return "Toast rejected the stored credentials. Reconnect Toast with new credentials.";
    case "forbidden":
      return "The Toast API client does not have access to labor data.";
    default:
      return "Could not read from Toast. Try again shortly.";
  }
}

/** The lookup's answer, or undefined when Toast has none; the sync then treats the gap as unexplained. */
async function optional<T>(lookup: Promise<T>): Promise<T | undefined> {
  try {
    return await lookup;
  } catch (error) {
    if (error instanceof ToastError) return undefined;
    throw error;
  }
}

export async function syncToastConnection(
  admin: SupabaseClient,
  connectionId: string,
  opts: {
    encryptionKey: string;
    leaseUntil: string;
    now?: () => number;
    makeClient?: (options: ConstructorParameters<typeof ToastClient>[0]) => ToastSyncClient;
  },
): Promise<ToastSyncResult> {
  const now = opts.now ?? Date.now;
  const result: ToastSyncResult = { status: "succeeded", employees: 0, unmatched: 0, timeEntries: 0, errorCode: null };

  try {
    const { data: connection, error: connectionError } = await admin
      .from("toast_connections")
      .select("id, venue_id, api_hostname, client_id, user_access_type, restaurant_guid, encrypted_client_secret")
      .eq("id", connectionId)
      .eq("sync_lease_until", opts.leaseUntil)
      .maybeSingle();
    if (connectionError) throw connectionError;
    if (!connection) return { ...result, status: "failed", errorCode: "not_found" };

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

    // 1. Directory and clock-ins, in memory only.
    const directory = await client.listEmployees();
    const end = now();
    const start = end - WINDOW_DAYS * DAY;
    // Toast's end is exclusive. Fetch two adjacent intervals under one month,
    // and reject inconsistent snapshots before allowing any destructive writes.
    const allEntries = [];
    const seen = new Set<string>();
    const deletedIds = new Set<string>();
    for (let from = start; from < end; from += 15 * DAY) {
      const to = Math.min(end, from + 15 * DAY);
      const page = await client.listTimeEntries(new Date(from), new Date(to), deletedIds);
      for (const entry of page) {
        const time = Date.parse(entry.clockInAt);
        if (!(time >= from && time < to) || seen.has(entry.guid)) throw new ToastError("bad_response");
        seen.add(entry.guid);
        allEntries.push(entry);
      }
    }

    for (const id of deletedIds) {
      if (seen.has(id)) throw new ToastError("bad_response");
    }

    // An entry stored earlier that did not come back would block the whole sync, so ask about it.
    // One that cannot be explained this way is left for the database to refuse.
    const missing: string[] = [];
    for (let offset = 0;; offset += PAGE) {
      const { data: stored, error: storedError } = await admin
        .from("toast_time_entries")
        .select("time_entry_guid")
        .eq("connection_id", connectionId)
        .gte("clock_in_at", new Date(start).toISOString())
        .lt("clock_in_at", new Date(end).toISOString())
        .order("time_entry_guid")
        .range(offset, offset + PAGE - 1);
      if (storedError) throw storedError;
      for (const { time_entry_guid: guid } of stored) {
        if (!seen.has(guid) && !deletedIds.has(guid)) missing.push(guid);
      }
      if (stored.length < PAGE) break;
    }
    if (missing.length <= MAX_LOOKUPS) {
      for (const guid of missing) {
        const entry = await optional(client.getTimeEntry(guid));
        if (entry === null) deletedIds.add(guid);
        else if (entry) allEntries.push(entry);
      }
    }

    // 2. Only people who worked in the window are candidates; the database keeps those already in the app.
    const activeGuids = new Set(allEntries.map((e) => e.employeeGuid));
    const known = new Set(directory.map((e) => e.guid));
    const unlisted = [...activeGuids].filter((guid) => !known.has(guid));
    if (unlisted.length > 0 && unlisted.length <= MAX_LOOKUPS) {
      const found = await optional(client.listEmployees(unlisted));
      directory.push(...(found ?? []).filter((e) => unlisted.includes(e.guid)));
    }
    const candidates = directory.filter((e) => activeGuids.has(e.guid));
    // Never silently discard a time entry just because Toast omitted its employee.
    // The RPC checks both sets before applying any roster changes.
    const { data, error } = await admin.rpc("toast_apply_snapshot", {
      p_lease_until: opts.leaseUntil,
      p_from: new Date(start).toISOString(),
      p_to: new Date(end).toISOString(),
      p_connection_id: connectionId,
      p_employees: candidates.map((e) => ({
        guid: e.guid,
        first_name: e.firstName,
        last_name: e.lastName,
        chosen_name: e.chosenName,
        email: e.email,
        deleted: e.deleted,
      })),
      p_entries: [
        ...allEntries.map((e) => ({
          time_entry_guid: e.guid,
          employee_guid: e.employeeGuid,
          business_date: e.businessDate,
          clock_in_at: e.clockInAt,
          clock_out_at: e.clockOutAt,
          regular_hours: e.regularHours,
          overtime_hours: e.overtimeHours,
          break_minutes: e.breakMinutes,
          auto_clocked_out: e.autoClockedOut,
          hourly_wage: e.hourlyWage,
          cash_sales: e.cashSales,
          non_cash_sales: e.nonCashSales,
          non_cash_tips: e.nonCashTips,
          declared_cash_tips: e.declaredCashTips,
          cash_gratuity: e.cashGratuity,
          non_cash_gratuity: e.nonCashGratuity,
          tips_withheld: e.tipsWithheld,
        })),
        ...Array.from(deletedIds, (time_entry_guid) => ({ time_entry_guid, deleted: true })),
      ],
    });
    if (error) throw error;
    if (data.warning) {
      result.status = "partial";
      result.errorCode = data.warning;
    }
    result.employees = data.employees;
    // After an empty snapshot the database reports the roster it left in place, which nobody was unmatched from.
    result.unmatched = Math.max(0, candidates.length - result.employees);
    result.timeEntries = data.entries;
    // The RPC publishes the successful status and clears the lease atomically.
    return result;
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
    last_error: userFacingError(result.errorCode),
    sync_lease_until: null,
  })
    .eq("id", connectionId)
    .eq("sync_lease_until", opts.leaseUntil);
  if (finishError) console.error("toast: failed to finalize connection status", finishError);

  return result;
}
