// Staff Email + 4-digit PIN sign-in.
//
// Deployed with verify_jwt = false because the caller is signing in and has no JWT yet.
// Security controls:
//   * Uses serveWithCors (strict origin allowlist, never '*').
//   * Enforces per-IP (30/15m) and per-email (10/15m) rate limits via consume_rate_limit
//     (fail-closed so a limiter outage cannot permit brute-force guessing). The client IP comes
//     only from platform-asserted headers (cf-connecting-ip, then x-real-ip). Client-supplied
//     X-Forwarded-For is ignored so an attacker cannot rotate IP buckets. A request with no
//     platform IP shares one "unknown" bucket instead of skipping the limit.
//   * Delegates PIN verification to public.verify_staff_login_pin, which checks bcrypt hashes
//     in Postgres, excludes organization owners and admins, locks an account for 15 minutes
//     after 5 wrong PINs and until a manager reset after the third lock, pauses PIN sign-in for
//     an organization after 100 failures in 24 hours, and answers every failure (locked,
//     unknown, wrong PIN) identically so responses do not reveal which emails are staff.
//   * Returns a one-time Supabase magiclink token_hash exchanged by the client via verifyOTP,
//     marked Cache-Control: no-store.
import { corsHeaders, handleCorsPreflight, serveWithCors } from "../_shared/cors.ts";
import { createServiceClient } from "../_shared/supabase-clients.ts";
import { enforceRateLimit } from "../_shared/rate-limit.ts";
import { readBoundedJson, RequestTooLargeError } from "../_shared/request-body.ts";
import { sha256Hex } from "../_shared/crypto.ts";

const MAX_PIN_BODY_BYTES = 4 * 1024;

const EMAIL_RE = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;
const PIN_RE = /^[0-9]{4}$/;

function json(body: Record<string, unknown>, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json", "Cache-Control": "no-store" },
  });
}

function clientIp(req: Request): string | null {
  // Prefer headers the edge sets and overwrites. Do not trust X-Forwarded-For: clients can
  // append hops, and taking the last hop lets an attacker rotate per-IP rate-limit buckets.
  const cf = req.headers.get("cf-connecting-ip")?.trim();
  if (cf) return cf;
  const real = req.headers.get("x-real-ip")?.trim();
  if (real) return real;
  return null;
}

export interface PinSignInDeps {
  serviceClient: typeof createServiceClient;
  rateLimit: typeof enforceRateLimit;
}

const defaultDeps: PinSignInDeps = {
  serviceClient: createServiceClient,
  rateLimit: enforceRateLimit,
};

export async function handlePinSignIn(
  req: Request,
  deps: PinSignInDeps = defaultDeps,
): Promise<Response> {
  const preflight = handleCorsPreflight(req);
  if (preflight) return preflight;
  if (req.method !== "POST") return json({ error: "method_not_allowed" }, 405);

  const service = deps.serviceClient();
  const ip = clientIp(req) ?? "unknown";
  const ipHash = await sha256Hex(new TextEncoder().encode(`pin-ip:${ip}`));
  const ipLimited = await deps.rateLimit(service, `pin-signin:ip:${ipHash}`, 30, 900, {
    failOpen: false,
  });
  if (ipLimited) return ipLimited;

  let raw: unknown;
  try {
    raw = await readBoundedJson(req, MAX_PIN_BODY_BYTES);
  } catch (err) {
    if (err instanceof RequestTooLargeError) {
      return json({ error: "payload_too_large" }, 413);
    }
    return json({ error: "invalid_request" }, 400);
  }
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) {
    return json({ error: "invalid_request" }, 400);
  }
  const body = raw as Record<string, unknown>;
  const email = typeof body.email === "string" ? body.email.trim().toLowerCase() : "";
  const pin = typeof body.pin === "string" ? body.pin.trim() : "";

  if (!email || email.length > 254 || !EMAIL_RE.test(email) || !PIN_RE.test(pin)) {
    return json({ error: "invalid_request" }, 400);
  }

  const emailHash = await sha256Hex(new TextEncoder().encode(`pin-email:${email}`));
  const emailLimited = await deps.rateLimit(service, `pin-signin:email:${emailHash}`, 10, 900, {
    failOpen: false,
  });
  if (emailLimited) return emailLimited;

  const { data: verifyRows, error: verifyError } = await service.rpc("verify_staff_login_pin", {
    p_email: email,
    p_pin: pin,
  });
  if (verifyError) {
    console.error("pin-sign-in: verify_staff_login_pin failed", verifyError);
    return json({ error: "pin_signin_unavailable" }, 503);
  }

  const row = Array.isArray(verifyRows)
    ? verifyRows[0] as { outcome?: string; email?: string | null } | undefined
    : undefined;

  // Every failure gets the same answer, so it never reveals which emails belong to staff.
  if (!row || row.outcome !== "ok" || !row.email) {
    return json({ error: "invalid_credentials" }, 401);
  }

  const { data: link, error: linkError } = await service.auth.admin.generateLink({
    type: "magiclink",
    email: row.email,
  });
  const tokenHash = link?.properties?.hashed_token;
  if (linkError || !tokenHash) {
    console.error("pin-sign-in: generateLink failed", linkError);
    return json({ error: "pin_signin_unavailable" }, 503);
  }

  return json({ token_hash: tokenHash, email: row.email }, 200);
}

if (import.meta.main) {
  serveWithCors(async (req) => {
    try {
      return await handlePinSignIn(req);
    } catch (error) {
      console.error("pin-sign-in: unexpected error", error);
      return json({ error: "pin_signin_unavailable" }, 503);
    }
  });
}
