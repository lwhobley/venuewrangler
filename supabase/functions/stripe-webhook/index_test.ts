import type Stripe from "stripe";
import { handleStripeWebhook, type StripeWebhookDeps } from "./index.ts";

function equal(actual: unknown, expected: unknown, label?: string) {
  const a = JSON.stringify(actual);
  const e = JSON.stringify(expected);
  if (a !== e) {
    throw new Error(`${label ? `${label}: ` : ""}expected ${e}, got ${a}`);
  }
}

function makeFixture(opts: {
  event: Partial<Stripe.Event>;
  env?: Record<string, string>;
  boundOrgId?: string | null;
  lastEventId?: string;
  reconciliationConflict?: boolean;
  retrievedSubscription?: Partial<Stripe.Subscription>;
  signatureError?: Error;
}) {
  const processedEvents: Array<Record<string, unknown>> = [];
  const rpcCalls: Array<{ fn: string; params: Record<string, unknown> }> = [];

  const envMap: Record<string, string> = {
    STRIPE_WEBHOOK_SECRET: "whsec_test",
    STRIPE_ALLOWED_PRICE_IDS: "price_allowed_1",
    ...(opts.env ?? {}),
  };

  const stripe = {
    webhooks: {
      constructEventAsync: () =>
        opts.signatureError
          ? Promise.reject(opts.signatureError)
          : Promise.resolve(opts.event as Stripe.Event),
    },
    subscriptions: {
      retrieve: () =>
        Promise.resolve(
          (opts.retrievedSubscription ?? {
            id: "sub_123",
            status: "active",
            cancel_at_period_end: false,
            items: {
              data: [
                {
                  price: { id: "price_allowed_1" },
                  current_period_end: 1800000000,
                },
              ],
            },
          }) as Stripe.Subscription,
        ),
    },
  };

  const serviceClient = {
    from: (table: string) => ({
      select: () => ({
        eq: () => ({
          maybeSingle: () => {
            if (table === "stripe_processed_events") {
              return Promise.resolve({ data: null, error: null });
            }
            if (table === "subscriptions") {
              return Promise.resolve({
                data: opts.boundOrgId
                  ? {
                    organization_id: opts.boundOrgId,
                    last_event_id: opts.lastEventId,
                  }
                  : null,
                error: null,
              });
            }
            return Promise.resolve({ data: null, error: null });
          },
        }),
      }),
      insert: (row: Record<string, unknown>) => {
        if (table === "stripe_processed_events") processedEvents.push(row);
        return Promise.resolve({ error: null });
      },
    }),
    rpc: (fn: string, params: Record<string, unknown>) => {
      rpcCalls.push({ fn, params });
      return Promise.resolve(
        opts.reconciliationConflict
          ? {
            data: null,
            error: { code: "40001", message: "subscription changed" },
          }
          : { data: true, error: null },
      );
    },
  };

  const deps: StripeWebhookDeps = {
    env: (name) => envMap[name],
    createStripeClient: () =>
      stripe as unknown as ReturnType<StripeWebhookDeps["createStripeClient"]>,
    createServiceClient: () =>
      serviceClient as unknown as ReturnType<
        StripeWebhookDeps["createServiceClient"]
      >,
  };

  const req = new Request("https://functions.test/stripe-webhook", {
    method: "POST",
    headers: { "stripe-signature": "t=1,v1=sig" },
    body: "{}",
  });

  return { deps, req, processedEvents, rpcCalls };
}

// The SDK's signature error carries the signature header and the raw request body.
Deno.test("stripe-webhook logs only the message of a signature verification failure", async () => {
  const f = makeFixture({
    event: {},
    signatureError: Object.assign(new Error("No signatures found"), {
      header: "t=1,v1=sig",
      payload: '{"secret":"raw-webhook-body"}',
    }),
  });
  const logged: unknown[] = [];
  const realError = console.error;
  console.error = (...args: unknown[]) => {
    logged.push(...args);
  };
  let res: Response;
  try {
    res = await handleStripeWebhook(f.req, f.deps);
  } finally {
    console.error = realError;
  }
  equal(res.status, 400, "status");
  equal(await res.json(), { error: "invalid_signature" }, "body");
  equal(
    logged,
    ["Stripe webhook signature verification failed", "No signatures found"],
    "logged",
  );
});

Deno.test("stripe-webhook ignores non-subscription checkout.session.completed (mode=payment, customer=null) with 200", async () => {
  const f = makeFixture({
    event: {
      id: "evt_payment_1",
      type: "checkout.session.completed",
      created: 1733200000,
      data: {
        object: {
          id: "cs_payment_1",
          mode: "payment",
          customer: null,
          subscription: null,
          metadata: {},
        } as unknown as Stripe.Checkout.Session,
      },
    },
    // Even in production without an allowlist, unrelated non-subscription checkouts should ack 200.
    env: { ENVIRONMENT: "production", STRIPE_ALLOWED_PRICE_IDS: "" },
  });

  const res = await handleStripeWebhook(f.req, f.deps);
  equal(res.status, 200, "status");
  equal(await res.json(), { received: true }, "body");
  equal(f.rpcCalls.length, 0, "no subscription state applied");
  equal(f.processedEvents.length, 1, "event recorded as processed");
  equal(f.processedEvents[0].event_id, "evt_payment_1", "recorded event_id");
});

Deno.test("stripe-webhook ignores setup checkout.session.completed (mode=setup, customer=null) with 200", async () => {
  const f = makeFixture({
    event: {
      id: "evt_setup_1",
      type: "checkout.session.completed",
      created: 1733200001,
      data: {
        object: {
          id: "cs_setup_1",
          mode: "setup",
          customer: null,
          subscription: null,
          metadata: {},
        } as unknown as Stripe.Checkout.Session,
      },
    },
  });

  const res = await handleStripeWebhook(f.req, f.deps);
  equal(res.status, 200, "status");
  equal(await res.json(), { received: true }, "body");
  equal(f.rpcCalls.length, 0, "no subscription state applied");
  equal(f.processedEvents.length, 1, "event recorded");
});

Deno.test("stripe-webhook still returns 500 for subscription checkout.session.completed missing customer", async () => {
  const f = makeFixture({
    event: {
      id: "evt_sub_nocust_1",
      type: "checkout.session.completed",
      created: 1733200002,
      data: {
        object: {
          id: "cs_sub_1",
          mode: "subscription",
          customer: null,
          subscription: "sub_123",
          metadata: {},
        } as unknown as Stripe.Checkout.Session,
      },
    },
  });

  const res = await handleStripeWebhook(f.req, f.deps);
  equal(res.status, 500, "status");
  equal(f.processedEvents.length, 0, "failed event not marked processed");
});

Deno.test("stripe-webhook applies subscription checkout.session.completed for a bound customer", async () => {
  const f = makeFixture({
    event: {
      id: "evt_sub_ok_1",
      type: "checkout.session.completed",
      created: 1733200003,
      data: {
        object: {
          id: "cs_sub_ok_1",
          mode: "subscription",
          customer: "cus_bound_1",
          subscription: "sub_123",
          metadata: { organization_id: "org-1" },
        } as unknown as Stripe.Checkout.Session,
      },
    },
    boundOrgId: "org-1",
  });

  const res = await handleStripeWebhook(f.req, f.deps);
  equal(res.status, 200, "status");
  equal(f.rpcCalls.length, 1, "apply_stripe_subscription_state called");
  equal(f.rpcCalls[0].fn, "reconcile_stripe_subscription_state", "rpc name");
  equal(
    f.rpcCalls[0].params.p_expected_event_id,
    null,
    "updates by stripe_customer_id",
  );
  equal(f.rpcCalls[0].params.p_customer_id, "cus_bound_1", "customer id");
  equal(f.rpcCalls[0].params.p_subscription_id, "sub_123", "subscription id");
  equal(f.processedEvents.length, 1, "event recorded");
});

Deno.test("a concurrent Stripe write leaves the event available for a fresh reconciliation", async () => {
  const fixture = makeFixture({
    event: {
      id: "evt_next",
      type: "checkout.session.completed",
      created: 1733200000,
      data: {
        object: {
          id: "cs_next",
          mode: "subscription",
          customer: "cus_next",
          subscription: "sub_123",
        } as Stripe.Checkout.Session,
      },
    },
    boundOrgId: "org_1",
    lastEventId: "evt_previous",
    reconciliationConflict: true,
  });
  const response = await handleStripeWebhook(fixture.req, fixture.deps);
  equal(response.status, 500);
  equal(fixture.rpcCalls[0].params.p_expected_event_id, "evt_previous");
  equal(fixture.processedEvents.length, 0);
});
