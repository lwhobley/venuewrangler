// BrightHR Customer API integration (employees, approved absences, Blip clock-ins).
//
// Routes (all POST):
//   /connect    {venue_id, client_id, client_secret}  manager JWT. Verifies the credentials
//               against BrightHR, stores the secret encrypted, starts the first sync.
//   /sync       {venue_id}                             manager JWT. Starts a sync now.
//   /link       {venue_id, external_employee_id, staff_id|null}  manager JWT. Links/unlinks a
//               BrightHR employee to a team member (public.link_brighthr_employee enforces the
//               rules), then writes the member id to BrightHR as the employee's externalReference.
//   /disconnect {venue_id}                             manager JWT. Deletes the connection and
//               every imported row when no sync lease is active (409 sync_in_progress otherwise).
//               BrightHR has no revoke endpoint for client credentials, so the app tells the
//               manager to delete the API application in BrightHR as well.
//   /dispatch   {}                                     x-dispatch-secret (pg_cron). Syncs due
//               connections.
//
// verify_jwt = false in config.toml because /dispatch is called by pg_net with a shared secret;
// every other route validates the caller's JWT itself.
//
// Env: PAYROLL_TOKEN_ENCRYPTION_KEY (shared AES key, secrets are bound to venue:brighthr),
// BRIGHTHR_SYNC_DISPATCH_SECRET (>= 32 chars), optional BRIGHTHR_TOKEN_URL / BRIGHTHR_API_BASE.
import { handleCorsPreflight, serveWithCors } from "../_shared/cors.ts";
import { createServiceClient, createUserClient } from "../_shared/supabase-clients.ts";
import { getCallerVenueRoles, isManager, isUuid, venueLookupUnavailable } from "../_shared/venue-auth.ts";
import { decryptToken, encryptToken } from "../_shared/crypto.ts";
import { oauthJson as jsonResponse } from "../_shared/oauth-connections.ts";
import { captureException, flushObservability, initObservability } from "../_shared/observability.ts";
import { enforceRateLimit } from "../_shared/rate-limit.ts";
import { requireCallerMfa } from "../_shared/mfa.ts";
import { BrightHrClient, BrightHrError } from "../_shared/brighthr.ts";
import { syncConnection } from "./sync.ts";

initObservability();

const DISPATCH_BATCH = 5;
const DISPATCH_TIME_BUDGET_MS = 120_000;

type Admin = ReturnType<typeof createServiceClient>;

export interface BrightHrDeps {
  env: (name: string) => string | undefined;
  createServiceClient: typeof createServiceClient;
  createUserClient: typeof createUserClient;
  getCallerVenueRoles: typeof getCallerVenueRoles;
  requireCallerMfa: typeof requireCallerMfa;
  enforceRateLimit: typeof enforceRateLimit;
  verifyBrightHrAccess: (opts: {
    clientId: string;
    clientSecret: string;
    tokenUrl?: string;
    apiBase?: string;
  }) => Promise<void>;
  setBrightHrExternalReference: (
    opts: { clientId: string; clientSecret: string; tokenUrl?: string; apiBase?: string },
    externalEmployeeId: string,
    staffId: string,
  ) => Promise<void>;
  syncConnection: typeof syncConnection;
  runInBackground: typeof runInBackground;
}

const defaultDeps: BrightHrDeps = {
  env: (name) => Deno.env.get(name),
  createServiceClient,
  createUserClient,
  getCallerVenueRoles,
  requireCallerMfa,
  enforceRateLimit,
  verifyBrightHrAccess: (opts) => new BrightHrClient(opts).verifyAccess(),
  setBrightHrExternalReference: (opts, externalEmployeeId, staffId) =>
    new BrightHrClient(opts).setExternalReference(externalEmployeeId, staffId),
  syncConnection,
  runInBackground,
};

function clientOptions(deps: BrightHrDeps) {
  return {
    tokenUrl: deps.env("BRIGHTHR_TOKEN_URL") || undefined,
    apiBase: deps.env("BRIGHTHR_API_BASE") || undefined,
  };
}

function syncOptions(encryptionKey: string, deps: BrightHrDeps) {
  return { encryptionKey, clientOptions: clientOptions(deps) };
}

function constantTimeEqual(a: string, b: string): boolean {
  const x = new TextEncoder().encode(a);
  const y = new TextEncoder().encode(b);
  let difference = x.length ^ y.length;
  for (let i = 0; i < Math.max(x.length, y.length); i++) difference |= (x[i] ?? 0) ^ (y[i] ?? 0);
  return difference === 0;
}

/** Runs work after the response when the edge runtime supports it, otherwise inline. */
async function runInBackground(work: Promise<unknown>): Promise<boolean> {
  const runtime = (globalThis as { EdgeRuntime?: { waitUntil?: (p: Promise<unknown>) => void } })
    .EdgeRuntime;
  const guarded = work.catch((error) => {
    console.error("brighthr: background sync failed", error);
    captureException(error, { function: "brighthr", phase: "background" });
  });
  if (runtime?.waitUntil) {
    runtime.waitUntil(guarded);
    return true;
  }
  await guarded;
  return false;
}

async function readJson(req: Request): Promise<Record<string, unknown> | null> {
  const parsed: unknown = await req.json().catch(() => null);
  return parsed && typeof parsed === "object" && !Array.isArray(parsed)
    ? parsed as Record<string, unknown>
    : null;
}

async function requireVenueManager(
  authHeader: string | null,
  venueId: string,
  deps: BrightHrDeps,
): Promise<{ userId: string; authHeader: string } | { error: Response }> {
  if (!authHeader) return { error: jsonResponse({ error: "missing_authorization_header" }, 401) };
  const userClient = deps.createUserClient(authHeader);
  const { data: userData, error: userError } = await userClient.auth.getUser();
  if (userError || !userData?.user) {
    return { error: jsonResponse({ error: "invalid_or_expired_session" }, 401) };
  }
  let callerRoles;
  try {
    callerRoles = await deps.getCallerVenueRoles(userClient, userData.user.id, venueId);
  } catch (error) {
    return { error: venueLookupUnavailable(error) };
  }
  if (!callerRoles || !isManager(callerRoles.roles)) {
    return { error: jsonResponse({ error: "not_a_venue_manager" }, 403) };
  }
  return { userId: userData.user.id, authHeader };
}

async function connectionForVenue(admin: Admin, venueId: string) {
  const { data, error } = await admin
    .from("brighthr_connections")
    .select("id, client_id")
    .eq("venue_id", venueId)
    .maybeSingle();
  if (error) throw error;
  return data as { id: string; client_id: string } | null;
}

interface SyncLease {
  connection_id: string;
  lease_until: string;
}

function firstLease(data: unknown): SyncLease | null {
  const row = Array.isArray(data) ? data[0] : data;
  if (
    row &&
    typeof row === "object" &&
    typeof (row as Record<string, unknown>).connection_id === "string" &&
    typeof (row as Record<string, unknown>).lease_until === "string"
  ) {
    return row as SyncLease;
  }
  return null;
}

if (import.meta.main) {
  serveWithCors(async (req) => {
    const preflight = handleCorsPreflight(req);
    if (preflight) return preflight;
    try {
      return await handleRequest(req);
    } catch (error) {
      console.error("brighthr: unexpected error", error);
      captureException(error, { function: "brighthr", path: new URL(req.url).pathname });
      await flushObservability();
      return jsonResponse({ error: "internal_error" }, 500);
    }
  });
}

export async function handleRequest(
  req: Request,
  deps: BrightHrDeps = defaultDeps,
): Promise<Response> {
  if (req.method !== "POST") return jsonResponse({ error: "method_not_allowed" }, 405);
  const path = new URL(req.url).pathname;
  const encryptionKey = deps.env("PAYROLL_TOKEN_ENCRYPTION_KEY");
  if (!encryptionKey) {
    console.error("brighthr is not configured: PAYROLL_TOKEN_ENCRYPTION_KEY missing");
    return jsonResponse({ error: "integration_not_configured" }, 500);
  }
  const admin = deps.createServiceClient();

  if (path.endsWith("/dispatch")) return await handleDispatch(req, admin, encryptionKey, deps);

  const body = await readJson(req);
  if (!body) return jsonResponse({ error: "invalid_json_body" }, 400);
  const venueId = body.venue_id;
  if (!isUuid(venueId)) return jsonResponse({ error: "invalid_venue_id" }, 400);

  const auth = await requireVenueManager(req.headers.get("Authorization"), venueId, deps);
  if ("error" in auth) return auth.error;

  // MFA step-up for connecting/disconnecting the HR integration (audit F04), after the manager
  // check. /sync and /link are routine operations and stay ungated.
  if (path.endsWith("/connect") || path.endsWith("/disconnect")) {
    const mfaBlocked = await deps.requireCallerMfa(deps.createUserClient(auth.authHeader));
    if (mfaBlocked) return mfaBlocked;
  }

  if (path.endsWith("/connect")) return await handleConnect(body, venueId, auth.userId, admin, encryptionKey, deps);
  if (path.endsWith("/sync")) return await handleSync(venueId, admin, encryptionKey, deps);
  if (path.endsWith("/link")) return await handleLink(body, venueId, auth.userId, auth.authHeader, admin, encryptionKey, deps);
  if (path.endsWith("/disconnect")) return await handleDisconnect(venueId, admin);
  return jsonResponse({ error: "not_found" }, 404);
}

async function handleConnect(
  body: Record<string, unknown>,
  venueId: string,
  userId: string,
  admin: Admin,
  encryptionKey: string,
  deps: BrightHrDeps,
): Promise<Response> {
  const clientId = typeof body.client_id === "string" ? body.client_id.trim() : "";
  const clientSecret = typeof body.client_secret === "string" ? body.client_secret.trim() : "";
  if (!clientId || clientId.length > 200 || !clientSecret || clientSecret.length > 500) {
    return jsonResponse({ error: "invalid_credentials_format" }, 400);
  }

  // Each attempt is a credential check against BrightHR: keep it slow enough to be useless for
  // guessing and polite to their token endpoint.
  const limited = await deps.enforceRateLimit(admin, `brighthr-connect:user:${userId}`, 10, 3600);
  if (limited) return limited;

  try {
    await deps.verifyBrightHrAccess({ ...clientOptions(deps), clientId, clientSecret });
  } catch (error) {
    if (error instanceof BrightHrError) {
      if (error.code === "invalid_credentials") return jsonResponse({ error: "brighthr_invalid_credentials" }, 400);
      if (error.code === "forbidden") return jsonResponse({ error: "brighthr_forbidden" }, 400);
      return jsonResponse({ error: "brighthr_unavailable" }, 502);
    }
    throw error;
  }

  const encryptedSecret = await encryptToken(clientSecret, encryptionKey, { venueId, provider: "brighthr" });
  // Atomically verify no sync lease is active, replace the connection if client_id changed,
  // persist credentials, and claim the initial sync lease in one transaction.
  const { data: claimedData, error: connectError } = await admin.rpc("connect_brighthr_for_sync", {
    p_venue_id: venueId,
    p_client_id: clientId,
    p_encrypted_secret: encryptedSecret,
    p_connected_by: userId,
  });
  if (connectError) throw connectError;

  const lease = firstLease(claimedData);
  if (!lease) {
    return jsonResponse({ error: "sync_in_progress" }, 409);
  }

  await deps.runInBackground(
    deps.syncConnection(admin, lease.connection_id, "connect", {
      ...syncOptions(encryptionKey, deps),
      leaseUntil: lease.lease_until,
    }),
  );
  return jsonResponse({ connected: true });
}

async function handleSync(
  venueId: string,
  admin: Admin,
  encryptionKey: string,
  deps: BrightHrDeps,
): Promise<Response> {
  const limited = await deps.enforceRateLimit(admin, `brighthr-sync:venue:${venueId}`, 6, 3600, { failOpen: true });
  if (limited) return limited;
  const connection = await connectionForVenue(admin, venueId);
  if (!connection) return jsonResponse({ error: "not_connected" }, 404);
  const { data: claimedData, error: claimError } = await admin.rpc("claim_brighthr_sync_lease", {
    p_limit: 1,
    p_connection_id: connection.id,
  });
  if (claimError) throw claimError;
  const lease = firstLease(claimedData);
  if (!lease) return jsonResponse({ error: "sync_in_progress" }, 409);
  await deps.runInBackground(
    deps.syncConnection(admin, lease.connection_id, "manual", {
      ...syncOptions(encryptionKey, deps),
      leaseUntil: lease.lease_until,
    }),
  );
  return jsonResponse({ started: true }, 202);
}

async function handleLink(
  body: Record<string, unknown>,
  venueId: string,
  userId: string,
  authHeader: string,
  admin: Admin,
  encryptionKey: string,
  deps: BrightHrDeps,
): Promise<Response> {
  const externalEmployeeId = typeof body.external_employee_id === "string" ? body.external_employee_id : "";
  const staffId = body.staff_id ?? null;
  if (!externalEmployeeId || externalEmployeeId.length > 100) {
    return jsonResponse({ error: "invalid_external_employee_id" }, 400);
  }
  if (staffId !== null && !isUuid(staffId)) return jsonResponse({ error: "invalid_staff_id" }, 400);

  const limited = await deps.enforceRateLimit(admin, `brighthr-link:user:${userId}`, 200, 3600, { failOpen: true });
  if (limited) return limited;

  const connection = await connectionForVenue(admin, venueId);
  if (!connection) return jsonResponse({ error: "not_connected" }, 404);

  // The caller's own JWT: the database, not this function, decides whether the link is allowed.
  const { error: linkError } = await deps.createUserClient(authHeader).rpc("link_brighthr_employee", {
    p_connection_id: connection.id,
    p_external_employee_id: externalEmployeeId,
    p_staff_id: staffId,
  });
  if (linkError) {
    if (linkError.code === "42501") return jsonResponse({ error: "not_a_venue_manager" }, 403);
    if (linkError.code === "P0002") return jsonResponse({ error: "unknown_brighthr_employee" }, 404);
    if (linkError.code === "22023") return jsonResponse({ error: "not_a_venue_member" }, 400);
    throw linkError;
  }
  if (staffId === null) return jsonResponse({ linked: false });

  // Best effort: a failure here is retried by the next sync.
  let referenceWritten = false;
  try {
    const { data: secretRow } = await admin
      .from("brighthr_connections")
      .select("client_id, encrypted_client_secret")
      .eq("id", connection.id)
      .single();
    const clientSecret = await decryptToken(
      secretRow!.encrypted_client_secret as string,
      encryptionKey,
      { venueId, provider: "brighthr" },
    );
    await deps.setBrightHrExternalReference(
      { ...clientOptions(deps), clientId: secretRow!.client_id as string, clientSecret },
      externalEmployeeId,
      staffId,
    );
    const nowIso = new Date().toISOString();
    const { error: mappingError } = await admin.from("brighthr_employee_mappings")
      .update({ external_reference_synced_at: nowIso })
      .eq("connection_id", connection.id).eq("external_employee_id", externalEmployeeId).eq("staff_id", staffId);
    if (mappingError) throw mappingError;
    const { error: employeeError } = await admin.from("brighthr_employees")
      .update({ external_reference: staffId })
      .eq("connection_id", connection.id).eq("external_employee_id", externalEmployeeId);
    if (employeeError) throw employeeError;
    referenceWritten = true;
  } catch (error) {
    console.error("brighthr: external reference write failed", error instanceof BrightHrError ? error.code : error);
  }
  // Pull this employee's absences and clockings on the next scheduled pass.
  const { error: scheduleError } = await admin.from("brighthr_connections").update({ next_sync_at: new Date().toISOString() })
    .eq("id", connection.id);
  if (scheduleError) {
    console.error("brighthr: failed to schedule employee sync", scheduleError.code);
  }
  return jsonResponse({ linked: true, external_reference_written: referenceWritten });
}

async function handleDisconnect(venueId: string, admin: Admin): Promise<Response> {
  // Fence on an inactive lease so an in-flight sync keeps credentials and cannot race a
  // reconnect. The RPC compares the lease with the database clock in one statement (the lease
  // is set from now() there too). Callers already map sync_in_progress (same as /connect and
  // /sync).
  const { data: outcome, error } = await admin.rpc("disconnect_brighthr_if_idle", {
    p_venue_id: venueId,
  });
  if (error) {
    // PGRST202: the RPC is not in the schema cache, i.e. this function was deployed before
    // migration 20261216100000. Report it as a retryable outage, not an opaque 500.
    if (error.code === "PGRST202") {
      console.error("brighthr: disconnect_brighthr_if_idle is missing; apply migrations first");
      return jsonResponse({ error: "service_unavailable" }, 503);
    }
    throw error;
  }
  if (outcome === "busy") {
    return jsonResponse({ error: "sync_in_progress" }, 409);
  }
  // "none" means there was no connection to remove (already disconnected, or a retry).
  return jsonResponse({
    disconnected: outcome === "deleted",
    already_disconnected: outcome === "none",
  });
}

async function handleDispatch(
  req: Request,
  admin: Admin,
  encryptionKey: string,
  deps: BrightHrDeps,
): Promise<Response> {
  const expected = deps.env("BRIGHTHR_SYNC_DISPATCH_SECRET");
  const supplied = req.headers.get("x-dispatch-secret") ?? "";
  if (!expected || expected.length < 32 || !constantTimeEqual(supplied, expected)) {
    return jsonResponse({ error: "unauthorized" }, 401);
  }

  const { data: claimed, error } = await admin.rpc("claim_brighthr_sync_lease", { p_limit: DISPATCH_BATCH });
  if (error) {
    console.error("brighthr: claim failed", error.code);
    return jsonResponse({ error: "claim_failed" }, 500);
  }
  const connections = (claimed ?? []) as SyncLease[];
  const work = (async () => {
    const started = Date.now();
    for (const { connection_id, lease_until } of connections) {
      const remaining = DISPATCH_TIME_BUDGET_MS - (Date.now() - started);
      // One connection's failure must not stop the rest of the batch.
      try {
        if (remaining < 15_000) {
          // Release our lease so the next dispatch picks it up straight away, without touching
          // any newer lease if ours already expired.
          const { error } = await admin.from("brighthr_connections")
            .update({ sync_lease_until: null })
            .eq("id", connection_id)
            .eq("sync_lease_until", lease_until);
          if (error) throw error;
          continue;
        }
        await deps.syncConnection(admin, connection_id, "scheduled", {
          ...syncOptions(encryptionKey, deps),
          leaseUntil: lease_until,
          timeBudgetMs: remaining - 10_000,
        });
      } catch (error) {
        console.error("brighthr: scheduled sync failed", error);
      }
    }
  })();
  await deps.runInBackground(work);
  return jsonResponse({ claimed: connections.length }, 202);
}
