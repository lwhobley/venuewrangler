import type { SupabaseClient } from "@supabase/supabase-js";
import { decryptToken, encryptToken, signOAuthState, verifyOAuthState } from "./crypto.ts";
import { handleCompleteRequest, recheckAfterExchange, storePendingConnection, withQuery } from "./oauth-connections.ts";
import { isUuid, VenueLookupError } from "./venue-auth.ts";

const encryptionKey = btoa("e".repeat(32));
const signingKey = btoa("s".repeat(32));
const VENUE = "11111111-1111-1111-1111-111111111111";
const USER = "22222222-2222-2222-2222-222222222222";
const ORG = "33333333-3333-3333-3333-333333333333";

Deno.test("withQuery appends to links with and without an existing query", () => {
  if (withQuery("venuewrangler://integrations/connected", { provider: "square", nonce: "n" }) !==
    "venuewrangler://integrations/connected?provider=square&nonce=n") throw new Error("plain");
  if (withQuery("https://x.test/p?a=1", { nonce: "n" }) !== "https://x.test/p?a=1&nonce=n") {
    throw new Error("existing query");
  }
});

Deno.test("isUuid accepts only canonical uuids", () => {
  if (!isUuid(VENUE)) throw new Error("valid uuid rejected");
  for (const bad of ["", "x", `${VENUE},venue_id.is.null`, `${VENUE})`, null, undefined, 5]) {
    if (isUuid(bad)) throw new Error(`accepted ${String(bad)}`);
  }
});

// Minimal fake of the PostgREST calls storePendingConnection makes.
function fakeServiceClient(insertError: { code?: string } | null) {
  const inserted: Record<string, unknown>[] = [];
  const client = {
    from(table: string) {
      return {
        delete() {
          return { eq: () => ({ lt: () => Promise.resolve({ error: null }) }) };
        },
        select() {
          const chain = {
            eq: () => chain,
            is: () => chain,
            lt: () => chain,
            limit: () => Promise.resolve({ data: [], error: null }),
            maybeSingle: () => Promise.resolve({ data: { organization_id: ORG }, error: null }),
          };
          return chain;
        },
        insert(row: Record<string, unknown>) {
          if (table === "oauth_pending_connections") inserted.push(row);
          return Promise.resolve({ error: insertError });
        },
      };
    },
  } as unknown as SupabaseClient;
  return { client, inserted };
}

Deno.test("storePendingConnection stores encrypted tokens under a completion nonce distinct from the state nonce", async () => {
  const stateToken = await signOAuthState({ venue_id: VENUE, user_id: USER, aud: "square" }, signingKey);
  const state = (await verifyOAuthState(stateToken, signingKey, "square"))!;
  const { client, inserted } = fakeServiceClient(null);

  const result = await storePendingConnection(client, {
    provider: "square",
    state,
    encryptionKey,
    tokens: {
      accessToken: "access-123",
      refreshToken: "refresh-456",
      tokenExpiresAt: null,
      externalAccountId: "merchant-1",
    },
  });
  if (!result.ok) throw new Error(`store failed: ${result.reason}`);

  // The nonce handed to the browser must not be derivable from anything in the signed state,
  // which the (possibly malicious) flow initiator also holds.
  if (result.nonce === state.nonce) throw new Error("completion nonce equals the state nonce");

  const row = inserted[0];
  if (row.id !== result.nonce || row.state_nonce !== state.nonce) throw new Error("wrong ids");
  if (row.user_id !== USER || row.venue_id !== VENUE || row.organization_id !== ORG) {
    throw new Error("wrong ownership columns");
  }
  const access = row.encrypted_access_token as string;
  if (access.includes("access-123") || !access.startsWith("v1.")) throw new Error("not encrypted v1");
  const context = { venueId: VENUE, provider: "square" } as const;
  if (await decryptToken(access, encryptionKey, context) !== "access-123") throw new Error("access");
  if (await decryptToken(row.encrypted_refresh_token as string, encryptionKey, context) !== "refresh-456") {
    throw new Error("refresh");
  }
});

Deno.test("storePendingConnection reports a replayed state (unique violation)", async () => {
  const stateToken = await signOAuthState({ venue_id: VENUE, user_id: USER, aud: "gusto" }, signingKey);
  const state = (await verifyOAuthState(stateToken, signingKey, "gusto"))!;
  const { client } = fakeServiceClient({ code: "23505" });
  const result = await storePendingConnection(client, {
    provider: "gusto",
    state,
    encryptionKey,
    tokens: { accessToken: "a", refreshToken: null, tokenExpiresAt: null, externalAccountId: null },
  });
  if (result.ok || result.reason !== "state_reused") throw new Error("replay not detected");
});

// The tokens were just issued by the provider; if they cannot be parked, nothing else would ever
// revoke them.
Deno.test("storePendingConnection revokes the just-exchanged grant when it cannot be stored", async () => {
  const stateToken = await signOAuthState({ venue_id: VENUE, user_id: USER, aud: "square" }, signingKey);
  const state = (await verifyOAuthState(stateToken, signingKey, "square"))!;
  const tokens = { accessToken: "fresh-access", refreshToken: "fresh-refresh", tokenExpiresAt: null, externalAccountId: null };
  const revoked: Array<{ accessToken: string; refreshToken: string | null }> = [];

  const result = await storePendingConnection(fakeServiceClient({ code: "XX000" }).client, {
    provider: "square",
    state,
    encryptionKey,
    tokens,
    revokeTokens: (grant) => {
      revoked.push(grant);
      return Promise.resolve(true);
    },
  });
  if (result.ok || result.reason !== "storage_failed") throw new Error("storage failure not reported");
  if (revoked.length !== 1 || revoked[0].accessToken !== "fresh-access" || revoked[0].refreshToken !== "fresh-refresh") {
    throw new Error("the unstored grant was not revoked");
  }

  // A failing revoke must not replace the original failure.
  const masked = await storePendingConnection(fakeServiceClient({ code: "23505" }).client, {
    provider: "square",
    state,
    encryptionKey,
    tokens,
    revokeTokens: () => Promise.reject(new Error("provider down")),
  });
  if (masked.ok || masked.reason !== "state_reused") throw new Error("revoke failure masked the store failure");
});

// Intuit revocation drops the whole company connection, which other rows may share.
Deno.test("storePendingConnection leaves an unstored QuickBooks grant alone", async () => {
  const stateToken = await signOAuthState({ venue_id: VENUE, user_id: USER, aud: "quickbooks" }, signingKey);
  const state = (await verifyOAuthState(stateToken, signingKey, "quickbooks"))!;
  let revokes = 0;
  const result = await storePendingConnection(fakeServiceClient({ code: "XX000" }).client, {
    provider: "quickbooks",
    state,
    encryptionKey,
    tokens: { accessToken: "a", refreshToken: "r", tokenExpiresAt: null, externalAccountId: "realm-1" },
    revokeTokens: () => {
      revokes++;
      return Promise.resolve(true);
    },
  });
  if (result.ok || result.reason !== "storage_failed") throw new Error("storage failure not reported");
  if (revokes !== 0) throw new Error("a QuickBooks grant was revoked on a store failure");
});

// A consent flow nobody completed leaves a live grant at the provider: it is revoked, then deleted.
Deno.test("storePendingConnection revokes abandoned pending grants before deleting them", async () => {
  const context = { venueId: VENUE, provider: "square" as const };
  const staleRow = {
    id: "stale-row-1",
    venue_id: VENUE,
    encrypted_access_token: await encryptToken("stale-access", encryptionKey, context),
    encrypted_refresh_token: await encryptToken("stale-refresh", encryptionKey, context),
  };
  const deletedIds: string[] = [];
  const staleDeleteProviders: string[] = [];
  const inserted: Record<string, unknown>[] = [];
  const client = {
    from(table: string) {
      return {
        select(columns: string) {
          if (columns.includes("encrypted_access_token")) {
            // revokeAbandonedPending: select(...).eq().is().lt().limit()
            const chain = {
              eq: () => chain,
              is: () => chain,
              lt: () => chain,
              limit: () => Promise.resolve({ data: [staleRow], error: null }),
            };
            return chain;
          }
          return {
            eq: () => ({
              maybeSingle: () => Promise.resolve({ data: { organization_id: ORG }, error: null }),
            }),
          };
        },
        delete() {
          return {
            // delete().eq("id", ...) removes one row; delete().eq("provider", ...).lt() is the
            // stale-row cleanup.
            eq: (column: string, value: string) => {
              if (column === "id") deletedIds.push(value);
              return Object.assign(Promise.resolve({ error: null }), {
                lt: () => {
                  staleDeleteProviders.push(value);
                  return Promise.resolve({ error: null });
                },
              });
            },
          };
        },
        insert(row: Record<string, unknown>) {
          if (table === "oauth_pending_connections") inserted.push(row);
          return Promise.resolve({ error: null });
        },
      };
    },
  } as unknown as SupabaseClient;

  const stateToken = await signOAuthState({ venue_id: VENUE, user_id: USER, aud: "square" }, signingKey);
  const state = (await verifyOAuthState(stateToken, signingKey, "square"))!;
  const revoked: Array<{ accessToken: string; refreshToken: string | null }> = [];

  const result = await storePendingConnection(client, {
    provider: "square",
    state,
    encryptionKey,
    revokeTokens: (tokens) => {
      revoked.push(tokens);
      return Promise.resolve(true);
    },
    tokens: { accessToken: "fresh", refreshToken: null, tokenExpiresAt: null, externalAccountId: null },
  });

  if (!result.ok) throw new Error("store failed");
  if (revoked.length !== 1 || revoked[0].accessToken !== "stale-access" || revoked[0].refreshToken !== "stale-refresh") {
    throw new Error("the abandoned grant was not revoked with its decrypted tokens");
  }
  if (deletedIds.join() !== "stale-row-1") throw new Error("the abandoned row was not deleted");
  // Other providers' stale rows must go through their own revoke pass, not this delete.
  if (staleDeleteProviders.join() !== "square") {
    throw new Error("the stale-row cleanup was not scoped to the current provider");
  }
  if (inserted.length !== 1) throw new Error("the new pending row was not stored");
});

// A retried QuickBooks connect: the abandoned row and the grant being stored are for the same
// company, and Intuit revocation would drop the new tokens along with the old ones.
Deno.test("storePendingConnection does not revoke an abandoned QuickBooks grant for the company being connected", async () => {
  const context = { venueId: VENUE, provider: "quickbooks" as const };
  const abandoned = async (id: string, realm: string) => ({
    id,
    venue_id: VENUE,
    external_account_id: realm,
    encrypted_access_token: await encryptToken(`${id}-access`, encryptionKey, context),
    encrypted_refresh_token: await encryptToken(`${id}-refresh`, encryptionKey, context),
  });
  const rows = [await abandoned("same-realm", "realm-1"), await abandoned("other-realm", "realm-2")];
  const deletedIds: string[] = [];
  const client = {
    from(table: string) {
      return {
        select() {
          const chain = {
            eq: () => chain,
            is: () => chain,
            lt: () => chain,
            // Pending rows to clean up; no live payroll connection for either company.
            limit: () =>
              Promise.resolve({ data: table === "oauth_pending_connections" ? rows : [], error: null }),
            maybeSingle: () => Promise.resolve({ data: { organization_id: ORG }, error: null }),
          };
          return chain;
        },
        delete() {
          return {
            eq: (column: string, value: string) => {
              if (column === "id") deletedIds.push(value);
              const done = Promise.resolve({ error: null });
              return Object.assign(done, { is: () => done, lt: () => done });
            },
          };
        },
        insert: () => Promise.resolve({ error: null }),
      };
    },
  } as unknown as SupabaseClient;

  const stateToken = await signOAuthState({ venue_id: VENUE, user_id: USER, aud: "quickbooks" }, signingKey);
  const state = (await verifyOAuthState(stateToken, signingKey, "quickbooks"))!;
  const revoked: string[] = [];

  const result = await storePendingConnection(client, {
    provider: "quickbooks",
    state,
    encryptionKey,
    revokeTokens: ({ refreshToken }) => {
      revoked.push(String(refreshToken));
      return Promise.resolve(true);
    },
    tokens: { accessToken: "fresh", refreshToken: "fresh-refresh", tokenExpiresAt: null, externalAccountId: "realm-1" },
  });

  if (!result.ok) throw new Error("store failed");
  if (revoked.join() !== "other-realm-refresh") {
    throw new Error(`expected only the other company's grant to be revoked, got [${revoked.join()}]`);
  }
  if (deletedIds.join() !== "same-realm,other-realm") throw new Error("abandoned rows were not deleted");
});

// /complete: a service client whose only table read is the pending-connection lookup. Any update
// (the atomic consume) is recorded so the test can prove the nonce was not spent.
function completeServiceClient(calls: string[]): SupabaseClient {
  const chain = (table: string): unknown => {
    const builder: Record<string, unknown> = {
      select: () => builder,
      eq: () => builder,
      is: () => builder,
      gt: () => builder,
      update: () => {
        calls.push(`update:${table}`);
        return builder;
      },
      maybeSingle: () =>
        Promise.resolve({
          data: { venue_id: VENUE, user_id: USER, provider: "square" },
          error: null,
        }),
    };
    return builder;
  };
  return {
    from: (table: string) => chain(table),
    rpc: () => Promise.resolve({ data: true, error: null }),
  } as unknown as SupabaseClient;
}

Deno.test("oauth /complete requires the MFA step-up before consuming the nonce", async () => {
  const calls: string[] = [];
  const res = await handleCompleteRequest({
    req: new Request("https://example.test/square-oauth/complete", {
      method: "POST",
      headers: { Authorization: "Bearer user-jwt", "Content-Type": "application/json" },
      body: JSON.stringify({ nonce: "44444444-4444-4444-8444-444444444444" }),
    }),
    provider: "square",
    serviceClient: completeServiceClient(calls),
    encryptionKey,
    revokePrevious: () => Promise.resolve(true),
    createUserClient: () =>
      ({
        auth: { getUser: () => Promise.resolve({ data: { user: { id: USER } }, error: null }) },
      }) as unknown as SupabaseClient,
    getCallerVenueRoles: () => Promise.resolve({ organizationId: ORG, roles: ["venue_manager"] }),
    requireMfa: () =>
      Promise.resolve(new Response(JSON.stringify({ error: "mfa_required" }), { status: 403 })),
  });
  if (res.status !== 403) throw new Error(`expected 403, got ${res.status}`);
  if ((await res.json()).error !== "mfa_required") throw new Error("wrong error body");
  if (calls.includes("update:oauth_pending_connections")) {
    throw new Error("the pending connection must not be consumed when MFA is required");
  }
});

Deno.test("oauth /complete answers 503 without consuming the nonce when the role lookup fails", async () => {
  const calls: string[] = [];
  const res = await handleCompleteRequest({
    req: new Request("https://example.test/square-oauth/complete", {
      method: "POST",
      headers: { Authorization: "Bearer user-jwt", "Content-Type": "application/json" },
      body: JSON.stringify({ nonce: "44444444-4444-4444-8444-444444444444" }),
    }),
    provider: "square",
    serviceClient: completeServiceClient(calls),
    encryptionKey,
    revokePrevious: () => Promise.resolve(true),
    createUserClient: () =>
      ({
        auth: { getUser: () => Promise.resolve({ data: { user: { id: USER } }, error: null }) },
      }) as unknown as SupabaseClient,
    getCallerVenueRoles: () => Promise.reject(new VenueLookupError("down")),
    requireMfa: () => Promise.resolve(null),
  });
  if (res.status !== 503) throw new Error(`expected 503, got ${res.status}`);
  if ((await res.json()).error !== "temporarily_unavailable") throw new Error("wrong error body");
  if (calls.includes("update:oauth_pending_connections")) throw new Error("the nonce was consumed");
});

Deno.test("recheckAfterExchange ends the new grant unless the person is still a manager", async () => {
  for (
    const [check, expected, ends] of [
      [() => Promise.resolve(true), null, 0],
      [() => Promise.resolve(false), "authorization_revoked", 1],
      [() => Promise.reject(new VenueLookupError("down")), "temporarily_unavailable", 1],
    ] as const
  ) {
    let revokes = 0;
    const reason = await recheckAfterExchange(check, () => Promise.resolve(revokes++));
    if (reason !== expected || revokes !== ends) throw new Error(`${reason}, ${revokes} revokes`);
    if (await recheckAfterExchange(check, null) !== expected) throw new Error("without a revoke");
  }
});
