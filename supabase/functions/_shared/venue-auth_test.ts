import { dbDown, jsonReply, testClient, withFetch } from "./test-http.ts";
import {
  getCallerVenueRoles,
  isCurrentVenueManager,
  VenueLookupError,
  venueLookupUnavailable,
} from "./venue-auth.ts";

const VENUE = "11111111-1111-4111-8111-111111111111";
const USER = "22222222-2222-4222-8222-222222222222";

function equal(actual: unknown, expected: unknown) {
  const a = JSON.stringify(actual);
  const e = JSON.stringify(expected);
  if (a !== e) throw new Error(`expected ${e}, got ${a}`);
}

for (const [name, lookup] of [["getCallerVenueRoles", getCallerVenueRoles], ["isCurrentVenueManager", isCurrentVenueManager]] as const) {
  for (const failing of ["venues", "memberships"]) {
    Deno.test(`${name} throws when the ${failing} query fails instead of denying access`, async () => {
      await withFetch(
        (call) => call.url.pathname.endsWith(failing) ? dbDown() : jsonReply([{ organization_id: "o" }]),
        async () => {
          let thrown: unknown;
          await lookup(testClient(), USER, VENUE).catch((error) => thrown = error);
          if (!(thrown instanceof VenueLookupError)) throw new Error(`expected VenueLookupError, got ${thrown}`);
        },
      );
    });
  }
}

Deno.test("a caller with no membership is still a plain refusal", async () => {
  await withFetch(
    (call) => jsonReply(call.url.pathname.endsWith("venues") ? [{ organization_id: "o" }] : []),
    async () => {
      equal(await getCallerVenueRoles(testClient(), USER, VENUE), null);
      equal(await isCurrentVenueManager(testClient(), USER, VENUE), false);
    },
  );
});

Deno.test("venueLookupUnavailable answers 503 for a failed lookup and rethrows anything else", async () => {
  const response = venueLookupUnavailable(new VenueLookupError("down"));
  equal([response.status, await response.json()], [503, { error: "temporarily_unavailable" }]);
  const other = new Error("bug");
  try {
    venueLookupUnavailable(other);
  } catch (error) {
    if (error === other) return;
  }
  throw new Error("an unrelated error was swallowed");
});
