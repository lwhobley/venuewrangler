import { encryptToken } from "../_shared/crypto.ts";
import { dbDown, jsonReply, testClient, withFetch } from "../_shared/test-http.ts";
import { VenueLookupError } from "../_shared/venue-auth.ts";
import { handleRequest, type SquareOAuthDeps } from "./index.ts";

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

  const deps: SquareOAuthDeps = {
    env: (name) =>
      ({
        PAYROLL_TOKEN_ENCRYPTION_KEY: "test-encryption-key",
        OAUTH_STATE_SIGNING_KEY: "test-state-signing-key",
        SQUARE_API_BASE: "https://connect.squareupsandbox.com",
        SQUARE_APPLICATION_ID: "app-id",
        SQUARE_APPLICATION_SECRET: "app-secret",
        SQUARE_REDIRECT_URI: "https://functions.test/square-oauth/callback",
      } as Record<string, string>)[name],
    createUserClient: () =>
      ({
        auth: {
          getUser: () => Promise.resolve({ data: { user: { id: USER_ID } }, error: null }),
        },
      }) as unknown as ReturnType<SquareOAuthDeps["createUserClient"]>,
    createServiceClient: () =>
      serviceClient as unknown as ReturnType<SquareOAuthDeps["createServiceClient"]>,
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
    new Request("https://functions.test/square-oauth/disconnect", {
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

Deno.test("square-oauth /disconnect blocks with 403 mfa_required without reading or updating payroll_connections", async () => {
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

Deno.test("square-oauth /disconnect blocks with 503 mfa_check_unavailable", async () => {
  const f = makeFixture({
    mfaResponse: new Response(JSON.stringify({ error: "mfa_check_unavailable" }), { status: 503 }),
  });
  const res = await handleRequest(f.disconnectRequest(), f.deps);
  equal(res.status, 503, "status");
  equal((await res.json()).error, "mfa_check_unavailable", "error");
  equal(f.payrollWrites(), 0, "no payroll_connections update");
});

Deno.test("square-oauth /disconnect checks manager role before MFA and succeeds when MFA passes", async () => {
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

Deno.test("square-oauth answers 503, not a role refusal, when the role lookup fails", async () => {
  const f = makeFixture();
  f.deps.getCallerVenueRoles = () => Promise.reject(new VenueLookupError("down"));
  const res = await handleRequest(f.disconnectRequest(), f.deps);
  equal(res.status, 503, "status");
  equal((await res.json()).error, "temporarily_unavailable", "error");
  equal(f.payrollWrites(), 0, "nothing changed");
});

// The real supabase-js client over a stand-in PostgREST that applies the lookup's own filters.
const ENCRYPTION_KEY = btoa("e".repeat(32));
const OTHER_VENUE = "99999999-9999-4999-8999-999999999999";
type Row = { venue_id: string; status: string; external_account_id: string | null };

/** [pending]: a finished consent for account-1 that has not been activated yet. */
async function disconnect(rows: Row[], lookupFails = false, pending = false) {
  const f = makeFixture();
  const env = f.deps.env;
  f.deps.env = (name) => name === "PAYROLL_TOKEN_ENCRYPTION_KEY" ? ENCRYPTION_KEY : env(name);
  f.deps.createServiceClient = testClient;
  const token = await encryptToken("stored-token", ENCRYPTION_KEY, { venueId: VENUE_ID, provider: "square" });
  const revokes: Record<string, unknown>[] = [];
  let cleared = 0;
  let body: Record<string, unknown> = {};
  await withFetch((call) => {
    if (call.url.pathname.endsWith("/revoke")) {
      revokes.push(JSON.parse(call.body));
      return jsonReply({});
    }
    const q = call.url.searchParams;
    if (call.method === "PATCH") {
      cleared++;
      return new Response(null, { status: 204 });
    }
    if (!q.has("external_account_id")) {
      return jsonReply([{ encrypted_access_token: token, external_account_id: rows[0].external_account_id }]);
    }
    if (lookupFails) return dbDown();
    if (call.url.pathname.endsWith("/oauth_pending_connections")) {
      const usable = q.get("consumed_at") === "is.null" && (q.get("expires_at") ?? "").startsWith("gt.") &&
        q.get("external_account_id") === "eq.account-1" && q.get("provider") === "eq.square";
      return jsonReply(pending && usable ? [{ id: "pending-1" }] : []);
    }
    return jsonReply(rows.filter((row) =>
      q.get("external_account_id") === `eq.${row.external_account_id}` &&
      q.get("status") === `eq.${row.status}` && q.get("venue_id") !== `neq.${row.venue_id}` &&
      q.get("provider") === "eq.square"
    ));
  }, async () => {
    const res = await handleRequest(f.disconnectRequest(), f.deps);
    equal(res.status, 200, "status");
    body = await res.json();
  });
  equal(cleared, 1, "this venue's tokens are cleared");
  return { revokes, revoked: body.revoked };
}

const mine: Row = { venue_id: VENUE_ID, status: "connected", external_account_id: "account-1" };

const accessTokenOnly = (revokes: Record<string, unknown>[]) => revokes.map((r) => r.revoke_only_access_token ?? false);

Deno.test("square-oauth /disconnect ends the whole authorization when no other venue uses the merchant", async () => {
  for (const others of [
    [],
    [{ ...mine, venue_id: OTHER_VENUE, external_account_id: "account-2" }],
    [{ ...mine, venue_id: OTHER_VENUE, status: "disconnected" }],
  ]) {
    const { revokes, revoked } = await disconnect([mine, ...others]);
    equal([accessTokenOnly(revokes), revoked], [[false], true], "account-wide revoke");
  }
});

Deno.test("square-oauth /disconnect revokes only this venue's token when another venue shares the merchant", async () => {
  const { revokes, revoked } = await disconnect([mine, { ...mine, venue_id: OTHER_VENUE }]);
  equal([accessTokenOnly(revokes), revoked], [[true], true], "single-token revoke");
});

Deno.test("square-oauth /disconnect revokes nothing when it cannot check for other venues", async () => {
  const { revokes, revoked } = await disconnect([mine], true);
  equal([revokes.length, revoked], [0, false], "no revoke");
});

Deno.test("square-oauth /disconnect revokes one token while another consent is waiting to be activated", async () => {
  const { revokes, revoked } = await disconnect([mine], false, true);
  equal([accessTokenOnly(revokes), revoked], [[true], true], "single-token revoke");
});
