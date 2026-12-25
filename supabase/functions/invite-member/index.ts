import { corsHeaders, handleCorsPreflight, serveWithCors } from "../_shared/cors.ts";
import {
  createServiceClient,
  createUserClient,
} from "../_shared/supabase-clients.ts";
import { enforceRateLimit } from "../_shared/rate-limit.ts";
import { captureException, flushObservability, initObservability } from "../_shared/observability.ts";
import { isUuid } from "../_shared/venue-auth.ts";

initObservability();

function json(body: Record<string, unknown>, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });
}

// The caller RPC authorizes the venue and derives organization and inviter. Never use a
// service-role insert for caller-supplied venue/role data. Sending failure remains visible.
export interface InviteDeps {
  userClient: typeof createUserClient;
  serviceClient: typeof createServiceClient;
  rateLimit: typeof enforceRateLimit;
  env: (name: string) => string | undefined;
  send: typeof fetch;
}
const defaults: InviteDeps = {
  userClient: createUserClient,
  serviceClient: createServiceClient,
  rateLimit: enforceRateLimit,
  env: (name) => Deno.env.get(name),
  send: (...args) => fetch(...args),
};
export async function handleInvite(
  req: Request,
  deps: InviteDeps = defaults,
): Promise<Response> {
  const preflight = handleCorsPreflight(req);
  if (preflight) return preflight;
  if (req.method !== "POST") return json({ error: "method_not_allowed" }, 405);
  const header = req.headers.get("Authorization");
  if (!header) return json({ error: "unauthorized" }, 401);
  const user = deps.userClient(header);
  const { data: auth, error: authError } = await user.auth.getUser();
  if (authError || !auth.user) return json({ error: "unauthorized" }, 401);
  const body = await req.json().catch(() => null);
  if (
    !body || typeof body !== "object" || Array.isArray(body) ||
    !isUuid(body.venue_id) ||
    typeof body.email !== "string" || body.email.length > 254 ||
    !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(body.email) ||
    !["staff", "supervisor", "venue_manager"].includes(body.role) ||
    (body.display_name != null &&
      (typeof body.display_name !== "string" || body.display_name.length > 120))
  ) {
    return json({ error: "invalid_invite" }, 400);
  }
  const key = deps.env("RESEND_API_KEY");
  const from = deps.env("EMAIL_FROM");
  const appUrl = deps.env("INVITE_APP_URL");
  if (!key || !from || !appUrl || !appUrl.startsWith("https://")) {
    return json({ error: "invite_email_not_configured" }, 503);
  }
  const block = await deps.rateLimit(
    deps.serviceClient(),
    `invite:user:${auth.user.id}`,
    50,
    86400,
  );
  if (block) return block;
  const { data: invite, error } = await user.rpc("prepare_staff_invite", {
    p_venue_id: body.venue_id,
    p_email: body.email,
    p_role: body.role,
    p_display_name: body.display_name ?? null,
  });
  if (error?.code === "42501") {
    // prepare_staff_invite raises 'mfa_required' under the same code as a role refusal.
    return json({
      error: error.message === "mfa_required"
        ? "mfa_required"
        : "invite_not_allowed",
    }, 403);
  }
  // Bad data (22), a constraint (23) or a rule raised in PL/pgSQL (P0) is about this invite.
  if (error && /^(22|23|P0)/.test(error.code ?? "")) {
    return json({ error: "invite_not_allowed" }, 400);
  }
  if (error || !invite) {
    console.error("invite-member: prepare_staff_invite failed", error);
    return json({ error: "temporarily_unavailable" }, 503);
  }
  // No bearer token in this link: membership acceptance requires a confirmed session for
  // exactly the stored email. The configured URL is a deployment value, never request input.
  let response: Response;
  try {
    response = await deps.send("https://api.resend.com/emails", {
      method: "POST",
      headers: {
        Authorization: `Bearer ${key}`,
        "Content-Type": "application/json",
        // A repeat invite reuses the pending invite id, and Resend replays its stored response
        // for a repeated key without sending. The minute keeps a double-submitted request to one
        // email while a deliberate re-invite still sends.
        "Idempotency-Key": `staff-invite-${invite.id}-${Math.floor(Date.now() / 60000)}`,
      },
      body: JSON.stringify({
        from,
        to: [invite.email],
        subject: "Join your team on Venue Wrangler",
        text:
          `Your manager invited you to Venue Wrangler. Open ${appUrl}, choose Join your team and sign up with ${invite.email}. Confirm your email, then accept your pending invitation. If you already have an account, sign in and open Invitations. This invitation expires in 14 days.`,
      }),
      signal: AbortSignal.timeout(10000),
    });
  } catch (sendError) {
    console.error("invite-member: resend request threw", sendError);
    captureException(sendError, { function: "invite-member", invite_id: invite.id });
    await flushObservability();
    return json(
      { error: "invite_saved_email_failed", invite_id: invite.id },
      502,
    );
  }
  if (!response.ok) {
    return json(
      { error: "invite_saved_email_failed", invite_id: invite.id },
      502,
    );
  }
  return json({ ok: true, invite_id: invite.id });
}

if (import.meta.main) {
  serveWithCors(async (req) => {
    try {
      return await handleInvite(req);
    } catch (error) {
      console.error("invite-member: unexpected error", error);
      captureException(error, { function: "invite-member" });
      await flushObservability();
      return json({ error: "invite_unavailable" }, 503);
    }
  });
}
