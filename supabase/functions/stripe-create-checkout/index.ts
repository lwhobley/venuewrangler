// Creates a Stripe Checkout Session (hosted) for an organization's subscription. The app
// never embeds a payment form or sees Stripe secret material — it opens the returned `url`
// in an external browser (see apps/mobile/lib/features/billing). Caller must be an
// organization_owner/organization_admin of the target organization; membership is checked via
// the caller's own RLS-respecting client, same "derive, don't trust" discipline as
// ai-assistant.
import { corsHeaders, handleCorsPreflight, serveWithCors } from "../_shared/cors.ts";
import { createServiceClient, createUserClient } from "../_shared/supabase-clients.ts";
import { isUuid } from "../_shared/venue-auth.ts";
import { createStripeClient } from "../_shared/stripe.ts";
import { enforceRateLimit } from "../_shared/rate-limit.ts";
import { requireCallerMfa } from "../_shared/mfa.ts";
import { initObservability, captureException, flushObservability } from "../_shared/observability.ts";

initObservability();

function jsonResponse(body: Record<string, unknown>, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });
}

serveWithCors(async (req) => {
  const preflight = handleCorsPreflight(req);
  if (preflight) return preflight;

  try {
    return await handleRequest(req);
  } catch (error) {
    console.error("stripe-create-checkout: unexpected error", error);
    captureException(error, { function: "stripe-create-checkout", path: new URL(req.url).pathname });
    await flushObservability();
    return jsonResponse({ error: "internal_error" }, 500);
  }
});

async function handleRequest(req: Request): Promise<Response> {
  if (req.method !== "POST") {
    return jsonResponse({ error: "method_not_allowed" }, 405);
  }

  const authHeader = req.headers.get("Authorization");
  if (!authHeader) {
    return jsonResponse({ error: "missing_authorization_header" }, 401);
  }

  let payload: { organization_id?: unknown };
  try {
    const parsed: unknown = await req.json();
    // JSON `null`, arrays and scalars parse fine but are not a request body.
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
      return jsonResponse({ error: "invalid_json_body" }, 400);
    }
    payload = parsed as { organization_id?: unknown };
  } catch {
    return jsonResponse({ error: "invalid_json_body" }, 400);
  }

  const organizationId = payload.organization_id;
  if (!organizationId || typeof organizationId !== "string") {
    return jsonResponse({ error: "missing_organization_id" }, 400);
  }
  if (!isUuid(organizationId)) {
    return jsonResponse({ error: "invalid_organization_id" }, 400);
  }

  const userClient = createUserClient(authHeader);
  const { data: userData, error: userError } = await userClient.auth.getUser();
  if (userError || !userData?.user) {
    return jsonResponse({ error: "invalid_or_expired_session" }, 401);
  }

  // Org-level membership (venue_id is null) with an admin-tier role. The RLS policy also lets
  // org admins read every membership in the org, so the caller's own user_id is filtered
  // explicitly: another admin's row must not authorize this caller, and two admins must not
  // make maybeSingle() fail.
  const { data: membership, error: membershipError } = await userClient
    .from("memberships")
    .select("role")
    .eq("user_id", userData.user.id)
    .eq("organization_id", organizationId)
    .is("venue_id", null)
    .in("role", ["organization_owner", "organization_admin"])
    .maybeSingle();

  if (membershipError) {
    console.error("membership lookup failed", membershipError);
    return jsonResponse({ error: "membership_lookup_failed" }, 500);
  }
  if (!membership) {
    return jsonResponse({ error: "not_an_organization_admin" }, 403);
  }

  // MFA step-up for billing changes (audit F04), after the role check.
  const mfaBlocked = await requireCallerMfa(userClient);
  if (mfaBlocked) return mfaBlocked;

  const priceId = Deno.env.get("STRIPE_PRICE_ID");
  const successUrl = Deno.env.get("STRIPE_CHECKOUT_SUCCESS_URL");
  const cancelUrl = Deno.env.get("STRIPE_CHECKOUT_CANCEL_URL");
  if (!priceId || !successUrl || !cancelUrl) {
    console.error("Stripe checkout is not fully configured");
    return jsonResponse({ error: "billing_not_configured" }, 500);
  }
  // The webhook only grants entitlement for STRIPE_ALLOWED_PRICE_IDS (shared Stripe account).
  // Selling a price outside that list would take payment and never unlock the subscription.
  // Match stripe-webhook: in production (or with a live Stripe key), an empty allowlist is a
  // misconfiguration — fail closed rather than take payment that the webhook will refuse.
  const allowedPriceIds = (Deno.env.get("STRIPE_ALLOWED_PRICE_IDS") ?? "")
    .split(",")
    .map((id) => id.trim())
    .filter((id) => id.length > 0);
  const appEnv = (Deno.env.get("ENVIRONMENT") ?? Deno.env.get("APP_ENV") ?? "")
    .toLowerCase();
  const stripeKey = Deno.env.get("STRIPE_SECRET_KEY") ?? "";
  const requirePriceAllowlist = appEnv === "production" || appEnv === "prod" ||
    /^(?:sk|rk)_live_/.test(stripeKey);
  if (requirePriceAllowlist && allowedPriceIds.length === 0) {
    console.error(
      "STRIPE_ALLOWED_PRICE_IDS is required in production; refusing checkout until configured",
    );
    return jsonResponse({ error: "billing_not_configured" }, 500);
  }
  if (allowedPriceIds.length > 0 && !allowedPriceIds.includes(priceId)) {
    console.error("STRIPE_PRICE_ID is not in STRIPE_ALLOWED_PRICE_IDS; refusing checkout");
    return jsonResponse({ error: "billing_not_configured" }, 500);
  }

  const serviceClient = createServiceClient();
  // 10/hour/user (audit B-05); fails open so a limiter outage cannot block paying customers.
  const limited = await enforceRateLimit(
    serviceClient,
    `stripe-checkout:user:${userData.user.id}`,
    10,
    3600,
    { failOpen: true },
  );
  if (limited) return limited;
  const stripe = createStripeClient();

  // Reuse an existing Stripe customer for this organization if one was already created by an
  // earlier checkout attempt; otherwise create one now and persist it immediately, so a
  // retried request (or a later portal-session request) finds the same customer rather than
  // creating a duplicate.
  const { data: existing, error: existingError } = await serviceClient
    .from("subscriptions")
    .select("stripe_customer_id, stripe_subscription_id, status")
    .eq("organization_id", organizationId)
    .maybeSingle();

  if (existingError) {
    console.error("subscription lookup failed", existingError);
    return jsonResponse({ error: "subscription_lookup_failed" }, 500);
  }
  if (existing?.stripe_subscription_id &&
    ["active", "trialing", "past_due", "unpaid"].includes(existing.status)) {
    return jsonResponse({ error: "subscription_already_exists_use_portal" }, 409);
  }

  let stripeCustomerId = existing?.stripe_customer_id as string | undefined;

  if (!stripeCustomerId) {
    const customer = await stripe.customers.create(
      {
        metadata: { organization_id: organizationId },
      },
      { idempotencyKey: `org-customer:${organizationId}` },
    );
    stripeCustomerId = customer.id;

    const { error: upsertError } = await serviceClient
      .from("subscriptions")
      .upsert(
        { organization_id: organizationId, stripe_customer_id: stripeCustomerId },
        { onConflict: "organization_id" },
      );
    if (upsertError) {
      console.error("failed to persist new Stripe customer", upsertError);
      return jsonResponse({ error: "subscription_upsert_failed" }, 500);
    }
  }

  const claimAttempt = async (expiredKey: string | null = null) => {
    const { data, error } = await serviceClient.rpc("claim_subscription_checkout_attempt", {
      p_organization_id: organizationId,
      p_force_new: expiredKey !== null,
      p_expected_key: expiredKey,
    });
    if (error) throw error;
    const attempt = Array.isArray(data) ? data[0] : null;
    if (!attempt?.idempotency_key) throw new Error("Checkout attempt could not be claimed");
    return attempt as { idempotency_key: string; stripe_session_id: string | null };
  };

  let attempt = await claimAttempt();
  if (attempt.stripe_session_id) {
    // An open Checkout Session is the single session all concurrent/retried clients share.
    // If Stripe completed it but its webhook is still in flight, wait for subscription state
    // instead of opening another payment flow.
    // A session Stripe no longer knows (deleted, test data reset, other account) must not wedge
    // the organization on a 500 forever: treat it like an expired session and open a new one.
    let previous: Awaited<ReturnType<typeof stripe.checkout.sessions.retrieve>> | null = null;
    try {
      previous = await stripe.checkout.sessions.retrieve(attempt.stripe_session_id, {
        expand: ["subscription"],
      });
    } catch (error) {
      const code = (error as { code?: string; statusCode?: number })?.code;
      const statusCode = (error as { statusCode?: number })?.statusCode;
      if (code !== "resource_missing" && statusCode !== 404) throw error;
      console.warn("stored Checkout Session no longer exists; starting a new attempt");
    }
    if (previous?.status === "open" && previous.url) {
      return jsonResponse({ url: previous.url });
    }
    if (previous?.status === "complete") {
      // The attempt row keeps a completed session forever, so "complete" alone does not mean
      // its webhook is still in flight. Until the subscription that session created has ended,
      // another Checkout would charge twice; once it has ended (a churned customer), rotate the
      // attempt like an expired session.
      const subscription = previous.subscription;
      if (
        !subscription || typeof subscription === "string" ||
        !["canceled", "incomplete_expired"].includes(subscription.status)
      ) {
        return jsonResponse({ error: "checkout_completed_processing" }, 409);
      }
    }
    attempt = await claimAttempt(attempt.idempotency_key);
  }

  const session = await stripe.checkout.sessions.create({
    mode: "subscription",
    customer: stripeCustomerId,
    line_items: [{ price: priceId, quantity: 1 }],
    success_url: successUrl,
    cancel_url: cancelUrl,
    metadata: { organization_id: organizationId },
  }, { idempotencyKey: attempt.idempotency_key });

  if (!session.url || !session.expires_at) {
    return jsonResponse({ error: "checkout_session_unavailable" }, 502);
  }
  const { data: recorded, error: recordError } = await serviceClient.rpc(
    "record_subscription_checkout_session",
    {
      p_organization_id: organizationId,
      p_idempotency_key: attempt.idempotency_key,
      p_stripe_session_id: session.id,
      p_expires_at: new Date(session.expires_at * 1000).toISOString(),
    },
  );
  if (recordError || recorded !== true) {
    console.error("checkout session persistence failed", recordError?.code ?? "claim_lost");
    return jsonResponse({ error: "checkout_session_persistence_failed" }, 503);
  }

  return jsonResponse({ url: session.url });
}
