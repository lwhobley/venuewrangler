// Toast API connection (machine-client credentials).
//
// Routes (all POST, manager JWT):
//   /connect    {venue_id, api_hostname, client_id, client_secret, user_access_type,
//               restaurant_guid}  Verifies the credentials with a Toast login, stores the secret
//               encrypted and the rest as plain columns, one connection per venue.
//   /disconnect {venue_id}        Deletes the venue's stored credentials and every synced row.
//               Toast has no revoke endpoint for machine clients, so the app tells the manager to
//               rotate or delete the API credentials in Toast Web as well.
//   /sync       {venue_id}        Pulls the last 30 days of clock-in hours from Toast for people who
//               are already in the app and worked in those 30 days (409 sync_in_progress while
//               another sync holds the lease). It never creates people. toast-dispatch runs the same
//               sync every hour.
//   /link       {venue_id, employee_guid, staff_id|null}  Moves a Toast employee's link to a team
//               member, or (null) removes the employee and blocks them from syncing again
//               (public.link_toast_employee enforces the rules).
//
// /connect and /disconnect need the caller's MFA step-up (like the payroll
// providers); /sync and /link are routine and stay ungated.
//
// Env: PAYROLL_TOKEN_ENCRYPTION_KEY (shared AES key, secrets are bound to venue:toast).
import { handleCorsPreflight, serveWithCors } from "../_shared/cors.ts";
import { createServiceClient, createUserClient } from "../_shared/supabase-clients.ts";
import { getCallerVenueRoles, isManager, isUuid, venueLookupUnavailable } from "../_shared/venue-auth.ts";
import { encryptToken } from "../_shared/crypto.ts";
import { oauthJson as jsonResponse } from "../_shared/oauth-connections.ts";
import { captureException, flushObservability, initObservability } from "../_shared/observability.ts";
import { enforceRateLimit } from "../_shared/rate-limit.ts";
import { requireCallerMfa } from "../_shared/mfa.ts";
import { syncToastConnection } from "./sync.ts";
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
  syncToastConnection: typeof syncToastConnection;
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
  syncToastConnection,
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
  const route = ["/connect", "/disconnect", "/sync", "/link"].find((r) => path.endsWith(r));
  if (!route) return jsonResponse({ error: "not_found" }, 404);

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
  let callerRoles;
  try {
    callerRoles = await deps.getCallerVenueRoles(userClient, userId, venueId);
  } catch (error) {
    return venueLookupUnavailable(error);
  }
  if (!callerRoles || !isManager(callerRoles.roles)) {
    return jsonResponse({ error: "not_a_venue_manager" }, 403);
  }
  if (route === "/connect" || route === "/disconnect") {
    const mfaBlocked = await deps.requireCallerMfa(userClient);
    if (mfaBlocked) return mfaBlocked;
  }

  const admin = deps.createServiceClient();
  switch (route) {
    case "/connect":
      return await handleConnect(body, venueId, userId, admin, encryptionKey, deps);
    case "/disconnect":
      return await handleDisconnect(venueId, admin);
    case "/sync":
      return await handleSync(venueId, admin, encryptionKey, deps);
    default:
      return await handleLink(body, venueId, userId, userClient, admin, deps);
  }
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

async function handleSync(
  venueId: string,
  admin: Admin,
  encryptionKey: string,
  deps: ToastDeps,
): Promise<Response> {
  const limited = await deps.enforceRateLimit(admin, `toast-sync:venue:${venueId}`, 12, 3600, { failOpen: true });
  if (limited) return limited;
  const { data: connection, error: connectionError } = await admin
    .from("toast_connections").select("id").eq("venue_id", venueId).maybeSingle();
  if (connectionError) throw connectionError;
  if (!connection) return jsonResponse({ error: "not_connected" }, 404);

  const { data: claimed, error: claimError } = await admin.rpc("claim_toast_sync", { p_venue_id: venueId });
  if (claimError) throw claimError;
  const row = Array.isArray(claimed) ? claimed[0] : claimed;
  if (!row || typeof row.connection_id !== "string" || typeof row.lease_until !== "string") {
    return jsonResponse({ error: "sync_in_progress" }, 409);
  }
  const result = await deps.syncToastConnection(admin, row.connection_id, {
    encryptionKey,
    leaseUntil: row.lease_until,
  });
  if (result.status === "partial") {
    return jsonResponse({ synced: false, error: `toast_sync_${result.errorCode}` }, 409);
  }
  if (result.status === "failed") {
    return jsonResponse({ synced: false, error: `toast_sync_${result.errorCode ?? "failed"}` }, 502);
  }
  return jsonResponse({
    synced: true,
    employees: result.employees,
    unmatched: result.unmatched,
    time_entries: result.timeEntries,
  });
}

async function handleLink(
  body: Record<string, unknown>,
  venueId: string,
  userId: string,
  userClient: ReturnType<typeof createUserClient>,
  admin: Admin,
  deps: ToastDeps,
): Promise<Response> {
  const employeeGuid = typeof body.employee_guid === "string" ? body.employee_guid.trim() : "";
  const staffId = body.staff_id ?? null;
  if (!employeeGuid || employeeGuid.length > 100) return jsonResponse({ error: "invalid_employee_guid" }, 400);
  if (staffId !== null && !isUuid(staffId)) return jsonResponse({ error: "invalid_staff_id" }, 400);

  const limited = await deps.enforceRateLimit(admin, `toast-link:user:${userId}`, 200, 3600, { failOpen: true });
  if (limited) return limited;
  const { data: connection, error: connectionError } = await admin
    .from("toast_connections").select("id").eq("venue_id", venueId).maybeSingle();
  if (connectionError) throw connectionError;
  if (!connection) return jsonResponse({ error: "not_connected" }, 404);

  // The caller's own JWT: the database, not this function, decides whether the link is allowed.
  const { error: linkError } = await userClient.rpc("link_toast_employee", {
    p_connection_id: connection.id,
    p_employee_guid: employeeGuid,
    p_staff_id: staffId,
  });
  if (linkError) {
    if (linkError.code === "42501") return jsonResponse({ error: "not_a_venue_manager" }, 403);
    if (linkError.code === "P0002") return jsonResponse({ error: "unknown_toast_employee" }, 404);
    if (linkError.code === "22023") return jsonResponse({ error: "not_a_venue_member" }, 400);
    throw linkError;
  }
  return jsonResponse({ linked: staffId !== null });
}
