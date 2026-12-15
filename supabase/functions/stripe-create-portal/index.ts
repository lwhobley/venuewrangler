// Creates a Stripe Billing Portal Session (hosted) so an org admin can manage/cancel their
// subscription or update a payment method, without the app ever touching card data. Same
// membership-check discipline as stripe-create-checkout.
import { corsHeaders, handleCorsPreflight, serveWithCors } from "../_shared/cors.ts";
import { createServiceClient, createUserClient } from "../_shared/supabase-clients.ts";
import { createStripeClient } from "../_shared/stripe.ts";
import { enforceRateLimit } from "../_shared/rate-limit.ts";
import { requireCallerMfa } from "../_shared/mfa.ts";
import { isUuid } from "../_shared/venue-auth.ts";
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
    console.error("stripe-create-portal: unexpected error", error);
    captureException(error, { function: "stripe-create-portal", path: new URL(req.url).pathname });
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

  let payload: { organization_id?: string };
  try {
    payload = await req.json();
  } catch {
    return jsonResponse({ error: "invalid_json_body" }, 400);
  }
  if (!payload || typeof payload !== "object" || Array.isArray(payload)) {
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

  const serviceClient = createServiceClient();

  // 10/hour/user (audit B-05). Fails open: a limiter outage should not lock admins out of
  // managing billing.
  const limited = await enforceRateLimit(
    serviceClient,
    `stripe-portal:user:${userData.user.id}`,
    10,
    3600,
    { failOpen: true },
  );
  if (limited) return limited;

  const { data: subscription, error: subscriptionError } = await serviceClient
    .from("subscriptions")
    .select("stripe_customer_id")
    .eq("organization_id", organizationId)
    .maybeSingle();

  if (subscriptionError) {
    console.error("subscription lookup failed", subscriptionError);
    return jsonResponse({ error: "subscription_lookup_failed" }, 500);
  }
  if (!subscription?.stripe_customer_id) {
    return jsonResponse({ error: "no_stripe_customer" }, 404);
  }

  const returnUrl = Deno.env.get("STRIPE_PORTAL_RETURN_URL");
  if (!returnUrl) {
    console.error("STRIPE_PORTAL_RETURN_URL is not configured");
    return jsonResponse({ error: "billing_not_configured" }, 500);
  }

  const stripe = createStripeClient();
  // The Stripe account is shared with unrelated projects, so its DEFAULT portal configuration
  // could expose their prices. Pin a dedicated configuration (restricted to this app's price,
  // with cancel/payment-method only) via STRIPE_PORTAL_CONFIGURATION_ID (audit B-06).
  // In production (live key or ENVIRONMENT/APP_ENV=production), fail closed if unset.
  const portalConfiguration = (Deno.env.get("STRIPE_PORTAL_CONFIGURATION_ID") ?? "").trim();
  const appEnv = (Deno.env.get("ENVIRONMENT") ?? Deno.env.get("APP_ENV") ?? "").toLowerCase();
  const stripeKey = Deno.env.get("STRIPE_SECRET_KEY") ?? "";
  const requirePortalConfig =
    appEnv === "production" || appEnv === "prod" || /^(?:sk|rk)_live_/.test(stripeKey);
  if (requirePortalConfig && !portalConfiguration) {
    console.error("STRIPE_PORTAL_CONFIGURATION_ID is required in production");
    return jsonResponse({ error: "billing_not_configured" }, 500);
  }
  const session = await stripe.billingPortal.sessions.create({
    customer: subscription.stripe_customer_id,
    return_url: returnUrl,
    ...(portalConfiguration ? { configuration: portalConfiguration } : {}),
  });

  return jsonResponse({ url: session.url });
}
