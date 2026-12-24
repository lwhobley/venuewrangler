import { syncToastConnection, type ToastSyncClient } from "./sync.ts";
import { encryptToken } from "../_shared/crypto.ts";
import { ToastError } from "../_shared/toast.ts";

const KEY = btoa("k".repeat(32));
const VENUE = "11111111-1111-4111-8111-111111111111";
const LEASE = "2026-12-17T10:10:00.000Z";
const NOW = Date.parse("2026-12-17T10:00:00.000Z");

function equal(actual: unknown, expected: unknown, message: string) {
  if (JSON.stringify(actual) !== JSON.stringify(expected)) {
    throw new Error(`${message}: expected ${JSON.stringify(expected)}, got ${JSON.stringify(actual)}`);
  }
}

async function fixture(
  opts: { storedLease?: string; readError?: unknown; storedEntries?: string[]; snapshot?: { employees: number; entries: number; warning?: string } } = {},
) {
  const updates: Array<{ table: string; values: Record<string, unknown>; filters: Array<[string, unknown]> }> = [];
  const rpcs: Array<{ fn: string; params: Record<string, unknown> }> = [];
  const encrypted = await encryptToken("the-secret", KEY, { venueId: VENUE, provider: "toast" });
  const stored: Record<string, unknown> = {
    id: "c1",
    venue_id: VENUE,
    api_hostname: "ws-api.toasttab.com",
    client_id: "client",
    user_access_type: "TOAST_MACHINE_CLIENT",
    restaurant_guid: "a1b2c3d4-0000-4000-8000-000000000001",
    encrypted_client_secret: encrypted,
    sync_lease_until: opts.storedLease ?? LEASE,
  };
  const admin = {
    rpc: (fn: string, params: Record<string, unknown>) => {
      rpcs.push({ fn, params });
      // The database keeps only people who match someone already in the app: here, just e1.
      return Promise.resolve({ data: opts.snapshot ?? { employees: 1, entries: 1 }, error: null });
    },
    from: (table: string) => ({
      select: () => {
        // Like the database, the row is only returned when every filter matches it.
        const filters: Array<[string, unknown]> = [];
        const chain = {
          eq: (c: string, v: unknown) => {
            filters.push([c, v]);
            return chain;
          },
          gte: () => chain,
          lt: () => chain,
          order: () => chain,
          range: (from: number, to: number) =>
            Promise.resolve({
              data: table === "toast_time_entries"
                ? (opts.storedEntries ?? []).slice(from, to + 1).map((g) => ({ time_entry_guid: g }))
                : [],
              error: null,
            }),
          maybeSingle: () =>
            Promise.resolve(
              opts.readError
                ? { data: null, error: opts.readError }
                : { data: filters.every(([c, v]) => stored[c] === v) ? stored : null, error: null },
            ),
        };
        return chain;
      },
      update: (values: Record<string, unknown>) => {
        const filters: Array<[string, unknown]> = [];
        const chain = {
          eq: (c: string, v: unknown) => {
            filters.push([c, v]);
            return chain;
          },
          // Awaiting the query runs it, whatever filters were applied.
          then: (resolve: (value: { error: null }) => void) => {
            updates.push({ table, values, filters });
            resolve({ error: null });
          },
        };
        return chain;
      },
    }),
  };
  return { admin, updates, rpcs };
}

const FENCED = [["id", "c1"], ["sync_lease_until", LEASE]];

const entry = (guid: string, employeeGuid: string, clockIn: string) => ({
  guid,
  employeeGuid,
  businessDate: clockIn.slice(0, 10),
  clockInAt: clockIn,
  clockOutAt: null,
  regularHours: 4,
  overtimeHours: 0,
  breakMinutes: 15,
  autoClockedOut: false,
  hourlyWage: 15,
  cashSales: 10,
  nonCashSales: 200,
  nonCashTips: 30,
  declaredCashTips: 0,
  cashGratuity: 0,
  nonCashGratuity: 12,
  tipsWithheld: 0,
});

const person = (guid: string, email: string) => ({ guid, firstName: guid, lastName: "L", chosenName: null, email, deleted: false });

// e1 worked this week and is in the app; e2 last worked 27 days ago; e3 worked this week but is not
// in the app; e4 is deleted in Toast.
const goodClient: ToastSyncClient = {
  listEmployees: () =>
    Promise.resolve([
      person("e1", "e1@example.com"),
      person("e2", "e2@example.com"),
      person("e3", "e3@example.com"),
      { ...person("e4", "e4@example.com"), deleted: true },
    ]),
  listTimeEntries: (from: Date, to: Date) =>
    Promise.resolve([
      entry("t1", "e1", "2026-12-10T17:00:00.000Z"),
      entry("t2", "e2", "2026-11-20T17:00:00.000Z"),
      entry("t3", "e3", "2026-12-12T17:00:00.000Z"),
      entry("t4", "e4", "2026-12-12T17:00:00.000Z"),
    ].filter((e) => Date.parse(e.clockInAt) >= +from && Date.parse(e.clockInAt) < +to)),
  getTimeEntry: (guid) => Promise.reject(new Error(`unexpected lookup of ${guid}`)),
};

Deno.test("sync keeps only recently active people who are already in the app", async () => {
  const f = await fixture();
  const result = await syncToastConnection(f.admin as never, "c1", {
    encryptionKey: KEY,
    leaseUntil: LEASE,
    now: () => NOW,
    makeClient: () => goodClient,
  });
  equal(result, { status: "succeeded", employees: 1, unmatched: 3, timeEntries: 1, errorCode: null }, "result");
  equal(f.rpcs.map((r) => r.fn), ["toast_apply_snapshot"], "roster applied");
  const sent = (f.rpcs[0].params.p_employees as Array<{ guid: string }>).map((e) => e.guid);
  equal(sent, ["e1", "e2", "e3", "e4"], "everyone who worked in the 30-day window is offered, archived or not");
  equal(f.rpcs.length, 1, "one transaction");
  equal(f.updates.length, 0, "no separate success write");
});

Deno.test("sync stores hours, wage, tips and sales, prunes the window and releases the lease", async () => {
  const f = await fixture();
  await syncToastConnection(f.admin as never, "c1", {
    encryptionKey: KEY,
    leaseUntil: LEASE,
    now: () => NOW,
    makeClient: () => goodClient,
  });
  const row = (f.rpcs[0].params.p_entries as Record<string, unknown>[])[0];
  equal(row.regular_hours, 4, "hours stored");
  equal(
    [row.hourly_wage, row.cash_sales, row.non_cash_sales, row.non_cash_tips, row.non_cash_gratuity],
    [15, 10, 200, 30, 12],
    "wage, sales, tips and gratuity stored",
  );
  equal(Object.keys(row).some((k) => /phone|email|name/i.test(k)), false, "no personal fields on hours rows");
  equal(f.rpcs[0].params.p_lease_until, LEASE, "lease fenced");
  equal(f.rpcs[0].params.p_to, new Date(NOW).toISOString(), "exclusive end");
  equal(f.rpcs[0].params.p_from, new Date(NOW - 30 * 86400000).toISOString(), "start");
});

Deno.test("second interval failure cannot publish a partial snapshot", async () => {
  const f = await fixture();
  const windows: number[][] = [];
  const result = await syncToastConnection(f.admin as never, "c1", {
    encryptionKey: KEY, leaseUntil: LEASE, now: () => NOW,
    makeClient: () => ({
      ...goodClient,
      listTimeEntries: async (from, to) => {
        windows.push([+from, +to]);
        if (windows.length === 2) throw new ToastError("upstream_error");
        return await goodClient.listTimeEntries(from, to);
      },
    }),
  });
  const mid = NOW - 15 * 86400000;
  equal(windows, [[NOW - 30 * 86400000, mid], [mid, NOW]], "adjacent ranges");
  equal(result.status, "failed", "failure");
  equal(f.rpcs.length, 0, "no partial snapshot");
});

Deno.test("someone who stopped working is dropped: the roster call no longer includes them", async () => {
  const f = await fixture();
  await syncToastConnection(f.admin as never, "c1", {
    encryptionKey: KEY,
    leaseUntil: LEASE,
    now: () => NOW + 20 * 86_400_000,
    makeClient: () => ({
      ...goodClient,
      listEmployees: goodClient.listEmployees,
      // e2's last shift is now more than 30 days old; the others' are not.
      listTimeEntries: goodClient.listTimeEntries,
    }),
  });
  const sent = (f.rpcs[0].params.p_employees as Array<{ guid: string }>).map((e) => e.guid);
  equal(sent, ["e1", "e3", "e4"], "e2 is no longer offered, so the database removes them");
});

Deno.test("an archived employee keeps their hours while they have entries in the window", async () => {
  const f = await fixture();
  await syncToastConnection(f.admin as never, "c1", {
    encryptionKey: KEY,
    leaseUntil: LEASE,
    now: () => NOW,
    makeClient: () => ({
      ...goodClient,
      // e4 was archived after working this week; e5 was archived without working in the window.
      listEmployees: () =>
        Promise.resolve([
          person("e1", "e1@example.com"),
          { ...person("e4", "e4@example.com"), deleted: true },
          { ...person("e5", "e5@example.com"), deleted: true },
        ]),
      listTimeEntries: async (from, to) => (await goodClient.listTimeEntries(from, to))
        .filter((e) => ["e1", "e4"].includes(e.employeeGuid)),
    }),
  });
  const sent = (f.rpcs[0].params.p_employees as Array<{ guid: string; deleted: boolean }>).map((e) => [e.guid, e.deleted]);
  equal(sent, [["e1", false], ["e4", true]], "archived state is sent; an archived employee with no entries is not");
  const entries = (f.rpcs[0].params.p_entries as Array<{ time_entry_guid: string }>).map((e) => e.time_entry_guid);
  equal(entries, ["t1", "t4"], "archived employee entries are sent");
});

Deno.test("an empty snapshot is passed through and the database's counts are reported", async () => {
  // The database leaves the stored roster alone on an empty snapshot and reports what it kept.
  const f = await fixture({ snapshot: { employees: 2, entries: 0, warning: "empty_snapshot" } });
  const result = await syncToastConnection(f.admin as never, "c1", {
    encryptionKey: KEY,
    leaseUntil: LEASE,
    now: () => NOW,
    makeClient: () => ({
      ...goodClient,
      listEmployees: goodClient.listEmployees,
      listTimeEntries: () => Promise.resolve([]),
    }),
  });
  equal(f.rpcs.map((r) => r.fn), ["toast_apply_snapshot"], "the snapshot is still applied");
  equal([f.rpcs[0].params.p_employees, f.rpcs[0].params.p_entries], [[], []], "empty arrays are sent");
  equal(f.rpcs[0].params.p_lease_until, LEASE, "lease fenced");
  equal(result, { status: "partial", employees: 2, unmatched: 0, timeEntries: 0, errorCode: "empty_snapshot" }, "result");
  equal(f.updates.length, 0, "no separate success write");
});

Deno.test("sync fails without a matching lease and writes nothing", async () => {
  // A newer worker holds the lease now.
  const f = await fixture({ storedLease: "2026-12-17T10:20:00.000Z" });
  const result = await syncToastConnection(f.admin as never, "c1", { encryptionKey: KEY, leaseUntil: LEASE, now: () => NOW, makeClient: () => goodClient });
  equal(result.errorCode, "not_found", "not found");
  equal(f.rpcs.length + f.updates.length, 0, "nothing written");
});

Deno.test("a connection read error records the failure and releases the lease", async () => {
  const f = await fixture({ readError: { message: "connection reset" } });
  const result = await syncToastConnection(f.admin as never, "c1", { encryptionKey: KEY, leaseUntil: LEASE, now: () => NOW, makeClient: () => goodClient });
  equal(result, { status: "failed", employees: 0, unmatched: 0, timeEntries: 0, errorCode: "internal_error" }, "result");
  equal(f.rpcs.length, 0, "no snapshot applied");
  equal(f.updates.length, 1, "one failure write");
  equal(
    [f.updates[0].table, f.updates[0].values.status, f.updates[0].values.last_sync_status, f.updates[0].values.sync_lease_until],
    ["toast_connections", "connected", "failed", null],
    "failure recorded and lease released",
  );
  equal(f.updates[0].values.last_sync_at, new Date(NOW).toISOString(), "finish time");
  // Nothing retries a Toast sync by itself, so the message must not promise it.
  equal(f.updates[0].values.last_error, "Could not read from Toast. Try again shortly.", "message for the manager");
  equal(f.updates[0].filters, FENCED, "fenced on our lease");
});

Deno.test("a credential failure marks the connection as needing attention and skips the prune", async () => {
  const f = await fixture();
  const result = await syncToastConnection(f.admin as never, "c1", {
    encryptionKey: KEY,
    leaseUntil: LEASE,
    now: () => NOW,
    makeClient: () => ({
      ...goodClient,
      listEmployees: () => Promise.reject(new ToastError("invalid_credentials", 401)),
      listTimeEntries: () => Promise.resolve([]),
    }),
  });
  equal(result.status, "failed", "failed");
  equal(result.errorCode, "invalid_credentials", "code");
  equal(f.rpcs.length, 0, "no prune after a failure");
  equal(f.updates[0].values.status, "error", "needs attention");
  equal(typeof f.updates[0].values.last_error, "string", "message for the manager");
  equal(f.updates[0].values.sync_lease_until, null, "lease released");
  equal(f.updates[0].filters, FENCED, "fenced on our lease");
});

Deno.test("a transient failure keeps the connection connected", async () => {
  const f = await fixture();
  await syncToastConnection(f.admin as never, "c1", {
    encryptionKey: KEY,
    leaseUntil: LEASE,
    now: () => NOW,
    makeClient: () => ({
      ...goodClient,
      listEmployees: () => Promise.resolve([]),
      listTimeEntries: () => Promise.reject(new ToastError("upstream_error", 500)),
    }),
  });
  equal(f.updates[0].values.status, "connected", "still connected");
  equal(f.updates[0].values.last_sync_status, "failed", "failed");
  equal(f.rpcs.length, 0, "no prune after a failure");
});

Deno.test("a missing directory employee is not silently dropped before validation", async () => {
  const f = await fixture({ snapshot: { employees: 2, entries: 0, warning: "incomplete_snapshot" } });
  const result = await syncToastConnection(f.admin as never, "c1", {
    encryptionKey: KEY, leaseUntil: LEASE, now: () => NOW,
    makeClient: () => ({ ...goodClient, listEmployees: () => Promise.resolve([person("e1", "e1@example.com")]) }),
  });
  // The database decides; what matters here is that it is given the entries and the shorter directory.
  equal((f.rpcs[0].params.p_entries as unknown[]).length, 4, "all entries checked");
  equal((f.rpcs[0].params.p_employees as Array<{ guid: string }>).map((e) => e.guid), ["e1"], "directory as returned");
  equal(result.status, "partial", "no false success");
  equal(result.errorCode, "incomplete_snapshot", "warning");
});

/** Runs a sync whose stored entries are [stored]; [lookup] answers for the ones Toast left out. */
async function syncWithGaps(stored: string[], lookup: ToastSyncClient["getTimeEntry"], more: Partial<ToastSyncClient> = {}) {
  const f = await fixture({ storedEntries: stored });
  const looked: string[] = [];
  const result = await syncToastConnection(f.admin as never, "c1", {
    encryptionKey: KEY, leaseUntil: LEASE, now: () => NOW,
    makeClient: () => ({
      ...goodClient,
      getTimeEntry: (guid) => {
        looked.push(guid);
        return lookup(guid);
      },
      ...more,
    }),
  });
  const entries = f.rpcs[0].params.p_entries as Array<{ time_entry_guid: string; clock_in_at?: string; deleted?: boolean }>;
  return { result, looked, entries, people: (f.rpcs[0].params.p_employees as Array<{ guid: string }>).map((e) => e.guid) };
}

Deno.test("a stored entry Toast left out is looked up: moved, deleted or unexplained", async () => {
  const moved = entry("gone", "e1", "2026-10-01T17:00:00.000Z");
  const a = await syncWithGaps(["t1", "gone"], () => Promise.resolve(moved));
  equal(a.looked, ["gone"], "only the missing one is looked up");
  equal(a.entries.find((e) => e.time_entry_guid === "gone")?.clock_in_at, moved.clockInAt, "sent with its new time");

  const b = await syncWithGaps(["gone"], () => Promise.resolve(null));
  equal(b.entries.find((e) => e.time_entry_guid === "gone"), { time_entry_guid: "gone", deleted: true }, "sent as deleted");

  const c = await syncWithGaps(["gone"], () => Promise.reject(new ToastError("upstream_error", 404)));
  equal(c.entries.some((e) => e.time_entry_guid === "gone"), false, "left for the database to refuse");
});

Deno.test("many missing entries are not looked up one by one", async () => {
  const r = await syncWithGaps(Array.from({ length: 1200 }, (_, i) => `x${i}`), () => Promise.resolve(null));
  equal([r.looked.length, r.entries.some((e) => e.deleted)], [0, false], "an incomplete answer stays incomplete");
});

Deno.test("an employee missing from the directory is asked for by id", async () => {
  const asked: unknown[] = [];
  const r = await syncWithGaps([], () => Promise.resolve(null), {
    listEmployees: async (guids) => {
      asked.push(guids);
      const all = await goodClient.listEmployees();
      return guids ? all : all.filter((e) => e.guid !== "e3");
    },
  });
  equal(asked, [undefined, ["e3"]], "directory, then the one it left out");
  equal(r.people.toSorted(), ["e1", "e2", "e3", "e4"], "each person once");
});
