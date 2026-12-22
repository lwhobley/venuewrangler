import { deliverPush } from "./push-delivery.ts";
import { dbDown, jsonReply, testClient, withFetch } from "./test-http.ts";

const VENUE = "11111111-1111-4111-8111-111111111111";
const USER = "22222222-2222-4222-8222-222222222222";
const push = () =>
  deliverPush(testClient(), {
    venueId: VENUE,
    organizationId: "o",
    audience: "user",
    targetUserIds: [USER],
    kind: "k",
    title: "t",
    body: "b",
  });
const members = [{ user_id: USER, venue_id: VENUE, role: "staff" }];

function equal(actual: unknown, expected: unknown) {
  const a = JSON.stringify(actual);
  const e = JSON.stringify(expected);
  if (a !== e) throw new Error(`expected ${e}, got ${a}`);
}

Deno.test("a failed push token lookup is a failure, not an empty device list", async () => {
  await withFetch(
    (call) => call.url.pathname.endsWith("push_tokens") ? dbDown() : jsonReply(members),
    async () => {
      const result = await push();
      equal([result.failed, result.reason], [true, "Could not look up push tokens"]);
    },
  );
});

Deno.test("a failed membership lookup is a failure too", async () => {
  await withFetch(() => dbDown(), async () => {
    const result = await push();
    equal([result.failed, result.reason], [true, "Could not verify recipient membership"]);
  });
});

Deno.test("no registered devices is not a failure", async () => {
  await withFetch(
    (call) => jsonReply(call.url.pathname.endsWith("push_tokens") ? [] : members),
    async () => {
      const result = await push();
      equal([result.failed, result.reason], [undefined, "No active push tokens found"]);
    },
  );
});
