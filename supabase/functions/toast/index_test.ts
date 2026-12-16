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
  roles?: string[] | null;
  verify?: ToastDeps["verifyToastAccess"];
  mfa?: Response | null;
  limited?: Response | null;
} = {}) {
  const upserts: Array<Record<string, unknown>> = [];
  const deletes: Array<[string, unknown]> = [];
  const verifyCalls: unknown[] = [];
  const admin = {
    from: () => ({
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
  const deps = {
    env: (name: string) => name === "PAYROLL_TOKEN_ENCRYPTION_KEY" ? btoa("k".repeat(32)) : undefined,
    createServiceClient: () => admin,
    createUserClient: () => ({
      auth: { getUser: () => Promise.resolve({ data: { user: { id: USER_ID } }, error: null }) },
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
  return { deps, request, upserts, deletes, verifyCalls };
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
