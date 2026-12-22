import { VenueLookupError } from "../_shared/venue-auth.ts";
import { handleRequest, type BrightHrDeps } from "./index.ts";

const VENUE_ID = "11111111-1111-4111-8111-111111111111";
const USER_ID = "22222222-2222-4222-8222-222222222222";
const CONNECTION_ID = "33333333-3333-4333-8333-333333333333";
const LEASE_UNTIL = "2026-12-03T12:10:00.000Z";
const DISPATCH_SECRET = "0123456789abcdef0123456789abcdef";

const ENC_KEY = btoa("0123456789abcdef0123456789abcdef");

function equal(actual: unknown, expected: unknown, label?: string) {
  const a = JSON.stringify(actual);
  const e = JSON.stringify(expected);
  if (a !== e) {
    throw new Error(`${label ? `${label}: ` : ""}expected ${e}, got ${a}`);
  }
}

interface RpcCall {
  fn: string;
  params: Record<string, unknown>;
}

interface UpdateCall {
  table: string;
  values: Record<string, unknown>;
  filters: Array<[string, unknown]>;
}

function makeFixture(opts: {
  connectLease?: Array<{ connection_id: string; lease_until: string }>;
  claimLease?: Array<{ connection_id: string; lease_until: string }>;
  existingConnection?: { id: string; client_id: string } | null;
  /** When set, fenced disconnect deletes nothing and a follow-up select finds this row. */
  disconnectBlocked?: { id: string };
  /** Outcome the disconnect RPC reports when not blocked (default "deleted"). */
  disconnectOutcome?: "deleted" | "none";
  /** The disconnect RPC is not in the schema cache (migration not applied). */
  disconnectRpcMissing?: boolean;
  mfaResponse?: Response | null;
} = {}) {
  const rpcCalls: RpcCall[] = [];
  const updateCalls: UpdateCall[] = [];
  const deleteCalls: Array<{ table: string; filters: Array<[string, unknown]> }> = [];
  const syncCalls: Array<{
    connectionId: string;
    trigger: string;
    leaseUntil: string;
  }> = [];

  const admin = {
    rpc: (fn: string, params: Record<string, unknown>) => {
      rpcCalls.push({ fn, params });
      if (fn === "connect_brighthr_for_sync") {
        return Promise.resolve({ data: opts.connectLease ?? [], error: null });
      }
      if (fn === "claim_brighthr_sync_lease") {
        return Promise.resolve({ data: opts.claimLease ?? [], error: null });
      }
      if (fn === "disconnect_brighthr_if_idle") {
        if (opts.disconnectRpcMissing) {
          return Promise.resolve({ data: null, error: { code: "PGRST202", message: "missing" } });
        }
        return Promise.resolve({
          data: opts.disconnectBlocked ? "busy" : (opts.disconnectOutcome ?? "deleted"),
          error: null,
        });
      }
      return Promise.resolve({ data: null, error: null });
    },
    from: (table: string) => ({
      select: () => ({
        eq: () => ({
          maybeSingle: () =>
            Promise.resolve({
              data: opts.disconnectBlocked
                ? { id: opts.disconnectBlocked.id }
                : opts.existingConnection === undefined
                ? { id: CONNECTION_ID, client_id: "client-1" }
                : opts.existingConnection,
              error: null,
            }),
        }),
      }),
      update: (values: Record<string, unknown>) => {
        const filters: Array<[string, unknown]> = [];
        const record: UpdateCall = { table, values, filters };
        updateCalls.push(record);
        const builder = {
          eq: (col: string, val: unknown) => {
            filters.push([col, val]);
            return builder;
          },
          then: (resolve: (value: { error: null }) => void) => resolve({ error: null }),
        };
        return builder;
      },
      delete: () => {
        const filters: Array<[string, unknown]> = [];
        deleteCalls.push({ table, filters });
        const result = {
          data: opts.disconnectBlocked ? [] : [{ id: CONNECTION_ID }],
          error: null,
        };
        const builder = {
          eq: (col: string, val: unknown) => {
            filters.push([col, val]);
            return builder;
          },
          or: (expr: string) => {
            filters.push(["or", expr]);
            return builder;
          },
          select: (_cols: string) => builder,
          then: (
            resolve: (value: { data: Array<{ id: string }>; error: null }) => void,
          ) => resolve(result),
        };
        return builder;
      },
    }),
  };

  const deps: BrightHrDeps = {
    env: (name) =>
      ({
        PAYROLL_TOKEN_ENCRYPTION_KEY: ENC_KEY,
        BRIGHTHR_SYNC_DISPATCH_SECRET: DISPATCH_SECRET,
      } as Record<string, string>)[name],
    createServiceClient: () => admin as unknown as ReturnType<BrightHrDeps["createServiceClient"]>,
    createUserClient: () =>
      ({
        auth: {
          getUser: () => Promise.resolve({ data: { user: { id: USER_ID } }, error: null }),
        },
      }) as unknown as ReturnType<BrightHrDeps["createUserClient"]>,
    getCallerVenueRoles: () =>
      Promise.resolve({ roles: ["venue_manager"], organizationId: "org-1" }),
    requireCallerMfa: () => Promise.resolve(opts.mfaResponse ?? null),
    enforceRateLimit: () => Promise.resolve(null),
    verifyBrightHrAccess: () => Promise.resolve(),
    setBrightHrExternalReference: () => Promise.resolve(),
    syncConnection: (_admin, connectionId, trigger, syncOpts) => {
      syncCalls.push({ connectionId, trigger, leaseUntil: syncOpts.leaseUntil });
      return Promise.resolve({
        status: "succeeded",
        employees: 0,
        absences: 0,
        clockings: 0,
        errorCode: null,
      });
    },
    runInBackground: async (work) => {
      await work;
      return false;
    },
  };

  const request = (path: string, body: Record<string, unknown>, headers: Record<string, string> = {}) =>
    new Request(`https://functions.test/brighthr${path}`, {
      method: "POST",
      headers: {
        Authorization: "Bearer fixture",
        "Content-Type": "application/json",
        ...headers,
      },
      body: JSON.stringify(body),
    });

  return { deps, rpcCalls, updateCalls, deleteCalls, syncCalls, request };
}

Deno.test("brighthr /connect returns 409 sync_in_progress without launching a concurrent sync when leased", async () => {
  const f = makeFixture({ connectLease: [] });
  const res = await handleRequest(
    f.request("/connect", {
      venue_id: VENUE_ID,
      client_id: "client-1",
      client_secret: "secret-1",
    }),
    f.deps,
  );
  equal(res.status, 409, "status");
  equal((await res.json()).error, "sync_in_progress", "error");
  equal(f.rpcCalls.length, 1, "rpc count");
  equal(f.rpcCalls[0].fn, "connect_brighthr_for_sync", "rpc name");
  equal(f.rpcCalls[0].params.p_venue_id, VENUE_ID, "p_venue_id");
  equal(f.rpcCalls[0].params.p_client_id, "client-1", "p_client_id");
  equal(f.rpcCalls[0].params.p_connected_by, USER_ID, "p_connected_by");
  equal(f.syncCalls.length, 0, "sync not launched while leased");
});

Deno.test("brighthr /connect claims the initial lease via RPC and passes leaseUntil to syncConnection", async () => {
  const f = makeFixture({
    connectLease: [{ connection_id: CONNECTION_ID, lease_until: LEASE_UNTIL }],
  });
  const res = await handleRequest(
    f.request("/connect", {
      venue_id: VENUE_ID,
      client_id: "client-1",
      client_secret: "secret-1",
    }),
    f.deps,
  );
  equal(res.status, 200, "status");
  equal((await res.json()).connected, true, "connected");
  equal(f.syncCalls, [
    { connectionId: CONNECTION_ID, trigger: "connect", leaseUntil: LEASE_UNTIL },
  ], "sync call");
});

Deno.test("brighthr /sync claims lease via claim_brighthr_sync_lease and returns 409 when already leased", async () => {
  const busy = makeFixture({ claimLease: [] });
  const busyRes = await handleRequest(
    busy.request("/sync", { venue_id: VENUE_ID }),
    busy.deps,
  );
  equal(busyRes.status, 409, "busy status");
  equal((await busyRes.json()).error, "sync_in_progress", "busy error");
  equal(busy.rpcCalls, [
    { fn: "claim_brighthr_sync_lease", params: { p_limit: 1, p_connection_id: CONNECTION_ID } },
  ], "claim rpc");
  equal(busy.syncCalls.length, 0, "no sync started when busy");

  const claimed = makeFixture({
    claimLease: [{ connection_id: CONNECTION_ID, lease_until: LEASE_UNTIL }],
  });
  const okRes = await handleRequest(
    claimed.request("/sync", { venue_id: VENUE_ID }),
    claimed.deps,
  );
  equal(okRes.status, 202, "claimed status");
  equal(claimed.syncCalls, [
    { connectionId: CONNECTION_ID, trigger: "manual", leaseUntil: LEASE_UNTIL },
  ], "manual sync leaseUntil");
});

Deno.test("brighthr /disconnect returns 409 when an active sync lease blocks the delete", async () => {
  const f = makeFixture({ disconnectBlocked: { id: CONNECTION_ID } });
  const res = await handleRequest(
    f.request("/disconnect", { venue_id: VENUE_ID }),
    f.deps,
  );
  equal(res.status, 409, "status");
  equal((await res.json()).error, "sync_in_progress", "error");
  equal(
    f.rpcCalls.filter((c) => c.fn === "disconnect_brighthr_if_idle"),
    [{ fn: "disconnect_brighthr_if_idle", params: { p_venue_id: VENUE_ID } }],
    "fenced disconnect runs in the database",
  );
  equal(f.deleteCalls.length, 0, "no client-clock delete");
});

Deno.test("brighthr /disconnect deletes when no active sync lease", async () => {
  const f = makeFixture();
  const res = await handleRequest(
    f.request("/disconnect", { venue_id: VENUE_ID }),
    f.deps,
  );
  equal(res.status, 200, "status");
  equal((await res.json()).disconnected, true, "disconnected");
  equal(
    f.rpcCalls.filter((c) => c.fn === "disconnect_brighthr_if_idle").length,
    1,
    "disconnect rpc count",
  );
});

Deno.test("brighthr /disconnect reports an already-disconnected venue", async () => {
  const f = makeFixture({ disconnectOutcome: "none" });
  const res = await handleRequest(f.request("/disconnect", { venue_id: VENUE_ID }), f.deps);
  equal(res.status, 200, "status");
  const body = await res.json();
  equal(body.disconnected, false, "nothing was deleted");
  equal(body.already_disconnected, true, "already disconnected");
});

Deno.test("brighthr /disconnect is a 503 when the migration is not applied yet", async () => {
  const f = makeFixture({ disconnectRpcMissing: true });
  const res = await handleRequest(f.request("/disconnect", { venue_id: VENUE_ID }), f.deps);
  equal(res.status, 503, "status");
  equal((await res.json()).error, "service_unavailable", "error");
});

Deno.test("brighthr /dispatch uses claim_brighthr_sync_lease and forwards leaseUntil", async () => {
  const f = makeFixture({
    claimLease: [{ connection_id: CONNECTION_ID, lease_until: LEASE_UNTIL }],
  });
  const res = await handleRequest(
    new Request("https://functions.test/brighthr/dispatch", {
      method: "POST",
      headers: { "x-dispatch-secret": DISPATCH_SECRET },
      body: "{}",
    }),
    f.deps,
  );
  equal(res.status, 202, "status");
  equal((await res.json()).claimed, 1, "claimed");
  equal(f.rpcCalls, [
    { fn: "claim_brighthr_sync_lease", params: { p_limit: 5 } },
  ], "dispatch claim rpc");
  equal(f.syncCalls, [
    { connectionId: CONNECTION_ID, trigger: "scheduled", leaseUntil: LEASE_UNTIL },
  ], "scheduled sync leaseUntil");
});

Deno.test("brighthr answers 503, not a role refusal, when the role lookup fails", async () => {
  const f = makeFixture();
  f.deps.getCallerVenueRoles = () => Promise.reject(new VenueLookupError("down"));
  const res = await handleRequest(f.request("/sync", { venue_id: VENUE_ID }), f.deps);
  equal(res.status, 503, "status");
  equal((await res.json()).error, "temporarily_unavailable", "error");
});
