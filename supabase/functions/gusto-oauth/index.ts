// Gusto OAuth2 connect/callback/complete/disconnect for payroll push. Same two-step connect
// flow as square-oauth (audit B-04): /callback parks the encrypted tokens in
// oauth_pending_connections and redirects the app with a one-time nonce; POST /complete
// (authenticated, same user) activates the connection. See _shared/oauth-connections.ts.
//
// NOT independently verified against a live Gusto sandbox app (none was available in this
// environment). Endpoint shapes follow Gusto's published OAuth2 docs; confirm against
// https://docs.gusto.com/authentication-authorization/docs/oauth2-overview before relying on
// this in production. GUSTO_API_BASE has no default and must be set explicitly.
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

// Read-only by default until payroll push ships. NEEDS VERIFICATION against the scopes enabled
// on the Gusto application (names follow Gusto's granular "<resource>:read" scopes); override
// with GUSTO_OAUTH_SCOPES (space-separated) to match what the app registration actually grants.
// Set GUSTO_OAUTH_SCOPES to an empty string to omit the `scope` parameter entirely, which keeps
// the previous behaviour of letting the application registration decide.
const DEFAULT_SCOPES = "companies:read employees:read payrolls:read";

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

// Best-effort provider-side revoke of the stored Gusto access token. Never throws and never
// blocks disconnect: returns false on any failure and the caller reports it as `revoked: false`.
async function postGustoRevoke(
  accessToken: string,
  apiBase: string,
  clientId: string,
  clientSecret: string,
): Promise<boolean> {
  try {
    const response = await fetch(`${apiBase}/oauth/revoke`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ client_id: clientId, client_secret: clientSecret, token: accessToken }),
      signal: AbortSignal.timeout(OAUTH_FETCH_TIMEOUT_MS),
    });
    if (!response.ok) {
      // Status only — provider error bodies can include truncated tokens or client metadata.
      console.error("Gusto token revoke failed", response.status);
      await response.body?.cancel();
      return false;
    }
    return true;
  } catch (error) {
    console.error("Gusto token revoke threw", error);
    return false;
  }
}

async function revokeGustoAccessToken(
  serviceClient: ReturnType<typeof createServiceClient>,
  venueId: string,
  encryptionKey: string,
  apiBase: string,
  clientId: string,
  clientSecret: string,
): Promise<boolean> {
  try {
    const { data: connection, error } = await serviceClient
      .from("payroll_connections")
      .select("encrypted_access_token")
      .eq("venue_id", venueId)
      .eq("provider", "gusto")
      .maybeSingle();
    if (error || !connection?.encrypted_access_token) return false;

    const accessToken = await decryptToken(connection.encrypted_access_token, encryptionKey, {
      venueId,
      provider: "gusto",
    });
    return await postGustoRevoke(accessToken, apiBase, clientId, clientSecret);
  } catch (error) {
    console.error("Gusto token revoke threw", error);
    return false;
  }
}

export interface GustoOAuthDeps {
  env: (name: string) => string | undefined;
  createUserClient: typeof createUserClient;
  createServiceClient: typeof createServiceClient;
  getCallerVenueRoles: typeof getCallerVenueRoles;
  requireCallerMfa: typeof requireCallerMfa;
  enforceRateLimit: typeof enforceRateLimit;
}

const defaultDeps: GustoOAuthDeps = {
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
  deps: GustoOAuthDeps,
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
      console.error("gusto-oauth: unexpected error", error);
      captureException(error, { function: "gusto-oauth", path: new URL(req.url).pathname });
      await flushObservability();
      // The browser is waiting on /callback, so send it to the error page rather than JSON.
      const oauthErrorUrl = Deno.env.get("PAYROLL_OAUTH_ERROR_URL") ?? "venuewrangler://integrations/error";
      if (new URL(req.url).pathname.endsWith("/callback")) {
        return redirectResponse(withQuery(oauthErrorUrl, { provider: "gusto", reason: "internal_error" }));
      }
      return jsonResponse({ error: "internal_error" }, 500);
    }
  });
}

export async function handleRequest(
  req: Request,
  deps: GustoOAuthDeps = defaultDeps,
): Promise<Response> {
  const url = new URL(req.url);
  const encryptionKey = deps.env("PAYROLL_TOKEN_ENCRYPTION_KEY");
  // Separate HMAC key for OAuth state signing, never the AES-GCM data key. No fallback to
  // PAYROLL_TOKEN_ENCRYPTION_KEY: a missing key fails closed with the not-configured error.
  const stateSigningKey = deps.env("OAUTH_STATE_SIGNING_KEY");
  // No sandbox default: GUSTO_API_BASE must be set explicitly (demo or production).
  const apiBase = deps.env("GUSTO_API_BASE");
  const clientId = deps.env("GUSTO_CLIENT_ID");
  const clientSecret = deps.env("GUSTO_CLIENT_SECRET");
  const redirectUri = deps.env("GUSTO_REDIRECT_URI");
  const scopes = deps.env("GUSTO_OAUTH_SCOPES") ?? DEFAULT_SCOPES;

  if (!encryptionKey || !stateSigningKey || !apiBase || !clientId || !clientSecret || !redirectUri) {
    console.error("gusto-oauth is not fully configured");
    // Callbacks must redirect (the browser is waiting), API calls get JSON.
    if (url.pathname.endsWith("/callback")) {
      const errorUrl = deps.env("PAYROLL_OAUTH_ERROR_URL") ?? "venuewrangler://integrations/error";
      return redirectResponse(withQuery(errorUrl, { provider: "gusto", reason: "not_configured" }));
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
      `oauth-connect:gusto:user:${auth.userId}`,
      30,
      3600,
      { failOpen: true },
    );
    if (limited) return limited;

    const state = await signOAuthState(
      { venue_id: payload.venue_id, user_id: auth.userId, aud: "gusto" },
      stateSigningKey,
    );
    const authorizeUrl = new URL(`${apiBase}/oauth/authorize`);
    authorizeUrl.searchParams.set("client_id", clientId);
    authorizeUrl.searchParams.set("redirect_uri", redirectUri);
    authorizeUrl.searchParams.set("response_type", "code");
    if (scopes.trim()) authorizeUrl.searchParams.set("scope", scopes.trim());
    authorizeUrl.searchParams.set("state", state);

    return jsonResponse({ url: authorizeUrl.toString() });
  }

  if (url.pathname.endsWith("/callback") && req.method === "GET") {
    const code = url.searchParams.get("code");
    const state = url.searchParams.get("state");
    const errorUrl = Deno.env.get("PAYROLL_OAUTH_ERROR_URL") ?? "venuewrangler://integrations/error";
    const successUrl =
      Deno.env.get("PAYROLL_OAUTH_SUCCESS_URL") ?? "venuewrangler://integrations/connected";

    if (!code || !state) return redirectResponse(withQuery(errorUrl, { provider: "gusto", reason: "missing_code_or_state" }));

    const statePayload = await verifyOAuthState(state, stateSigningKey, "gusto");
    if (!statePayload) return redirectResponse(withQuery(errorUrl, { provider: "gusto", reason: "invalid_state" }));

    const serviceClient = createServiceClient();
    if (!await isCurrentVenueManager(serviceClient, statePayload.user_id, statePayload.venue_id)) {
      return redirectResponse(withQuery(errorUrl, { provider: "gusto", reason: "authorization_revoked" }));
    }

    const tokenResponse = await fetch(`${apiBase}/oauth/token`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        client_id: clientId,
        client_secret: clientSecret,
        code,
        redirect_uri: redirectUri,
        grant_type: "authorization_code",
      }),
      signal: AbortSignal.timeout(OAUTH_FETCH_TIMEOUT_MS),
    });

    if (!tokenResponse.ok) {
      console.error("Gusto token exchange failed", tokenResponse.status);
      await tokenResponse.body?.cancel();
      return redirectResponse(withQuery(errorUrl, { provider: "gusto", reason: "token_exchange_failed" }));
    }

    const tokenData = await tokenResponse.json();
    if (!tokenData?.access_token) {
      console.error("Gusto token exchange returned no access_token");
      return redirectResponse(withQuery(errorUrl, { provider: "gusto", reason: "token_exchange_failed" }));
    }
    const refused = await recheckAfterExchange(
      () => isCurrentVenueManager(serviceClient, statePayload.user_id, statePayload.venue_id),
      () => postGustoRevoke(tokenData.access_token, apiBase, clientId, clientSecret),
    );
    if (refused) return redirectResponse(withQuery(errorUrl, { provider: "gusto", reason: refused }));

    // Park the encrypted tokens; the connection is activated only by POST /complete.
    const stored = await storePendingConnection(serviceClient, {
      provider: "gusto",
      state: statePayload,
      encryptionKey,
      revokeTokens: ({ accessToken }) => postGustoRevoke(accessToken, apiBase, clientId, clientSecret),
      tokens: {
        accessToken: tokenData.access_token,
        refreshToken: tokenData.refresh_token ?? null,
        tokenExpiresAt: tokenData.expires_in
          ? new Date(Date.now() + tokenData.expires_in * 1000).toISOString()
          : null,
        // Gusto doesn't return a company/account id on the OAuth callback itself (unlike
        // Square's merchant_id or QuickBooks' realmId) — a follow-up call to Gusto's own API
        // would be needed to populate this; left null until that's built.
        externalAccountId: null,
      },
    });
    if (!stored.ok) {
      return redirectResponse(withQuery(errorUrl, { provider: "gusto", reason: stored.reason }));
    }

    return redirectResponse(withQuery(successUrl, { provider: "gusto", nonce: stored.nonce }));
  }

  if (url.pathname.endsWith("/complete") && req.method === "POST") {
    return await handleCompleteRequest({
      req,
      provider: "gusto",
      serviceClient: createServiceClient(),
      encryptionKey,
      revokePrevious: (venueId) =>
        revokeGustoAccessToken(
          createServiceClient(),
          venueId,
          encryptionKey,
          apiBase,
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
      `oauth-disconnect:gusto:user:${auth.userId}`,
      30,
      3600,
      { failOpen: true },
    );
    if (limited) return limited;
    // Revoke before clearing our copy; a failed revoke still lets the disconnect proceed.
    const revoked = await revokeGustoAccessToken(
      serviceClient,
      payload.venue_id,
      encryptionKey,
      apiBase,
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
      .eq("provider", "gusto");

    if (error) {
      console.error("failed to disconnect Gusto", error);
      return jsonResponse({ error: "disconnect_failed" }, 500);
    }
    return jsonResponse({ disconnected: true, revoked });
  }

  return jsonResponse({ error: "not_found" }, 404);
}
