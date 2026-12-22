import { VenueLookupError } from "../_shared/venue-auth.ts";
import { handleRequest, type ToastDeps } from "./index.ts";
import { ToastError } from "../_shared/toast.ts";

const VENUE_ID = "11111111-1111-4111-8111-111111111111";
const USER_ID = "22222222-2222-4222-8222-222222222222";
const GUID = "a1b2c3d4-0000-4000-8000-000000000001";

function equal(actual: unknown, expected: unknown, message: string) {
  if (JSON.stringify(actual) !== JSON.stringify(expected)) {
    throw new Error(`${message}: expected ${JSON.stringify(expected)}, got ${JSON.stringify(actual)}`);
  }
}

function makeFixture(opts: {
  connected?: boolean;
  claim?: unknown;
  syncResult?: { status: "succeeded" | "partial" | "failed"; employees: number; unmatched: number; timeEntries: number; errorCode: string | null };
  linkError?: { code: string } | null;
  roles?: string[] | null;
  verify?: ToastDeps["verifyToastAccess"];
  mfa?: Response | null;
  limited?: Response | null;
} = {}) {
  const upserts: Array<Record<string, unknown>> = [];
  const deletes: Array<[string, unknown]> = [];
  const verifyCalls: unknown[] = [];
  const rpcCalls: Array<{ client: "service" | "user"; fn: string; params: unknown }> = [];
  const admin = {
    rpc: (fn: string, params: unknown) => {
      rpcCalls.push({ client: "service", fn, params });
      return Promise.resolve({ data: opts.claim ?? [{ connection_id: "c1", lease_until: "2026-12-17T10:10:00Z" }], error: null });
    },
    from: () => ({
      select: () => ({
        eq: () => ({
          maybeSingle: () => Promise.resolve({ data: opts.connected === false ? null : { id: "c1" }, error: null }),
        }),
      }),
      upsert: (row: Record<string, unknown>) => {
        upserts.push(row);
        return Promise.resolve({ error: null });
      },
      delete: () => ({
        eq: (column: string, value: unknown) => {
          deletes.push([column, value]);
          return Promise.resolve({ error: null });
        },
      }),
    }),
  };
  const syncCalls: unknown[] = [];
  const deps = {
    syncToastConnection: (_admin: unknown, id: string, o: unknown) => {
      syncCalls.push({ id, o });
      return Promise.resolve(opts.syncResult ?? { status: "succeeded", employees: 3, unmatched: 4, timeEntries: 5, errorCode: null });
    },
    env: (name: string) => name === "PAYROLL_TOKEN_ENCRYPTION_KEY" ? btoa("k".repeat(32)) : undefined,
    createServiceClient: () => admin,
    createUserClient: () => ({
      auth: { getUser: () => Promise.resolve({ data: { user: { id: USER_ID } }, error: null }) },
      rpc: (fn: string, params: unknown) => {
        rpcCalls.push({ client: "user", fn, params });
        return Promise.resolve({ error: opts.linkError ?? null });
      },
    }),
    getCallerVenueRoles: () =>
      Promise.resolve(
        opts.roles === null ? null : { organizationId: "o", roles: opts.roles ?? ["venue_manager"] },
      ),
    requireCallerMfa: () => Promise.resolve(opts.mfa ?? null),
    enforceRateLimit: () => Promise.resolve(opts.limited ?? null),
    verifyToastAccess: opts.verify ?? ((o) => {
      verifyCalls.push(o);
      return Promise.resolve("verified" as const);
    }),
  } as unknown as ToastDeps;
  const request = (path: string, body: Record<string, unknown>) =>
    new Request(`https://functions.test/toast${path}`, {
      method: "POST",
      headers: { Authorization: "Bearer jwt" },
      body: JSON.stringify(body),
    });
  return { deps, request, upserts, deletes, verifyCalls, rpcCalls, syncCalls };
}

const goodBody = {
  venue_id: VENUE_ID,
  api_hostname: "https://ws-api.toasttab.com/",
  client_id: "client",
  client_secret: "super-secret",
  user_access_type: "TOAST_MACHINE_CLIENT",
  restaurant_guid: GUID.toUpperCase(),
};

Deno.test("toast /connect stores normalized values and an encrypted secret", async () => {
  const f = makeFixture();
  const res = await handleRequest(f.request("/connect", goodBody), f.deps);
  equal(res.status, 200, "status");
  equal(f.upserts.length, 1, "one upsert");
  const row = f.upserts[0];
  equal(row.api_hostname, "ws-api.toasttab.com", "hostname normalized");
  equal(row.restaurant_guid, GUID, "guid lowercased");
  equal(row.venue_id, VENUE_ID, "venue");
  equal(typeof row.encrypted_client_secret === "string" && row.encrypted_client_secret.startsWith("v1."), true, "encrypted");
  equal(JSON.stringify(row).includes("super-secret"), false, "plaintext secret never stored");
});

Deno.test("toast /connect rejects a non-Toast hostname before any network call", async () => {
  const f = makeFixture();
  const res = await handleRequest(f.request("/connect", { ...goodBody, api_hostname: "evil.example.com" }), f.deps);
  equal(res.status, 400, "status");
  equal((await res.json()).error, "invalid_api_hostname", "error");
  equal(f.verifyCalls.length, 0, "no verification");
  equal(f.upserts.length, 0, "nothing stored");
});

Deno.test("toast /connect validates the other fields", async () => {
  for (
    const [patch, error] of [
      [{ user_access_type: "ADMIN" }, "invalid_user_access_type"],
      [{ restaurant_guid: "nope" }, "invalid_restaurant_guid"],
      [{ client_secret: "" }, "invalid_credentials_format"],
    ] as const
  ) {
    const f = makeFixture();
    const res = await handleRequest(f.request("/connect", { ...goodBody, ...patch }), f.deps);
    equal(res.status, 400, `${error} status`);
    equal((await res.json()).error, error, "error code");
  }
});

Deno.test("toast /connect maps Toast failures and stores nothing", async () => {
  for (
    const [code, status, error] of [
      ["invalid_credentials", 400, "toast_invalid_credentials"],
      ["restaurant_not_found", 400, "toast_restaurant_not_found"],
      ["upstream_error", 502, "toast_unavailable"],
    ] as const
  ) {
    const f = makeFixture({ verify: () => Promise.reject(new ToastError(code)) });
    const res = await handleRequest(f.request("/connect", goodBody), f.deps);
    equal(res.status, status, `${code} status`);
    equal((await res.json()).error, error, `${code} error`);
    equal(f.upserts.length, 0, `${code} stores nothing`);
  }
});

Deno.test("toast requires a manager, MFA and the rate limit", async () => {
  const notManager = makeFixture({ roles: ["staff"] });
  equal((await handleRequest(notManager.request("/connect", goodBody), notManager.deps)).status, 403, "staff blocked");
  const noMember = makeFixture({ roles: null });
  equal((await handleRequest(noMember.request("/connect", goodBody), noMember.deps)).status, 403, "non-member blocked");
  const mfa = makeFixture({ mfa: new Response("{}", { status: 403 }) });
  equal((await handleRequest(mfa.request("/connect", goodBody), mfa.deps)).status, 403, "mfa blocked");
  equal(mfa.upserts.length, 0, "mfa stores nothing");
  const limited = makeFixture({ limited: new Response("{}", { status: 429 }) });
  equal((await handleRequest(limited.request("/connect", goodBody), limited.deps)).status, 429, "rate limited");
  equal(limited.verifyCalls.length, 0, "rate limit runs before Toast is called");
});

Deno.test("toast /disconnect deletes the venue's connection", async () => {
  const f = makeFixture();
  const res = await handleRequest(f.request("/disconnect", { venue_id: VENUE_ID }), f.deps);
  equal(res.status, 200, "status");
  equal(f.deletes, [["venue_id", VENUE_ID]], "deleted by venue");
});

Deno.test("toast /sync claims the lease, syncs and reports counts", async () => {
  const f = makeFixture();
  const res = await handleRequest(f.request("/sync", { venue_id: VENUE_ID }), f.deps);
  equal(res.status, 200, "status");
  equal(await res.json(), { synced: true, employees: 3, unmatched: 4, time_entries: 5 }, "body");
  equal(f.rpcCalls[0], { client: "service", fn: "claim_toast_sync", params: { p_venue_id: VENUE_ID } }, "claims by venue");
  equal((f.syncCalls[0] as { o: { leaseUntil: string } }).o.leaseUntil, "2026-12-17T10:10:00Z", "lease passed through");
});

Deno.test("toast /sync: not connected is 404, a held lease is 409, a failed sync is 502", async () => {
  const none = makeFixture({ connected: false });
  equal((await handleRequest(none.request("/sync", { venue_id: VENUE_ID }), none.deps)).status, 404, "not connected");
  const busy = makeFixture({ claim: [] });
  const busyRes = await handleRequest(busy.request("/sync", { venue_id: VENUE_ID }), busy.deps);
  equal(busyRes.status, 409, "busy status");
  equal((await busyRes.json()).error, "sync_in_progress", "busy error");
  equal(busy.syncCalls.length, 0, "no sync without a lease");
  const failed = makeFixture({ syncResult: { status: "failed", employees: 0, unmatched: 0, timeEntries: 0, errorCode: "invalid_credentials" } });
  const failedRes = await handleRequest(failed.request("/sync", { venue_id: VENUE_ID }), failed.deps);
  equal(failedRes.status, 502, "failed status");
  equal((await failedRes.json()).error, "toast_sync_invalid_credentials", "failed error");
});

Deno.test("toast /sync does not need MFA but still needs a manager", async () => {
  const mfa = makeFixture({ mfa: new Response("{}", { status: 403 }) });
  equal((await handleRequest(mfa.request("/sync", { venue_id: VENUE_ID }), mfa.deps)).status, 200, "no MFA gate");
  const staff = makeFixture({ roles: ["staff"] });
  equal((await handleRequest(staff.request("/sync", { venue_id: VENUE_ID }), staff.deps)).status, 403, "staff blocked");
});

Deno.test("toast /link calls the database link RPC with the caller's client", async () => {
  const f = makeFixture();
  const staffId = "44444444-4444-4444-8444-444444444444";
  const res = await handleRequest(f.request("/link", { venue_id: VENUE_ID, employee_guid: "emp-1", staff_id: staffId }), f.deps);
  equal(res.status, 200, "status");
  equal((await res.json()).linked, true, "linked");
  equal(
    f.rpcCalls.filter((c) => c.fn === "link_toast_employee"),
    [{ client: "user", fn: "link_toast_employee", params: { p_connection_id: "c1", p_employee_guid: "emp-1", p_staff_id: staffId } }],
    "one link rpc, made by the caller's client",
  );
  const unlink = makeFixture();
  const unlinkRes = await handleRequest(unlink.request("/link", { venue_id: VENUE_ID, employee_guid: "emp-1", staff_id: null }), unlink.deps);
  equal((await unlinkRes.json()).linked, false, "unlinked");
  equal(unlink.rpcCalls.filter((c) => c.fn === "link_toast_employee").map((c) => c.client), ["user"], "unlink uses the caller's client too");
});

Deno.test("toast /link validates input and maps database errors", async () => {
  const f = makeFixture();
  equal((await handleRequest(f.request("/link", { venue_id: VENUE_ID, employee_guid: "" }), f.deps)).status, 400, "empty guid");
  equal((await handleRequest(f.request("/link", { venue_id: VENUE_ID, employee_guid: "e", staff_id: "nope" }), f.deps)).status, 400, "bad staff id");
  for (const [code, status, error] of [["42501", 403, "not_a_venue_manager"], ["P0002", 404, "unknown_toast_employee"], ["22023", 400, "not_a_venue_member"]] as const) {
    const g = makeFixture({ linkError: { code } });
    const res = await handleRequest(g.request("/link", { venue_id: VENUE_ID, employee_guid: "e", staff_id: "44444444-4444-4444-8444-444444444444" }), g.deps);
    equal(res.status, status, `${code} status`);
    equal((await res.json()).error, error, `${code} error`);
  }
});

Deno.test("toast /sync warns when existing data was retained", async () => {
  const f = makeFixture({ syncResult: {
    status: "partial", employees: 2, unmatched: 0, timeEntries: 0, errorCode: "empty_snapshot",
  } });
  const res = await handleRequest(f.request("/sync", { venue_id: VENUE_ID }), f.deps);
  equal(res.status, 409, "not a successful refresh");
  equal(await res.json(), { synced: false, error: "toast_sync_empty_snapshot" }, "actionable warning");
});

Deno.test("toast answers 503, not a role refusal, when the role lookup fails", async () => {
  const f = makeFixture();
  f.deps.getCallerVenueRoles = () => Promise.reject(new VenueLookupError("down"));
  const res = await handleRequest(f.request("/sync", { venue_id: VENUE_ID }), f.deps);
  equal(res.status, 503, "status");
  equal((await res.json()).error, "temporarily_unavailable", "error");
});
