// Receives Stripe webhook events and is the ONLY writer of public.subscriptions. Deployed
// with verify_jwt=false (Stripe calls this directly with no Supabase user JWT) — signature
// verification via STRIPE_WEBHOOK_SECRET is what authenticates the caller instead. Uses
// `constructEventAsync` (not the sync `constructEvent`) because Deno's edge runtime has no
// Node crypto module; the async variant uses Web Crypto (SubtleCrypto) instead.
//
// Stripe is used only for the platform app-subscription here — never Stripe Connect. There is
// no connected-account flow in this app, so a single webhook secret is all this ever verifies
// against.
import { createServiceClient } from "../_shared/supabase-clients.ts";
import { createStripeClient } from "../_shared/stripe.ts";
import type Stripe from "stripe";
import {
  captureException,
  flushObservability,
  initObservability,
} from "../_shared/observability.ts";
import { planItem, subscriptionEventAction } from "../_shared/stripe-price.ts";
import { readBoundedText, RequestTooLargeError } from "../_shared/request-body.ts";

const MAX_STRIPE_WEBHOOK_BYTES = 512 * 1024;

initObservability();

export interface StripeWebhookDeps {
  env: (name: string) => string | undefined;
  createStripeClient: typeof createStripeClient;
  createServiceClient: typeof createServiceClient;
}

const defaultDeps: StripeWebhookDeps = {
  env: (name) => Deno.env.get(name),
  createStripeClient,
  createServiceClient,
};

if (import.meta.main) {
  Deno.serve((req) => handleStripeWebhook(req));
}

export async function handleStripeWebhook(
  req: Request,
  deps: StripeWebhookDeps = defaultDeps,
): Promise<Response> {
  if (req.method !== "POST") {
    return new Response(JSON.stringify({ error: "method_not_allowed" }), {
      status: 405,
    });
  }

  const signature = req.headers.get("stripe-signature");
  const webhookSecret = deps.env("STRIPE_WEBHOOK_SECRET");
  if (!signature || !webhookSecret) {
    return new Response(
      JSON.stringify({ error: "missing_signature_or_secret" }),
      {
        status: 400,
      },
    );
  }

  let rawBody: string;
  try {
    rawBody = await readBoundedText(req, MAX_STRIPE_WEBHOOK_BYTES);
  } catch (err) {
    if (err instanceof RequestTooLargeError) {
      return new Response(JSON.stringify({ error: "payload_too_large" }), {
        status: 413,
      });
    }
    return new Response(JSON.stringify({ error: "invalid_body" }), {
      status: 400,
    });
  }
  const stripe = deps.createStripeClient();

  let event: Stripe.Event;
  try {
    event = await stripe.webhooks.constructEventAsync(
      rawBody,
      signature,
      webhookSecret,
    );
  } catch (err) {
    // Message only: the SDK's signature error carries the signature header and the raw body.
    console.error(
      "Stripe webhook signature verification failed",
      err instanceof Error ? err.message : "unknown error",
    );
    return new Response(JSON.stringify({ error: "invalid_signature" }), {
      status: 400,
    });
  }

  const serviceClient = deps.createServiceClient();

  // Idempotency: never apply the same Stripe event twice (retries, redelivery).
  const { data: alreadySeen } = await serviceClient
    .from("stripe_processed_events")
    .select("event_id")
    .eq("event_id", event.id)
    .maybeSingle();
  if (alreadySeen) {
    return new Response(JSON.stringify({ received: true, duplicate: true }), {
      status: 200,
    });
  }

  // Applies a subscription's state in ONE atomic statement (public.apply_stripe_subscription_state):
  // the "is this newer than what we have" check and the write cannot be split by a racing
  // delivery. Returns whether a row was written.
  async function applyState(
    customerId: string,
    expectedEventId: string | null,
    subscription: Stripe.Subscription | null,
    statusOverride?: string,
  ): Promise<boolean> {
    // As of this account's API version, current_period_end lives on each subscription ITEM,
    // not the top-level Subscription. Read it (and the price) from the item on this app's plan:
    // a Dashboard add-on can add items in any order, so item 0 is not necessarily the plan.
    const item = planItem(subscription, allowedPriceIds) ??
      subscription?.items.data[0];
    const periodEnd = item?.current_period_end;
    const { data, error } = await serviceClient.rpc(
      "reconcile_stripe_subscription_state",
      {
        p_expected_event_id: expectedEventId,
        p_customer_id: customerId,
        p_subscription_id: subscription?.id ?? null,
        p_price_id: item?.price?.id ?? null,
        p_status: statusOverride ?? subscription?.status ?? "none",
        p_current_period_end: periodEnd
          ? new Date(periodEnd * 1000).toISOString()
          : null,
        p_cancel_at_period_end: subscription?.cancel_at_period_end ?? false,
        p_event_id: event.id,
        p_event_created: event.created,
      },
    );
    if (error) throw error;
    return data === true;
  }

  // The event payload is a snapshot from when it fired; a late or replayed delivery would carry
  // old state. Ask Stripe for the subscription as it is now. A deleted subscription may no
  // longer be retrievable, in which case the event's own copy (status canceled) is the answer.
  async function currentSubscription(
    subscriptionId: string,
    fallback: Stripe.Subscription | null,
  ): Promise<Stripe.Subscription> {
    try {
      return await stripe.subscriptions.retrieve(subscriptionId);
    } catch (err) {
      if (fallback && event.type === "customer.subscription.deleted") {
        return fallback;
      }
      throw err;
    }
  }

  // This Stripe account is shared with unrelated projects, and the billing portal could move a
  // customer onto one of their prices. STRIPE_ALLOWED_PRICE_IDS (comma list) gates which
  // prices can grant entitlement. In production (live Stripe key or ENVIRONMENT/APP_ENV=production)
  // an empty allowlist is a misconfiguration: subscription events return 500 until it is set (M19).
  const allowedPriceIds = (deps.env("STRIPE_ALLOWED_PRICE_IDS") ?? "")
    .split(",")
    .map((id) => id.trim())
    .filter((id) => id.length > 0);
  const appEnv = (deps.env("ENVIRONMENT") ?? deps.env("APP_ENV") ?? "")
    .toLowerCase();
  const stripeKey = deps.env("STRIPE_SECRET_KEY") ?? "";
  const requirePriceAllowlist = appEnv === "production" || appEnv === "prod" ||
    /^(?:sk|rk)_live_/.test(stripeKey);
  // Only block subscription-affecting events when the allowlist is missing in production.
  // Unrelated event types on this shared Stripe account still ack with 200.
  function priceAllowlistMisconfigured(): boolean {
    return requirePriceAllowlist && allowedPriceIds.length === 0;
  }
  function isAllowedPrice(subscription: Stripe.Subscription | null): boolean {
    if (allowedPriceIds.length === 0) {
      // Non-prod may omit the allowlist for local testing; production subscription handlers
      // refuse earlier via priceAllowlistMisconfigured().
      return true;
    }
    if (!subscription) return true;
    return planItem(subscription, allowedPriceIds) !== null;
  }
  async function refuseMissingPriceAllowlist(): Promise<Response> {
    console.error(
      "STRIPE_ALLOWED_PRICE_IDS is required in production; refusing webhook until configured",
      { eventId: event.id, eventType: event.type },
    );
    captureException(new Error("STRIPE_ALLOWED_PRICE_IDS_required"), {
      function: "stripe-webhook",
      event_type: event.type,
    });
    await flushObservability();
    return new Response(JSON.stringify({ error: "price_allowlist_required" }), {
      status: 500,
    });
  }

  try {
    switch (event.type) {
      case "checkout.session.completed": {
        const session = event.data.object as Stripe.Checkout.Session;
        // Shared Stripe account: ignore non-subscription checkouts (e.g. one-off payment or
        // setup checkouts from unrelated products, which may have no customer) and ack with 200.
        if (session.mode !== "subscription") {
          break;
        }
        if (priceAllowlistMisconfigured()) {
          return await refuseMissingPriceAllowlist();
        }

        const metadataOrganizationId = session.metadata?.organization_id;
        const customerId = typeof session.customer === "string"
          ? session.customer
          : session.customer?.id;
        const subscriptionId = typeof session.subscription === "string"
          ? session.subscription
          : session.subscription?.id;

        // Shared Stripe account: only apply checkout for customers this app already bound in
        // stripe-create-checkout. Never trust metadata.organization_id as the tenant key (H2).
        if (!customerId) {
          throw new Error("subscription checkout missing customer");
        }

        const { data: existingSub, error: existingSubError } =
          await serviceClient
            .from("subscriptions")
            .select("organization_id,last_event_id")
            .eq("stripe_customer_id", customerId)
            .maybeSingle();
        if (existingSubError) throw existingSubError;
        if (!existingSub?.organization_id) {
          // Customer belongs to another product on this account, or checkout ran without a
          // pre-persisted subscriptions row — do not create entitlement from metadata.
          break;
        }

        if (
          typeof metadataOrganizationId === "string" &&
          metadataOrganizationId.length > 0 &&
          metadataOrganizationId !== existingSub.organization_id
        ) {
          console.warn(
            "ignoring checkout: metadata.organization_id mismatches bound customer",
            {
              eventId: event.id,
              customerId,
              metadataOrganizationId,
              boundOrganizationId: existingSub.organization_id,
            },
          );
          break;
        }

        // A completed checkout does not mean the subscription is active (the first payment can
        // still be incomplete or require action), so take the real status from Stripe instead
        // of assuming it. No subscription on the session leaves the row at 'none'.
        const subscription = subscriptionId
          ? await currentSubscription(subscriptionId, null)
          : null;
        if (!isAllowedPrice(subscription)) {
          console.warn(
            "ignoring checkout for a price not in STRIPE_ALLOWED_PRICE_IDS",
            {
              eventId: event.id,
              priceId: subscription?.items.data[0]?.price?.id,
            },
          );
          break;
        }
        // Update by stripe_customer_id only — same path as subscription lifecycle events.
        const applied = await applyState(
          customerId,
          existingSub.last_event_id ?? null,
          subscription,
        );
        if (!applied) {
          console.warn("checkout event not applied", {
            eventId: event.id,
            customerId,
            organizationId: existingSub.organization_id,
          });
        }
        break;
      }

      case "customer.subscription.created":
      case "customer.subscription.updated":
      case "customer.subscription.deleted": {
        if (priceAllowlistMisconfigured()) {
          return await refuseMissingPriceAllowlist();
        }

        const eventSubscription = event.data.object as Stripe.Subscription;
        const customerId = typeof eventSubscription.customer === "string"
          ? eventSubscription.customer
          : eventSubscription.customer.id;

        // Read the revision before calling Stripe. A concurrent writer invalidates the snapshot.
        const { data: stored, error: storedError } = await serviceClient
          .from("subscriptions")
          .select("stripe_subscription_id,stripe_price_id,last_event_id")
          .eq("stripe_customer_id", customerId)
          .maybeSingle();
        if (storedError) throw storedError;
        if (!stored) break;
        const subscription = await currentSubscription(
          eventSubscription.id,
          eventSubscription,
        );
        const action = subscriptionEventAction({
          eventType: event.type,
          subscription,
          allowedPriceIds,
          stored,
        });
        if (action === "skip") {
          console.warn(
            "ignoring subscription event for a price not in STRIPE_ALLOWED_PRICE_IDS",
            {
              eventType: event.type,
              eventId: event.id,
              priceIds: subscription.items.data.map((i) => i.price?.id),
            },
          );
          break;
        }
        if (
          action === "cancel" && event.type !== "customer.subscription.deleted"
        ) {
          console.warn(
            "subscription moved off an allowed price; applying as canceled",
            {
              eventId: event.id,
              priceIds: subscription.items.data.map((i) => i.price?.id),
            },
          );
        }
        const applied = await applyState(
          customerId,
          stored.last_event_id ?? null,
          subscription,
          action === "cancel" ? "canceled" : undefined,
        );
        if (!applied) {
          // Either a customer from another product on this shared Stripe account, or an event
          // older than the state already stored — both are correct to skip.
          console.warn("subscription event not applied", {
            eventType: event.type,
            eventId: event.id,
            customerId,
          });
        }
        break;
      }

      default:
        // Every other event type is intentionally ignored — only the cases above affect
        // subscription state this app cares about.
        break;
    }

    // Record the event only after it applied cleanly so a failed handler retries.
    const { error: recordError } = await serviceClient
      .from("stripe_processed_events")
      .insert({ event_id: event.id, event_type: event.type });
    // 23505 = a concurrent delivery of this same event already recorded it — fine, the
    // handlers above are idempotent. Anything else must surface so Stripe retries.
    if (recordError && recordError.code !== "23505") throw recordError;
  } catch (err) {
    // Stripe retries on a non-2xx response. Never acknowledge a subscription
    // change until it has actually been persisted.
    console.error("stripe-webhook handler error", err);
    captureException(err, {
      function: "stripe-webhook",
      path: new URL(req.url).pathname,
      event_type: event.type,
    });
    await flushObservability();
    return new Response(JSON.stringify({ error: "webhook_handler_error" }), {
      status: 500,
    });
  }

  return new Response(JSON.stringify({ received: true }), { status: 200 });
}
