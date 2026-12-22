import { VenueLookupError } from "../_shared/venue-auth.ts";
import { handleRequest, type GustoOAuthDeps } from "./index.ts";

const VENUE_ID = "11111111-1111-4111-8111-111111111111";
const USER_ID = "22222222-2222-4222-8222-222222222222";

function equal(actual: unknown, expected: unknown, label?: string) {
  const a = JSON.stringify(actual);
  const e = JSON.stringify(expected);
  if (a !== e) {
    throw new Error(`${label ? `${label}: ` : ""}expected ${e}, got ${a}`);
  }
}

function makeFixture(opts: {
  roles?: string[] | null;
  mfaResponse?: Response | null;
} = {}) {
  let mfaCalls = 0;
  let payrollWrites = 0;
  let payrollReads = 0;

  const serviceClient = {
    from: (table: string) => ({
      select: () => ({
        eq: () => ({
          eq: () => ({
            maybeSingle: () => {
              if (table === "payroll_connections") payrollReads++;
              return Promise.resolve({ data: null, error: null });
            },
          }),
        }),
      }),
      update: () => ({
        eq: () => ({
          eq: () => {
            if (table === "payroll_connections") payrollWrites++;
            return Promise.resolve({ error: null });
          },
        }),
      }),
    }),
  };

  const deps: GustoOAuthDeps = {
    env: (name) =>
      ({
        PAYROLL_TOKEN_ENCRYPTION_KEY: "test-encryption-key",
        OAUTH_STATE_SIGNING_KEY: "test-state-signing-key",
        GUSTO_API_BASE: "https://api.gusto-demo.com",
        GUSTO_CLIENT_ID: "client-id",
        GUSTO_CLIENT_SECRET: "client-secret",
        GUSTO_REDIRECT_URI: "https://functions.test/gusto-oauth/callback",
      } as Record<string, string>)[name],
    createUserClient: () =>
      ({
        auth: {
          getUser: () => Promise.resolve({ data: { user: { id: USER_ID } }, error: null }),
        },
      }) as unknown as ReturnType<GustoOAuthDeps["createUserClient"]>,
    createServiceClient: () =>
      serviceClient as unknown as ReturnType<GustoOAuthDeps["createServiceClient"]>,
    getCallerVenueRoles: () =>
      Promise.resolve(
        opts.roles === null
          ? null
          : { roles: opts.roles ?? ["venue_manager"], organizationId: "org-1" },
      ),
    requireCallerMfa: () => {
      mfaCalls++;
      return Promise.resolve(opts.mfaResponse ?? null);
    },
    enforceRateLimit: () => Promise.resolve(null),
  };

  const disconnectRequest = () =>
    new Request("https://functions.test/gusto-oauth/disconnect", {
      method: "POST",
      headers: {
        Authorization: "Bearer fixture",
        "Content-Type": "application/json",
      },
      body: JSON.stringify({ venue_id: VENUE_ID }),
    });

  return {
    deps,
    disconnectRequest,
    mfaCalls: () => mfaCalls,
    payrollReads: () => payrollReads,
    payrollWrites: () => payrollWrites,
  };
}

Deno.test("gusto-oauth /disconnect blocks with 403 mfa_required without reading or updating payroll_connections", async () => {
  const f = makeFixture({
    mfaResponse: new Response(JSON.stringify({ error: "mfa_required" }), { status: 403 }),
  });
  const res = await handleRequest(f.disconnectRequest(), f.deps);
  equal(res.status, 403, "status");
  equal((await res.json()).error, "mfa_required", "error");
  equal(f.mfaCalls(), 1, "mfa checked");
  equal(f.payrollReads(), 0, "no token lookup before MFA");
  equal(f.payrollWrites(), 0, "no payroll_connections update before MFA");
});

Deno.test("gusto-oauth /disconnect blocks with 503 mfa_check_unavailable", async () => {
  const f = makeFixture({
    mfaResponse: new Response(JSON.stringify({ error: "mfa_check_unavailable" }), { status: 503 }),
  });
  const res = await handleRequest(f.disconnectRequest(), f.deps);
  equal(res.status, 503, "status");
  equal((await res.json()).error, "mfa_check_unavailable", "error");
  equal(f.payrollWrites(), 0, "no payroll_connections update");
});

Deno.test("gusto-oauth /disconnect checks manager role before MFA and succeeds when MFA passes", async () => {
  const nonManager = makeFixture({ roles: ["staff"] });
  const denied = await handleRequest(nonManager.disconnectRequest(), nonManager.deps);
  equal(denied.status, 403, "non-manager status");
  equal(nonManager.mfaCalls(), 0, "MFA not invoked for non-manager");

  const ok = makeFixture({ mfaResponse: null });
  const res = await handleRequest(ok.disconnectRequest(), ok.deps);
  equal(res.status, 200, "ok status");
  equal((await res.json()).disconnected, true, "disconnected");
  equal(ok.mfaCalls(), 1, "MFA checked");
  equal(ok.payrollWrites(), 1, "payroll_connections updated");
});

Deno.test("gusto-oauth answers 503, not a role refusal, when the role lookup fails", async () => {
  const f = makeFixture();
  f.deps.getCallerVenueRoles = () => Promise.reject(new VenueLookupError("down"));
  const res = await handleRequest(f.disconnectRequest(), f.deps);
  equal(res.status, 503, "status");
  equal((await res.json()).error, "temporarily_unavailable", "error");
  equal(f.payrollWrites(), 0, "nothing changed");
});
