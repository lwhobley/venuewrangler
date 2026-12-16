// Toast API connection (machine-client credentials).
//
// Routes (all POST, manager JWT):
//   /connect    {venue_id, api_hostname, client_id, client_secret, user_access_type,
//               restaurant_guid}  Verifies the credentials with a Toast login, stores the secret
//               encrypted and the rest as plain columns, one connection per venue.
//   /disconnect {venue_id}        Deletes the venue's stored credentials. Toast has no revoke
//               endpoint for machine clients, so the app tells the manager to rotate or delete the
//               API credentials in Toast Web as well.
//
// Both routes need the caller's MFA step-up (like BrightHR and the payroll providers).
//
// This function only connects. Nothing here reads or writes Toast data yet.
//
// Env: PAYROLL_TOKEN_ENCRYPTION_KEY (shared AES key, secrets are bound to venue:toast).
import { handleCorsPreflight, serveWithCors } from "../_shared/cors.ts";
import { createServiceClient, createUserClient } from "../_shared/supabase-clients.ts";
import { getCallerVenueRoles, isManager, isUuid } from "../_shared/venue-auth.ts";
import { encryptToken } from "../_shared/crypto.ts";
import { oauthJson as jsonResponse } from "../_shared/oauth-connections.ts";
import { captureException, flushObservability, initObservability } from "../_shared/observability.ts";
import { enforceRateLimit } from "../_shared/rate-limit.ts";
import { requireCallerMfa } from "../_shared/mfa.ts";
import {
  isToastRestaurantGuid,
  isToastUserAccessType,
  normalizeToastHostname,
  ToastClient,
  ToastError,
  type ToastUserAccessType,
} from "../_shared/toast.ts";

initObservability();

type Admin = ReturnType<typeof createServiceClient>;

export interface ToastDeps {
  env: (name: string) => string | undefined;
  createServiceClient: typeof createServiceClient;
  createUserClient: typeof createUserClient;
  getCallerVenueRoles: typeof getCallerVenueRoles;
  requireCallerMfa: typeof requireCallerMfa;
  enforceRateLimit: typeof enforceRateLimit;
  verifyToastAccess: (opts: {
    hostname: string;
    clientId: string;
    clientSecret: string;
    userAccessType: ToastUserAccessType;
    restaurantGuid: string;
  }) => Promise<"verified" | "unverified">;
}

const defaultDeps: ToastDeps = {
  env: (name) => Deno.env.get(name),
  createServiceClient,
  createUserClient,
  getCallerVenueRoles,
  requireCallerMfa,
  enforceRateLimit,
  verifyToastAccess: async (opts) => {
    const client = new ToastClient(opts);
    const token = await client.login();
    return await client.checkRestaurant(token);
  },
};

async function readJson(req: Request): Promise<Record<string, unknown> | null> {
  const parsed: unknown = await req.json().catch(() => null);
  return parsed && typeof parsed === "object" && !Array.isArray(parsed)
    ? parsed as Record<string, unknown>
    : null;
}

if (import.meta.main) {
  serveWithCors(async (req) => {
    const preflight = handleCorsPreflight(req);
    if (preflight) return preflight;
    try {
      return await handleRequest(req);
    } catch (error) {
      console.error("toast: unexpected error", error);
      captureException(error, { function: "toast", path: new URL(req.url).pathname });
      await flushObservability();
      return jsonResponse({ error: "internal_error" }, 500);
    }
  });
}

export async function handleRequest(req: Request, deps: ToastDeps = defaultDeps): Promise<Response> {
  if (req.method !== "POST") return jsonResponse({ error: "method_not_allowed" }, 405);
  const path = new URL(req.url).pathname;
  const encryptionKey = deps.env("PAYROLL_TOKEN_ENCRYPTION_KEY");
  if (!encryptionKey) {
    console.error("toast is not configured: PAYROLL_TOKEN_ENCRYPTION_KEY missing");
    return jsonResponse({ error: "integration_not_configured" }, 500);
  }
  const isConnect = path.endsWith("/connect");
  const isDisconnect = path.endsWith("/disconnect");
  if (!isConnect && !isDisconnect) return jsonResponse({ error: "not_found" }, 404);

  const body = await readJson(req);
  if (!body) return jsonResponse({ error: "invalid_json_body" }, 400);
  const venueId = body.venue_id;
  if (!isUuid(venueId)) return jsonResponse({ error: "invalid_venue_id" }, 400);

  const authHeader = req.headers.get("Authorization");
  if (!authHeader) return jsonResponse({ error: "missing_authorization_header" }, 401);
  const userClient = deps.createUserClient(authHeader);
  const { data: userData, error: userError } = await userClient.auth.getUser();
  if (userError || !userData?.user) return jsonResponse({ error: "invalid_or_expired_session" }, 401);
  const userId = userData.user.id;
  const callerRoles = await deps.getCallerVenueRoles(userClient, userId, venueId);
  if (!callerRoles || !isManager(callerRoles.roles)) {
    return jsonResponse({ error: "not_a_venue_manager" }, 403);
  }
  const mfaBlocked = await deps.requireCallerMfa(userClient);
  if (mfaBlocked) return mfaBlocked;

  const admin = deps.createServiceClient();
  return isConnect
    ? await handleConnect(body, venueId, userId, admin, encryptionKey, deps)
    : await handleDisconnect(venueId, admin);
}

async function handleConnect(
  body: Record<string, unknown>,
  venueId: string,
  userId: string,
  admin: Admin,
  encryptionKey: string,
  deps: ToastDeps,
): Promise<Response> {
  const hostname = normalizeToastHostname(body.api_hostname);
  const clientId = typeof body.client_id === "string" ? body.client_id.trim() : "";
  const clientSecret = typeof body.client_secret === "string" ? body.client_secret.trim() : "";
  const restaurantGuid = typeof body.restaurant_guid === "string" ? body.restaurant_guid.trim().toLowerCase() : "";
  if (!hostname) return jsonResponse({ error: "invalid_api_hostname" }, 400);
  if (!isToastUserAccessType(body.user_access_type)) {
    return jsonResponse({ error: "invalid_user_access_type" }, 400);
  }
  if (!isToastRestaurantGuid(restaurantGuid)) return jsonResponse({ error: "invalid_restaurant_guid" }, 400);
  if (!clientId || clientId.length > 200 || !clientSecret || clientSecret.length > 500) {
    return jsonResponse({ error: "invalid_credentials_format" }, 400);
  }

  // Each attempt is a login against Toast: keep it slow enough to be useless for guessing.
  const limited = await deps.enforceRateLimit(admin, `toast-connect:user:${userId}`, 10, 3600);
  if (limited) return limited;

  try {
    await deps.verifyToastAccess({
      hostname,
      clientId,
      clientSecret,
      userAccessType: body.user_access_type,
      restaurantGuid,
    });
  } catch (error) {
    if (error instanceof ToastError) {
      if (error.code === "invalid_credentials") return jsonResponse({ error: "toast_invalid_credentials" }, 400);
      if (error.code === "restaurant_not_found") return jsonResponse({ error: "toast_restaurant_not_found" }, 400);
      return jsonResponse({ error: "toast_unavailable" }, 502);
    }
    throw error;
  }

  const encryptedSecret = await encryptToken(clientSecret, encryptionKey, { venueId, provider: "toast" });
  const { error: upsertError } = await admin.from("toast_connections").upsert({
    venue_id: venueId,
    status: "connected",
    api_hostname: hostname,
    client_id: clientId,
    user_access_type: body.user_access_type,
    restaurant_guid: restaurantGuid,
    encrypted_client_secret: encryptedSecret,
    last_verified_at: new Date().toISOString(),
    last_error: null,
    connected_by: userId,
  }, { onConflict: "venue_id" });
  if (upsertError) throw upsertError;
  return jsonResponse({ connected: true });
}

async function handleDisconnect(venueId: string, admin: Admin): Promise<Response> {
  const { error } = await admin.from("toast_connections").delete().eq("venue_id", venueId);
  if (error) throw error;
  return jsonResponse({ disconnected: true });
}
