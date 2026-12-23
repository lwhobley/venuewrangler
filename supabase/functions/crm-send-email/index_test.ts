import { jsonReply, withEnv, withFetch } from "../_shared/test-http.ts";
import { handleRequest } from "./index.ts";

// supabase-js starts a session-refresh timer per client, which the handler never needs to stop.
const noTimerChecks = { sanitizeOps: false, sanitizeResources: false };

const TEMPLATE = "11111111-1111-4111-8111-111111111111";
const LEAD = "22222222-2222-4222-8222-222222222222";
const ENV = {
  SUPABASE_URL: "https://db.test",
  SUPABASE_ANON_KEY: "anon",
  SUPABASE_SERVICE_ROLE_KEY: "service",
  RESEND_API_KEY: "resend",
  EMAIL_FROM: "team@example.test",
};

/** Activity rows written so far; the fake applies the function's own duplicate lookup to them. */
let activity: Array<{ detail: string; at: number }> = [];

/** Sends once at `now` and returns the Idempotency-Key Resend received. */
async function send(
  now: number,
  subject = "Your event",
  resend: () => Response = () => jsonReply({ id: "email-1" }),
  expectedStatus = 200,
): Promise<string | null> {
  let key: string | null = null;
  const realNow = Date.now;
  Date.now = () => now;
  try {
    await withFetch((call) => {
      const path = call.url.pathname;
      if (call.url.hostname === "api.resend.com") {
        key = call.headers.get("Idempotency-Key");
        return resend();
      }
      if (path.endsWith("/user")) return jsonReply({ id: "caller", email: "manager@example.test" });
      if (path.endsWith("/email_templates")) return jsonReply([{ venue_id: "venue-1" }]);
      if (path.endsWith("/render_email_template")) return jsonReply([{ subject, body: "Hello" }]);
      if (path.endsWith("/venues")) return jsonReply([{ organization_id: "org-1" }]);
      if (path.endsWith("/org_is_entitled") || path.endsWith("/consume_rate_limit")) return jsonReply(true);
      if (path.endsWith("/crm_activity_log")) {
        if (call.method === "POST") {
          activity.push({ detail: JSON.parse(call.body).detail, at: now });
          return new Response(null, { status: 201 });
        }
        const q = call.url.searchParams;
        if (q.get("lead_id") !== `eq.${LEAD}` || q.get("actor_id") !== "eq.caller") throw new Error("unscoped lookup");
        const since = Date.parse(q.get("created_at")!.slice(4));
        return jsonReply(activity.filter((a) => q.get("detail") === `eq.${a.detail}` && a.at >= since).map(() => ({ id: "a" })));
      }
      if (path.endsWith("/crm_leads")) {
        return jsonReply([{ id: LEAD, email: "lead@example.test", organization_id: "org-1", venue_id: "venue-1" }]);
      }
    }, async () => {
      const res = await handleRequest(
        new Request("https://functions.test/crm-send-email", {
          method: "POST",
          headers: { Authorization: "Bearer fixture", "Content-Type": "application/json" },
          body: JSON.stringify({ template_id: TEMPLATE, lead_id: LEAD }),
        }),
      );
      if (res.status !== expectedStatus) throw new Error(`send failed: ${res.status} ${await res.text()}`);
    });
  } finally {
    Date.now = realNow;
  }
  return key;
}

Deno.test("crm-send-email gives a repeated request one idempotency key, a new or later send another", noTimerChecks, async () => {
  await withEnv(ENV, async () => {
    const first = await send(6_000_000);
    if (!first || first.length > 256) throw new Error(`unusable key: ${first}`);
    if (await send(6_001_000) !== first) throw new Error("a double submit would send twice");
    if (await send(6_060_000) === first) throw new Error("a deliberate later send would be swallowed");
    if (await send(6_002_000, "Edited subject") === first) throw new Error("Resend would refuse the edited email");
  });
});

Deno.test("crm-send-email logs a double submit once and a later send again", noTimerChecks, async () => {
  activity = [];
  const logged = (): number => activity.length;
  await withEnv(ENV, async () => {
    await send(6_000_000);
    await send(6_001_000);
    if (logged() !== 1) throw new Error(`logged ${logged()} times`);
    await send(6_060_000);
    if (logged() !== 2) throw new Error("the later send was not logged");
  });
});

Deno.test("crm-send-email treats a repeat of an email still being sent as sent", noTimerChecks, async () => {
  activity = [];
  const logged = (): number => activity.length;
  await withEnv(ENV, async () => {
    const conflict = (name: string) => () => jsonReply({ statusCode: 409, name, message: "x" }, 409);
    await send(6_000_000, "Your event", conflict("concurrent_idempotent_requests"));
    if (logged() !== 0) throw new Error("the first request logs it");
    await send(6_000_000, "Your event", conflict("invalid_idempotent_request"), 502);
  });
});
