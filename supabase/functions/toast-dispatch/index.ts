// Hourly Toast sync of one connection. Called only by Postgres through pg_net
// (app_hidden.dispatch_toast_syncs, on pg_cron), never by a client, so it is deployed with
// verify_jwt=false. The caller proves itself with x-dispatch-secret, which
// public.claim_scheduled_toast_sync compares with the Vault entry before it hands out a lease.
//
// pg_net does not wait for a sync to finish, so the work continues after the response. Its result
// is written to toast_connections, like a manual sync.
//
// Env: PAYROLL_TOKEN_ENCRYPTION_KEY (the key the toast function stored the credentials with).
import { createServiceClient } from "../_shared/supabase-clients.ts";
import { captureException, flushObservability, initObservability } from "../_shared/observability.ts";
import { isUuid } from "../_shared/venue-auth.ts";
import { syncToastConnection } from "../toast/sync.ts";

initObservability();

export interface ToastDispatchDeps {
  env: (name: string) => string | undefined;
  createServiceClient: typeof createServiceClient;
  syncToastConnection: typeof syncToastConnection;
  /** Keeps the worker alive until the promise settles. */
  waitUntil: (work: Promise<void>) => void;
}

const defaultDeps: ToastDispatchDeps = {
  env: (name) => Deno.env.get(name),
  createServiceClient,
  syncToastConnection,
  waitUntil: (work) => {
    const runtime = (globalThis as { EdgeRuntime?: { waitUntil(p: Promise<unknown>): void } }).EdgeRuntime;
    runtime?.waitUntil(work);
  },
};

function respond(body: Record<string, unknown>, status = 200): Response {
  return new Response(JSON.stringify(body), { status, headers: { "Content-Type": "application/json" } });
}

if (import.meta.main) Deno.serve((req) => handleRequest(req));

export async function handleRequest(req: Request, deps: ToastDispatchDeps = defaultDeps): Promise<Response> {
  if (req.method !== "POST") return respond({ error: "method_not_allowed" }, 405);
  const secret = req.headers.get("x-dispatch-secret") ?? "";
  if (secret.length < 32 || secret.length > 200) return respond({ error: "unauthorized" }, 401);
  const encryptionKey = deps.env("PAYROLL_TOKEN_ENCRYPTION_KEY");
  if (!encryptionKey) {
    console.error("toast-dispatch is not configured: PAYROLL_TOKEN_ENCRYPTION_KEY missing");
    return respond({ error: "integration_not_configured" }, 500);
  }
  const parsed: unknown = await req.json().catch(() => null);
  const connectionId = parsed && typeof parsed === "object" && !Array.isArray(parsed)
    ? (parsed as Record<string, unknown>).connection_id
    : undefined;
  if (!isUuid(connectionId)) return respond({ error: "invalid_connection_id" }, 400);

  const admin = deps.createServiceClient();
  const { data, error } = await admin.rpc("claim_scheduled_toast_sync", {
    p_connection_id: connectionId,
    p_secret: secret,
  });
  if (error) {
    if (error.code === "42501") return respond({ error: "unauthorized" }, 401);
    console.error("toast-dispatch: claim failed", error.code);
    return respond({ error: "claim_failed" }, 500);
  }
  const lease = Array.isArray(data) ? data[0] : data;
  if (!lease) return respond({ ok: true, skipped: true });

  deps.waitUntil((async () => {
    try {
      const result = await deps.syncToastConnection(admin, lease.connection_id, {
        encryptionKey,
        leaseUntil: lease.lease_until,
      });
      console.log("toast-dispatch: sync", result.status, result.errorCode ?? "");
    } catch (error) {
      console.error("toast-dispatch: unexpected error", error);
      captureException(error, { function: "toast-dispatch" });
      await flushObservability();
    }
  })());
  return respond({ ok: true }, 202);
}
