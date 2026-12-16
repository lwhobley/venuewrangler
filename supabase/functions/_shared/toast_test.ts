import {
  isToastRestaurantGuid,
  normalizeToastHostname,
  ToastClient,
  ToastError,
} from "./toast.ts";

function equal(actual: unknown, expected: unknown, message: string) {
  if (JSON.stringify(actual) !== JSON.stringify(expected)) {
    throw new Error(`${message}: expected ${JSON.stringify(expected)}, got ${JSON.stringify(actual)}`);
  }
}

const GUID = "a1b2c3d4-0000-4000-8000-000000000001";

Deno.test("normalizeToastHostname accepts only toasttab.com hosts", () => {
  equal(normalizeToastHostname("ws-api.toasttab.com"), "ws-api.toasttab.com", "bare host");
  equal(normalizeToastHostname("https://WS-API.toasttab.com/"), "ws-api.toasttab.com", "scheme, case, slash");
  equal(normalizeToastHostname("ws-sandbox-api.eng.toasttab.com"), "ws-sandbox-api.eng.toasttab.com", "subdomains");
  for (
    const bad of [
      "toasttab.com",
      "evil.com",
      "ws-api.toasttab.com.evil.com",
      "eviltoasttab.com",
      "ws-api.toasttab.com:8443",
      "ws-api.toasttab.com/path",
      "http://ws-api.toasttab.com",
      "user@ws-api.toasttab.com",
      "127.0.0.1",
      "",
      42,
      null,
    ]
  ) {
    equal(normalizeToastHostname(bad), null, `rejects ${String(bad)}`);
  }
});

Deno.test("isToastRestaurantGuid", () => {
  equal(isToastRestaurantGuid(GUID), true, "guid");
  equal(isToastRestaurantGuid("not-a-guid"), false, "garbage");
});

function client(fetchFn: typeof fetch) {
  return new ToastClient({
    hostname: "ws-api.toasttab.com",
    clientId: "id",
    clientSecret: "secret",
    userAccessType: "TOAST_MACHINE_CLIENT",
    restaurantGuid: GUID,
    fetchFn,
  });
}

Deno.test("ToastClient refuses a host that was not normalized", () => {
  let threw = false;
  try {
    new ToastClient({
      hostname: "evil.com",
      clientId: "id",
      clientSecret: "s",
      userAccessType: "TOAST_MACHINE_CLIENT",
      restaurantGuid: GUID,
    });
  } catch (error) {
    threw = error instanceof ToastError;
  }
  equal(threw, true, "constructor throws");
});

Deno.test("ToastClient.login sends the credentials and returns the token", async () => {
  let seen: { url: string; body: unknown } | null = null;
  const token = await client((input, init) => {
    seen = { url: String(input), body: JSON.parse(String(init?.body)) };
    return Promise.resolve(
      new Response(JSON.stringify({ token: { accessToken: "tok" } }), { status: 200 }),
    );
  }).login();
  equal(token, "tok", "token");
  equal(seen, {
    url: "https://ws-api.toasttab.com/authentication/v1/authentication/login",
    body: { clientId: "id", clientSecret: "secret", userAccessType: "TOAST_MACHINE_CLIENT" },
  }, "request");
});

Deno.test("ToastClient.login maps failures", async () => {
  for (const [status, code] of [[401, "invalid_credentials"], [403, "invalid_credentials"], [500, "upstream_error"]] as const) {
    let got = "";
    try {
      await client(() => Promise.resolve(new Response("{}", { status }))).login();
    } catch (error) {
      got = error instanceof ToastError ? error.code : "other";
    }
    equal(got, code, `status ${status}`);
  }
  let bad = "";
  try {
    await client(() => Promise.resolve(new Response("{}", { status: 200 }))).login();
  } catch (error) {
    bad = error instanceof ToastError ? error.code : "other";
  }
  equal(bad, "bad_response", "missing token");
});

Deno.test("ToastClient.checkRestaurant: 404 rejects, other failures are unverified", async () => {
  equal(
    await client(() => Promise.resolve(new Response("{}", { status: 200 }))).checkRestaurant("t"),
    "verified",
    "200",
  );
  equal(
    await client(() => Promise.resolve(new Response("{}", { status: 403 }))).checkRestaurant("t"),
    "unverified",
    "403",
  );
  let code = "";
  try {
    await client(() => Promise.resolve(new Response("{}", { status: 404 }))).checkRestaurant("t");
  } catch (error) {
    code = error instanceof ToastError ? error.code : "other";
  }
  equal(code, "restaurant_not_found", "404");
});
