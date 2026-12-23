// Square OAuth2 connect/callback/complete/disconnect for payroll push (POS/labor data), per the
// migration plan's "Square/QuickBooks/Gusto payroll push, all OAuth exchange server-side"
// requirement — the Flutter app only ever sees a hosted `authorize_url` to open in a browser,
// never a client secret.
//
// Connect flow (audit B-04): /connect mints a signed single-use state; /callback exchanges the
// code but does NOT activate anything — it parks the encrypted tokens in
// oauth_pending_connections and redirects the app deep link with a one-time completion nonce;
// POST /complete (authenticated, nonce + same user) is what finally writes payroll_connections.
// See _shared/oauth-connections.ts for why this defeats a forwarded consent link.
//
// NOT independently verified against a live Square sandbox: the authorize/token endpoint
// shapes below follow Square's published OAuth2 docs, but no real SQUARE_APPLICATION_ID/
// SECRET was available in this environment to exercise an actual code exchange. Confirm
// against https://developer.squareup.com/docs/oauth-api/overview before relying on this in
// production, and adjust SQUARE_OAUTH_SCOPES to exactly what the payroll-push feature needs.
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

// Read-only by default until payroll push ships. Writing labor/timecards needs
// LABOR_WRITE/TIMECARDS_WRITE; add them via SQUARE_OAUTH_SCOPES only when push is released.
const DEFAULT_SCOPES = "MERCHANT_PROFILE_READ LABOR_READ TIMECARDS_READ";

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

// Best-effort provider-side revoke of the stored Square access token. Never throws and never
// blocks disconnect: returns false on any failure and the caller reports it as `revoked: false`.
//
// Without `revoke_only_access_token`, Square's /oauth2/revoke ends the WHOLE merchant-to-app
// authorization, which is what a user-initiated disconnect wants when no other connected venue
// uses that merchant. Replacing a grant on reconnect, cleaning up an abandoned consent, or
// disconnecting one of several venues must pass `onlyAccessToken = true`: the merchant's
// newly issued (or still-live) grant shares that authorization and would be killed with it.
async function postSquareRevoke(
  accessToken: string,
  apiBase: string,
  clientId: string,
  clientSecret: string,
  onlyAccessToken = false,
): Promise<boolean> {
  try {
    const response = await fetch(`${apiBase}/oauth2/revoke`, {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        Authorization: `Client ${clientSecret}`,
      },
      body: JSON.stringify({
        client_id: clientId,
        access_token: accessToken,
        ...(onlyAccessToken ? { revoke_only_access_token: true } : {}),
      }),
      signal: AbortSignal.timeout(OAUTH_FETCH_TIMEOUT_MS),
    });
    if (!response.ok) {
      // Status only — provider error bodies can include truncated tokens or client metadata.
      console.error("Square token revoke failed", response.status);
      await response.body?.cancel();
      return false;
    }
    return true;
  } catch (error) {
    console.error("Square token revoke threw", error);
    return false;
  }
}

async function revokeSquareAccessToken(
  serviceClient: ReturnType<typeof createServiceClient>,
  venueId: string,
  encryptionKey: string,
  apiBase: string,
  clientId: string,
  clientSecret: string,
  onlyAccessToken = false,
): Promise<boolean> {
  try {
    const { data: connection, error } = await serviceClient
      .from("payroll_connections")
      .select("encrypted_access_token, external_account_id")
      .eq("venue_id", venueId)
      .eq("provider", "square")
      .maybeSingle();
    if (error || !connection?.encrypted_access_token) return false;

    const accessToken = await decryptToken(connection.encrypted_access_token, encryptionKey, {
      venueId,
      provider: "square",
    });
    const accessTokenOnly = onlyAccessToken ||
      await accountUsedByAnotherVenue(serviceClient, "square", venueId, connection.external_account_id);
    return await postSquareRevoke(accessToken, apiBase, clientId, clientSecret, accessTokenOnly);
  } catch (error) {
    console.error("Square token revoke threw", error);
    return false;
  }
}

export interface SquareOAuthDeps {
  env: (name: string) => string | undefined;
  createUserClient: typeof createUserClient;
  createServiceClient: typeof createServiceClient;
  getCallerVenueRoles: typeof getCallerVenueRoles;
  requireCallerMfa: typeof requireCallerMfa;
  enforceRateLimit: typeof enforceRateLimit;
}

const defaultDeps: SquareOAuthDeps = {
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
  deps: SquareOAuthDeps,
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
      console.error("square-oauth: unexpected error", error);
      captureException(error, { function: "square-oauth", path: new URL(req.url).pathname });
      await flushObservability();
      // The browser is waiting on /callback, so send it to the error page rather than JSON.
      const oauthErrorUrl = Deno.env.get("PAYROLL_OAUTH_ERROR_URL") ?? "venuewrangler://integrations/error";
      if (new URL(req.url).pathname.endsWith("/callback")) {
        return redirectResponse(withQuery(oauthErrorUrl, { provider: "square", reason: "internal_error" }));
      }
      return jsonResponse({ error: "internal_error" }, 500);
    }
  });
}

export async function handleRequest(
  req: Request,
  deps: SquareOAuthDeps = defaultDeps,
): Promise<Response> {
  const url = new URL(req.url);
  const encryptionKey = deps.env("PAYROLL_TOKEN_ENCRYPTION_KEY");
  // Separate HMAC key for OAuth state signing, never the AES-GCM data key. No fallback to
  // PAYROLL_TOKEN_ENCRYPTION_KEY: a missing key fails closed with the not-configured error.
  const stateSigningKey = deps.env("OAUTH_STATE_SIGNING_KEY");
  // No sandbox default: SQUARE_API_BASE must be set explicitly (sandbox or production).
  const apiBase = deps.env("SQUARE_API_BASE");
  const clientId = deps.env("SQUARE_APPLICATION_ID");
  const clientSecret = deps.env("SQUARE_APPLICATION_SECRET");
  const redirectUri = deps.env("SQUARE_REDIRECT_URI");
  const scopes = deps.env("SQUARE_OAUTH_SCOPES") ?? DEFAULT_SCOPES;

  if (!encryptionKey || !stateSigningKey || !apiBase || !clientId || !clientSecret || !redirectUri) {
    console.error("square-oauth is not fully configured");
    // Callbacks must redirect (the browser is waiting), API calls get JSON.
    if (url.pathname.endsWith("/callback")) {
      const errorUrl = deps.env("PAYROLL_OAUTH_ERROR_URL") ?? "venuewrangler://integrations/error";
      return redirectResponse(withQuery(errorUrl, { provider: "square", reason: "not_configured" }));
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
      `oauth-connect:square:user:${auth.userId}`,
      30,
      3600,
      { failOpen: true },
    );
    if (limited) return limited;

    const state = await signOAuthState(
      { venue_id: payload.venue_id, user_id: auth.userId, aud: "square" },
      stateSigningKey,
    );
    const authorizeUrl = new URL(`${apiBase}/oauth2/authorize`);
    authorizeUrl.searchParams.set("client_id", clientId);
    authorizeUrl.searchParams.set("redirect_uri", redirectUri);
    authorizeUrl.searchParams.set("scope", scopes);
    authorizeUrl.searchParams.set("session", "false");
    authorizeUrl.searchParams.set("state", state);

    return jsonResponse({ url: authorizeUrl.toString() });
  }

  if (url.pathname.endsWith("/callback") && req.method === "GET") {
    const code = url.searchParams.get("code");
    const state = url.searchParams.get("state");
    const errorUrl = Deno.env.get("PAYROLL_OAUTH_ERROR_URL") ?? "venuewrangler://integrations/error";
    const successUrl =
      Deno.env.get("PAYROLL_OAUTH_SUCCESS_URL") ?? "venuewrangler://integrations/connected";

    if (!code || !state) return redirectResponse(withQuery(errorUrl, { provider: "square", reason: "missing_code_or_state" }));

    const statePayload = await verifyOAuthState(state, stateSigningKey, "square");
    if (!statePayload) return redirectResponse(withQuery(errorUrl, { provider: "square", reason: "invalid_state" }));

    const serviceClient = createServiceClient();
    if (!await isCurrentVenueManager(serviceClient, statePayload.user_id, statePayload.venue_id)) {
      return redirectResponse(withQuery(errorUrl, { provider: "square", reason: "authorization_revoked" }));
    }

    const tokenResponse = await fetch(`${apiBase}/oauth2/token`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        client_id: clientId,
        client_secret: clientSecret,
        code,
        grant_type: "authorization_code",
        redirect_uri: redirectUri,
      }),
      signal: AbortSignal.timeout(OAUTH_FETCH_TIMEOUT_MS),
    });

    if (!tokenResponse.ok) {
      console.error("Square token exchange failed", tokenResponse.status);
      await tokenResponse.body?.cancel();
      return redirectResponse(withQuery(errorUrl, { provider: "square", reason: "token_exchange_failed" }));
    }

    const tokenData = await tokenResponse.json();
    if (!tokenData?.access_token) {
      console.error("Square token exchange returned no access_token");
      return redirectResponse(withQuery(errorUrl, { provider: "square", reason: "token_exchange_failed" }));
    }
    const refused = await recheckAfterExchange(
      () => isCurrentVenueManager(serviceClient, statePayload.user_id, statePayload.venue_id),
      () => postSquareRevoke(tokenData.access_token, apiBase, clientId, clientSecret, true),
    );
    if (refused) return redirectResponse(withQuery(errorUrl, { provider: "square", reason: refused }));

    // Park the encrypted tokens; the connection is activated only by POST /complete.
    const stored = await storePendingConnection(serviceClient, {
      provider: "square",
      state: statePayload,
      encryptionKey,
      revokeTokens: ({ accessToken }) =>
        postSquareRevoke(accessToken, apiBase, clientId, clientSecret, true),
      tokens: {
        accessToken: tokenData.access_token,
        refreshToken: tokenData.refresh_token ?? null,
        tokenExpiresAt: tokenData.expires_at ?? null,
        externalAccountId: tokenData.merchant_id ?? null,
      },
    });
    if (!stored.ok) {
      return redirectResponse(withQuery(errorUrl, { provider: "square", reason: stored.reason }));
    }

    return redirectResponse(withQuery(successUrl, { provider: "square", nonce: stored.nonce }));
  }

  if (url.pathname.endsWith("/complete") && req.method === "POST") {
    return await handleCompleteRequest({
      req,
      provider: "square",
      serviceClient: createServiceClient(),
      encryptionKey,
      revokePrevious: (venueId) =>
        revokeSquareAccessToken(
          createServiceClient(),
          venueId,
          encryptionKey,
          apiBase,
          clientId,
          clientSecret,
          true,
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
      `oauth-disconnect:square:user:${auth.userId}`,
      30,
      3600,
      { failOpen: true },
    );
    if (limited) return limited;
    // Revoke before clearing our copy; a failed revoke still lets the disconnect proceed.
    const revoked = await revokeSquareAccessToken(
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
      .eq("provider", "square");

    if (error) {
      console.error("failed to disconnect Square", error);
      return jsonResponse({ error: "disconnect_failed" }, 500);
    }
    return jsonResponse({ disconnected: true, revoked });
  }

  return jsonResponse({ error: "not_found" }, 404);
}
