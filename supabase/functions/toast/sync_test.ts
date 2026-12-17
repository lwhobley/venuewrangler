import { syncToastConnection } from "./sync.ts";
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

async function fixture(opts: { missing?: boolean; client?: unknown } = {}) {
  const upserts: Array<{ table: string; rows: Record<string, unknown>[] }> = [];
  const deletes: Array<{ table: string; filters: Array<[string, string, unknown]> }> = [];
  const updates: Array<{ table: string; values: Record<string, unknown>; filters: Array<[string, unknown]> }> = [];
  const rpcs: Array<{ fn: string; params: Record<string, unknown> }> = [];
  const encrypted = await encryptToken("the-secret", KEY, { venueId: VENUE, provider: "toast" });
  const admin = {
    rpc: (fn: string, params: Record<string, unknown>) => {
      rpcs.push({ fn, params });
      // The database keeps only people who match someone already in the app: here, just e1.
      return Promise.resolve({ data: ["e1"], error: null });
    },
    from: (table: string) => ({
      select: () => ({
        eq: () => ({
          eq: () => ({
            maybeSingle: () =>
              Promise.resolve({
                data: opts.missing ? null : {
                  id: "c1",
                  venue_id: VENUE,
                  api_hostname: "ws-api.toasttab.com",
                  client_id: "client",
                  user_access_type: "TOAST_MACHINE_CLIENT",
                  restaurant_guid: "a1b2c3d4-0000-4000-8000-000000000001",
                  encrypted_client_secret: encrypted,
                },
                error: null,
              }),
          }),
        }),
      }),
      upsert: (rows: Record<string, unknown>[]) => {
        upserts.push({ table, rows });
        return Promise.resolve({ error: null });
      },
      delete: () => {
        const filters: Array<[string, string, unknown]> = [];
        const chain = {
          eq: (c: string, v: unknown) => (filters.push(["eq", c, v]), chain),
          gte: (c: string, v: unknown) => (filters.push(["gte", c, v]), chain),
          lte: (c: string, v: unknown) => (filters.push(["lte", c, v]), chain),
          lt: (c: string, v: unknown) => {
            filters.push(["lt", c, v]);
            deletes.push({ table, filters });
            return Promise.resolve({ error: null });
          },
        };
        return chain;
      },
      update: (values: Record<string, unknown>) => {
        const filters: Array<[string, unknown]> = [];
        const chain = {
          eq: (c: string, v: unknown) => {
            filters.push([c, v]);
            if (filters.length === 2) {
              updates.push({ table, values, filters });
              return Promise.resolve({ error: null });
            }
            return chain;
          },
        };
        return chain;
      },
    }),
  };
  return { admin, upserts, deletes, updates, rpcs };
}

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
const goodClient = {
  listEmployees: () =>
    Promise.resolve([
      person("e1", "e1@example.com"),
      person("e2", "e2@example.com"),
      person("e3", "e3@example.com"),
      { ...person("e4", "e4@example.com"), deleted: true },
    ]),
  listTimeEntries: () =>
    Promise.resolve([
      entry("t1", "e1", "2026-12-10T17:00:00.000Z"),
      entry("t2", "e2", "2026-11-20T17:00:00.000Z"),
      entry("t3", "e3", "2026-12-12T17:00:00.000Z"),
      entry("t4", "e4", "2026-12-12T17:00:00.000Z"),
    ]),
};

Deno.test("sync keeps only recently active people who are already in the app", async () => {
  const f = await fixture();
  const result = await syncToastConnection(f.admin as never, "c1", {
    encryptionKey: KEY,
    leaseUntil: LEASE,
    now: () => NOW,
    makeClient: () => goodClient,
  });
  equal(result, { status: "succeeded", employees: 1, unmatched: 1, timeEntries: 1, errorCode: null }, "result");
  equal(f.rpcs.map((r) => r.fn), ["toast_apply_roster"], "roster applied");
  const sent = (f.rpcs[0].params.p_employees as Array<{ guid: string }>).map((e) => e.guid);
  equal(sent, ["e1", "e3"], "only recently active, non-deleted people are even offered");
  equal(f.upserts.map((u) => u.table), ["toast_time_entries"], "no employee directory is stored from here");
  equal(f.upserts[0].rows.map((r) => r.employee_guid), ["e1"], "entries only for kept people");
});

Deno.test("sync stores hours, wage, tips and sales, prunes the window and releases the lease", async () => {
  const f = await fixture();
  await syncToastConnection(f.admin as never, "c1", {
    encryptionKey: KEY,
    leaseUntil: LEASE,
    now: () => NOW,
    makeClient: () => goodClient,
  });
  const row = f.upserts[0].rows[0];
  equal(row.regular_hours, 4, "hours stored");
  equal(
    [row.hourly_wage, row.cash_sales, row.non_cash_sales, row.non_cash_tips, row.non_cash_gratuity],
    [15, 10, 200, 30, 12],
    "wage, sales, tips and gratuity stored",
  );
  equal(Object.keys(row).some((k) => /phone|email|name/i.test(k)), false, "no personal fields on hours rows");
  const prune = f.deletes[0];
  equal(prune.table, "toast_time_entries", "prune table");
  equal(prune.filters.map((x) => x.slice(0, 2).join(":")), ["eq:connection_id", "gte:clock_in_at", "lte:clock_in_at", "lt:synced_at"], "prune window");
  const finish = f.updates[0];
  equal(finish.values.last_sync_status, "succeeded", "status");
  equal(finish.values.sync_lease_until, null, "lease released");
  equal(finish.filters, [["id", "c1"], ["sync_lease_until", LEASE]], "fenced on our lease");
});

Deno.test("someone who stopped working is dropped: the roster call no longer includes them", async () => {
  const f = await fixture();
  await syncToastConnection(f.admin as never, "c1", {
    encryptionKey: KEY,
    leaseUntil: LEASE,
    now: () => NOW + 30 * 86_400_000,
    makeClient: () => ({
      listEmployees: goodClient.listEmployees,
      // Everyone's last shift is now more than 21 days old.
      listTimeEntries: () => Promise.resolve([entry("t1", "e1", "2026-12-10T17:00:00.000Z")]),
    }),
  });
  equal(f.rpcs[0].params.p_employees, [], "nobody is offered, so the database removes them all");
});

Deno.test("sync fails without a matching lease and writes nothing", async () => {
  const f = await fixture({ missing: true });
  const result = await syncToastConnection(f.admin as never, "c1", { encryptionKey: KEY, leaseUntil: LEASE, now: () => NOW, makeClient: () => goodClient });
  equal(result.errorCode, "not_found", "not found");
  equal(f.upserts.length + f.updates.length, 0, "nothing written");
});

Deno.test("a credential failure marks the connection as needing attention and skips the prune", async () => {
  const f = await fixture();
  const result = await syncToastConnection(f.admin as never, "c1", {
    encryptionKey: KEY,
    leaseUntil: LEASE,
    now: () => NOW,
    makeClient: () => ({
      listEmployees: () => Promise.reject(new ToastError("invalid_credentials", 401)),
      listTimeEntries: () => Promise.resolve([]),
    }),
  });
  equal(result.status, "failed", "failed");
  equal(result.errorCode, "invalid_credentials", "code");
  equal(f.deletes.length, 0, "no prune after a failure");
  equal(f.updates[0].values.status, "error", "needs attention");
  equal(typeof f.updates[0].values.last_error, "string", "message for the manager");
  equal(f.updates[0].values.sync_lease_until, null, "lease released");
});

Deno.test("a transient failure keeps the connection connected", async () => {
  const f = await fixture();
  await syncToastConnection(f.admin as never, "c1", {
    encryptionKey: KEY,
    leaseUntil: LEASE,
    now: () => NOW,
    makeClient: () => ({
      listEmployees: () => Promise.resolve([]),
      listTimeEntries: () => Promise.reject(new ToastError("upstream_error", 500)),
    }),
  });
  equal(f.updates[0].values.status, "connected", "still connected");
  equal(f.updates[0].values.last_sync_status, "failed", "failed");
  equal(f.deletes.length, 0, "no prune after a failure");
});
