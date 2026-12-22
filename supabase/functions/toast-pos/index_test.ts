import { dbDown, jsonReply, withEnv, withFetch } from "../_shared/test-http.ts";
import { handleRequest } from "./index.ts";

// supabase-js starts a session-refresh timer per client, which the handler never needs to stop.
const noTimerChecks = { sanitizeOps: false, sanitizeResources: false };

const webhook = () =>
  new Request("https://functions.test/toast-pos/webhook", {
    method: "POST",
    headers: { "X-Signature": "a".repeat(64), "X-Timestamp": String(Math.floor(Date.now() / 1000)) },
    body: JSON.stringify({ venue_id: "11111111-1111-4111-8111-111111111111", external_check_id: "check-1" }),
  });

// A gateway drops a check on 401 but retries it on 503.
Deno.test("toast-pos answers 503 when the connection lookup fails and 401 when there is none", noTimerChecks, async () => {
  await withEnv({ SUPABASE_URL: "https://db.test", SUPABASE_SERVICE_ROLE_KEY: "key" }, async () => {
    for (const [reply, status, error] of [
      [dbDown, 503, "temporarily_unavailable"],
      [() => jsonReply([]), 401, "unauthorized_webhook"],
    ] as const) {
      await withFetch(reply, async () => {
        const res = await handleRequest(webhook());
        const body = await res.json();
        if (res.status !== status || body.error !== error) {
          throw new Error(`expected ${status} ${error}, got ${res.status} ${JSON.stringify(body)}`);
        }
      });
    }
  });
});
