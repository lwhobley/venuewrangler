// QuickBooks Online (Intuit) OAuth2 connect/callback/complete/disconnect for payroll push. Same
// two-step connect flow as square-oauth (audit B-04): /callback parks the encrypted tokens in
// oauth_pending_connections and redirects the app with a one-time nonce; POST /complete
// (authenticated, same user) activates the connection. See _shared/oauth-connections.ts.
//
// NOT independently verified against a live Intuit sandbox app (none was available in this
// environment). The authorize/token endpoint URLs below are Intuit's long-standing, stable,
// publicly documented OAuth2 endpoints, but confirm against
// https://developer.intuit.com/app/developer/qbo/docs/develop/authentication-and-authorization/oauth-2.0
// before relying on this in production — in particular the exact `scope` value needed for
// payroll-push vs. plain accounting access.
import { corsHeaders, handleCorsPreflight, serveWithCors } from "../_shared/cors.ts";
import { createServiceClient, createUserClient } from "../_shared/supabase-clients.ts";
import {
  getCallerVenueRoles,
  isCurrentVenueManager,
  isManager,
  isUuid,
  venueLookupUnavailable,
} from "../_shared/venue-auth.ts";
import { decryptToken, signOAuthState, verifyOAuthState } from "../_shared/crypto.ts";
import {
  accountUsedByAnotherVenue,
  handleCompleteRequest,
  OAUTH_FETCH_TIMEOUT_MS,
  oauthJson as jsonResponse,
  recheckAfterExchange,
  storePendingConnection,
  withQuery,
} from "../_shared/oauth-connections.ts";
import { initObservability, captureException, flushObservability } from "../_shared/observability.ts";
import { enforceRateLimit } from "../_shared/rate-limit.ts";
import { requireCallerMfa } from "../_shared/mfa.ts";

initObservability();

const AUTHORIZE_URL = "https://appcenter.intuit.com/connect/oauth2";
const TOKEN_URL = "https://oauth.platform.intuit.com/oauth2/v1/tokens/bearer";
const REVOKE_URL = "https://developer.api.intuit.com/v2/oauth2/tokens/revoke";

// Intuit offers no read-only variant of the accounting scope (com.intuit.quickbooks.accounting
// is read/write; the only other QuickBooks scope, com.intuit.quickbooks.payment, is for the
// Payments API), so this is the narrowest scope that exists. Nothing in this codebase writes to
// QuickBooks yet; override with QUICKBOOKS_OAUTH_SCOPES only if Intuit adds a narrower scope.
const DEFAULT_SCOPES = "com.intuit.quickbooks.accounting";

function redirectResponse(url: string): Response {
  return new Response(null, {
    status: 302,
    headers: {
      ...corsHeaders,
      Location: url,
      "Cache-Control": "no-store",
      "Referrer-Policy": "no-referrer",
    },
  });
}

// Best-effort revoke of the stored QuickBooks refresh token (Intuit revokes the access token it
// issued along with it). Never throws and never blocks disconnect: returns false on failure.
async function postQuickBooksRevoke(
  refreshToken: string,
  clientId: string,
  clientSecret: string,
): Promise<boolean> {
  try {
    const response = await fetch(REVOKE_URL, {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        Accept: "application/json",
        Authorization: `Basic ${btoa(`${clientId}:${clientSecret}`)}`,
      },
      body: JSON.stringify({ token: refreshToken }),
      signal: AbortSignal.timeout(OAUTH_FETCH_TIMEOUT_MS),
    });
    if (!response.ok) {
      // Status only — provider error bodies can include truncated tokens or client metadata.
      console.error("QuickBooks token revoke failed", response.status);
      await response.body?.cancel();
      return false;
    }
    return true;
  } catch (error) {
    console.error("QuickBooks token revoke threw", error);
    return false;
  }
}

// Intuit has no single-token revoke: revoking drops the whole company connection. So it is skipped
// (returns false) while another connected venue uses the same company, on disconnect and when a
// reconnect replaces this venue's company with a different one.
async function revokeQuickBooksRefreshToken(
  serviceClient: ReturnType<typeof createServiceClient>,
  venueId: string,
  encryptionKey: string,
  clientId: string,
  clientSecret: string,
): Promise<boolean> {
  try {
    const { data: connection, error } = await serviceClient
      .from("payroll_connections")
      .select("encrypted_refresh_token, external_account_id")
      .eq("venue_id", venueId)
      .eq("provider", "quickbooks")
      .maybeSingle();
    if (error || !connection?.encrypted_refresh_token) return false;
    if (await accountUsedByAnotherVenue(serviceClient, "quickbooks", venueId, connection.external_account_id)) {
      return false;
    }

    const refreshToken = await decryptToken(connection.encrypted_refresh_token, encryptionKey, {
      venueId,
      provider: "quickbooks",
    });
    return await postQuickBooksRevoke(refreshToken, clientId, clientSecret);
  } catch (error) {
    console.error("QuickBooks token revoke threw", error);
    return false;
  }
}

export interface QuickBooksOAuthDeps {
  env: (name: string) => string | undefined;
  createUserClient: typeof createUserClient;
  createServiceClient: typeof createServiceClient;
  getCallerVenueRoles: typeof getCallerVenueRoles;
  requireCallerMfa: typeof requireCallerMfa;
  enforceRateLimit: typeof enforceRateLimit;
}

const defaultDeps: QuickBooksOAuthDeps = {
  env: (name) => Deno.env.get(name),
  createUserClient,
  createServiceClient,
  getCallerVenueRoles,
  requireCallerMfa,
  enforceRateLimit,
};

async function requireVenueManager(
  authHeader: string | null,
  venueId: string,
  deps: QuickBooksOAuthDeps,
): Promise<{ userId: string } | { error: Response }> {
  if (!authHeader) {
    return { error: jsonResponse({ error: "missing_authorization_header" }, 401) };
  }
  const userClient = deps.createUserClient(authHeader);
  const { data: userData, error: userError } = await userClient.auth.getUser();
  if (userError || !userData?.user) {
    return { error: jsonResponse({ error: "invalid_or_expired_session" }, 401) };
  }
  // Org owners/admins hold org-level memberships (venue_id null) — cover both rows.
  let callerRoles;
  try {
    callerRoles = await deps.getCallerVenueRoles(userClient, userData.user.id, venueId);
  } catch (error) {
    return { error: venueLookupUnavailable(error) };
  }
  if (!callerRoles) {
    return { error: jsonResponse({ error: "not_a_venue_manager" }, 403) };
  }
  if (!isManager(callerRoles.roles)) {
    return { error: jsonResponse({ error: "not_a_venue_manager" }, 403) };
  }
  return { userId: userData.user.id };
}

if (import.meta.main) {
  serveWithCors(async (req) => {
    const preflight = handleCorsPreflight(req);
    if (preflight) return preflight;

    try {
      return await handleRequest(req);
    } catch (error) {
      console.error("quickbooks-oauth: unexpected error", error);
      captureException(error, { function: "quickbooks-oauth", path: new URL(req.url).pathname });
      await flushObservability();
      // The browser is waiting on /callback, so send it to the error page rather than JSON.
      const oauthErrorUrl = Deno.env.get("PAYROLL_OAUTH_ERROR_URL") ?? "venuewrangler://integrations/error";
      if (new URL(req.url).pathname.endsWith("/callback")) {
        return redirectResponse(withQuery(oauthErrorUrl, { provider: "quickbooks", reason: "internal_error" }));
      }
      return jsonResponse({ error: "internal_error" }, 500);
    }
  });
}

export async function handleRequest(
  req: Request,
  deps: QuickBooksOAuthDeps = defaultDeps,
): Promise<Response> {
  const url = new URL(req.url);
  const encryptionKey = deps.env("PAYROLL_TOKEN_ENCRYPTION_KEY");
  // Separate HMAC key for OAuth state signing, never the AES-GCM data key. No fallback to
  // PAYROLL_TOKEN_ENCRYPTION_KEY: a missing key fails closed with the not-configured error.
  const stateSigningKey = deps.env("OAUTH_STATE_SIGNING_KEY");
  const clientId = deps.env("QUICKBOOKS_CLIENT_ID");
  const clientSecret = deps.env("QUICKBOOKS_CLIENT_SECRET");
  const redirectUri = deps.env("QUICKBOOKS_REDIRECT_URI");
  const scopes = deps.env("QUICKBOOKS_OAUTH_SCOPES") ?? DEFAULT_SCOPES;

  if (!encryptionKey || !stateSigningKey || !clientId || !clientSecret || !redirectUri) {
    console.error("quickbooks-oauth is not fully configured");
    if (url.pathname.endsWith("/callback")) {
      const errorUrl = deps.env("PAYROLL_OAUTH_ERROR_URL") ?? "venuewrangler://integrations/error";
      return redirectResponse(withQuery(errorUrl, { provider: "quickbooks", reason: "not_configured" }));
    }
    return jsonResponse({ error: "billing_not_configured" }, 500);
  }

  if (url.pathname.endsWith("/connect") && req.method === "POST") {
    let payload: { venue_id?: string };
    try {
      payload = await req.json();
    } catch {
      return jsonResponse({ error: "invalid_json_body" }, 400);
    }
    if (!payload || typeof payload !== "object" || Array.isArray(payload)) {
      return jsonResponse({ error: "invalid_json_body" }, 400);
    }
    if (!payload.venue_id) return jsonResponse({ error: "missing_venue_id" }, 400);
    if (!isUuid(payload.venue_id)) return jsonResponse({ error: "invalid_venue_id" }, 400);

    const auth = await requireVenueManager(req.headers.get("Authorization"), payload.venue_id, deps);
    if ("error" in auth) return auth.error;
    // MFA step-up before minting a consent link (audit F04), after the manager check.
    const mfaBlocked = await deps.requireCallerMfa(deps.createUserClient(req.headers.get("Authorization")!));
    if (mfaBlocked) return mfaBlocked;

    const limited = await deps.enforceRateLimit(
      deps.createServiceClient(),
      `oauth-connect:quickbooks:user:${auth.userId}`,
      30,
      3600,
      { failOpen: true },
    );
    if (limited) return limited;

    const state = await signOAuthState(
      { venue_id: payload.venue_id, user_id: auth.userId, aud: "quickbooks" },
      stateSigningKey,
    );
    const authorizeUrl = new URL(AUTHORIZE_URL);
    authorizeUrl.searchParams.set("client_id", clientId);
    authorizeUrl.searchParams.set("redirect_uri", redirectUri);
    authorizeUrl.searchParams.set("response_type", "code");
    authorizeUrl.searchParams.set("scope", scopes);
    authorizeUrl.searchParams.set("state", state);

    return jsonResponse({ url: authorizeUrl.toString() });
  }

  if (url.pathname.endsWith("/callback") && req.method === "GET") {
    const code = url.searchParams.get("code");
    const state = url.searchParams.get("state");
    const realmId = url.searchParams.get("realmId");
    const errorUrl = Deno.env.get("PAYROLL_OAUTH_ERROR_URL") ?? "venuewrangler://integrations/error";
    const successUrl =
      Deno.env.get("PAYROLL_OAUTH_SUCCESS_URL") ?? "venuewrangler://integrations/connected";

    if (!code || !state) {
      return redirectResponse(withQuery(errorUrl, { provider: "quickbooks", reason: "missing_code_or_state" }));
    }

    const statePayload = await verifyOAuthState(state, stateSigningKey, "quickbooks");
    if (!statePayload) {
      return redirectResponse(withQuery(errorUrl, { provider: "quickbooks", reason: "invalid_state" }));
    }

    const serviceClient = createServiceClient();
    if (!await isCurrentVenueManager(serviceClient, statePayload.user_id, statePayload.venue_id)) {
      return redirectResponse(withQuery(errorUrl, { provider: "quickbooks", reason: "authorization_revoked" }));
    }

    const tokenResponse = await fetch(TOKEN_URL, {
      method: "POST",
      headers: {
        "Content-Type": "application/x-www-form-urlencoded",
        Authorization: `Basic ${btoa(`${clientId}:${clientSecret}`)}`,
      },
      body: new URLSearchParams({
        grant_type: "authorization_code",
        code,
        redirect_uri: redirectUri,
      }),
      signal: AbortSignal.timeout(OAUTH_FETCH_TIMEOUT_MS),
    });

    if (!tokenResponse.ok) {
      console.error("QuickBooks token exchange failed", tokenResponse.status);
      await tokenResponse.body?.cancel();
      return redirectResponse(withQuery(errorUrl, { provider: "quickbooks", reason: "token_exchange_failed" }));
    }

    const tokenData = await tokenResponse.json();
    if (!tokenData?.access_token) {
      console.error("QuickBooks token exchange returned no access_token");
      return redirectResponse(withQuery(errorUrl, { provider: "quickbooks", reason: "token_exchange_failed" }));
    }
    // Not revoked: Intuit would drop the whole company connection, which another venue may share.
    const refused = await recheckAfterExchange(
      () => isCurrentVenueManager(serviceClient, statePayload.user_id, statePayload.venue_id),
      null,
    );
    if (refused) return redirectResponse(withQuery(errorUrl, { provider: "quickbooks", reason: refused }));

    // Park the encrypted tokens; the connection is activated only by POST /complete.
    const stored = await storePendingConnection(serviceClient, {
      provider: "quickbooks",
      state: statePayload,
      encryptionKey,
      revokeTokens: ({ accessToken, refreshToken }) =>
        postQuickBooksRevoke(refreshToken ?? accessToken, clientId, clientSecret),
      tokens: {
        accessToken: tokenData.access_token,
        refreshToken: tokenData.refresh_token ?? null,
        tokenExpiresAt: tokenData.expires_in
          ? new Date(Date.now() + tokenData.expires_in * 1000).toISOString()
          : null,
        externalAccountId: realmId,
      },
    });
    if (!stored.ok) {
      return redirectResponse(withQuery(errorUrl, { provider: "quickbooks", reason: stored.reason }));
    }

    return redirectResponse(withQuery(successUrl, { provider: "quickbooks", nonce: stored.nonce }));
  }

  if (url.pathname.endsWith("/complete") && req.method === "POST") {
    return await handleCompleteRequest({
      req,
      provider: "quickbooks",
      serviceClient: deps.createServiceClient(),
      createUserClient: deps.createUserClient,
      getCallerVenueRoles: deps.getCallerVenueRoles,
      requireMfa: deps.requireCallerMfa,
      encryptionKey,
      revokePrevious: (venueId) =>
        revokeQuickBooksRefreshToken(
          deps.createServiceClient(),
          venueId,
          encryptionKey,
          clientId,
          clientSecret,
        ),
    });
  }

  if (url.pathname.endsWith("/disconnect") && req.method === "POST") {
    let payload: { venue_id?: string };
    try {
      payload = await req.json();
    } catch {
      return jsonResponse({ error: "invalid_json_body" }, 400);
    }
    if (!payload || typeof payload !== "object" || Array.isArray(payload)) {
      return jsonResponse({ error: "invalid_json_body" }, 400);
    }
    if (!payload.venue_id) return jsonResponse({ error: "missing_venue_id" }, 400);
    if (!isUuid(payload.venue_id)) return jsonResponse({ error: "invalid_venue_id" }, 400);

    const auth = await requireVenueManager(req.headers.get("Authorization"), payload.venue_id, deps);
    if ("error" in auth) return auth.error;
    // MFA step-up before disconnecting the payroll integration (audit F04), after the manager check.
    const mfaBlocked = await deps.requireCallerMfa(deps.createUserClient(req.headers.get("Authorization")!));
    if (mfaBlocked) return mfaBlocked;

    const serviceClient = deps.createServiceClient();
    const limited = await deps.enforceRateLimit(
      serviceClient,
      `oauth-disconnect:quickbooks:user:${auth.userId}`,
      30,
      3600,
      { failOpen: true },
    );
    if (limited) return limited;
    // Revoke before clearing our copy; a failed revoke still lets the disconnect proceed.
    const revoked = await revokeQuickBooksRefreshToken(
      serviceClient,
      payload.venue_id,
      encryptionKey,
      clientId,
      clientSecret,
    );
    const { error } = await serviceClient
      .from("payroll_connections")
      .update({
        status: "disconnected",
        encrypted_access_token: null,
        encrypted_refresh_token: null,
        token_expires_at: null,
      })
      .eq("venue_id", payload.venue_id)
      .eq("provider", "quickbooks");

    if (error) {
      console.error("failed to disconnect QuickBooks", error);
      return jsonResponse({ error: "disconnect_failed" }, 500);
    }
    return jsonResponse({ disconnected: true, revoked });
  }

  return jsonResponse({ error: "not_found" }, 404);
}
