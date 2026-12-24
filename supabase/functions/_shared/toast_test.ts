import {
  parseToastBusinessDate,
  parseToastEmployee,
  parseToastTimeEntry,
  parseToastTimestamp,
  toToastDate,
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

Deno.test("Toast timestamps and business dates", () => {
  equal(parseToastTimestamp("2026-12-10T17:01:46.098+0000"), "2026-12-10T17:01:46.098Z", "+0000");
  equal(parseToastTimestamp("2026-12-10T12:01:46.098-05:00"), "2026-12-10T17:01:46.098Z", "-05:00");
  equal(parseToastTimestamp("nope"), null, "garbage");
  equal(parseToastTimestamp(null), null, "null");
  equal(toToastDate(new Date("2026-12-10T17:01:46.098Z")), "2026-12-10T17:01:46.098+0000", "format");
  equal(parseToastBusinessDate("20261210"), "2026-12-10", "business date");
  equal(parseToastBusinessDate("20261340"), null, "invalid date");
  equal(parseToastBusinessDate("2026-12-10"), null, "wrong format");
});

Deno.test("parseToastEmployee keeps names and email only", () => {
  const employee = parseToastEmployee({
    guid: "e1",
    firstName: " Ada ",
    lastName: "Lovelace",
    chosenName: null,
    email: "Ada@Example.COM",
    phoneNumber: "555-0100",
    wageOverrides: [{ wage: 99 }],
    deleted: false,
  });
  equal(employee, {
    guid: "e1",
    firstName: "Ada",
    lastName: "Lovelace",
    chosenName: null,
    email: "ada@example.com",
    deleted: false,
  }, "employee");
});

Deno.test("parseToastTimeEntry keeps hours, wage, tips, gratuity and sales, and nothing else", () => {
  const entry = parseToastTimeEntry({
    guid: "t1",
    employeeReference: { guid: "e1" },
    businessDate: "20261210",
    inDate: "2026-12-10T17:00:00.000+0000",
    outDate: "2026-12-10T21:00:00.000+0000",
    regularHours: 4,
    overtimeHours: 0.5,
    hourlyWage: 15.504,
    declaredCashTips: 20,
    nonCashTips: 31.256,
    cashGratuityServiceCharges: 5,
    nonCashGratuityServiceCharges: 12.5,
    tipsWithheld: 2,
    cashSales: 100,
    nonCashSales: 250.999,
    autoClockedOut: true,
    phoneNumber: "555-0100",
    jobReference: { guid: "job" },
    breaks: [
      { inDate: "2026-12-10T19:00:00.000+0000", outDate: "2026-12-10T19:30:00.000+0000" },
      { inDate: "2026-12-10T20:00:00.000+0000", outDate: null },
    ],
    deleted: false,
  });
  equal(entry, {
    guid: "t1",
    employeeGuid: "e1",
    businessDate: "2026-12-10",
    clockInAt: "2026-12-10T17:00:00.000Z",
    clockOutAt: "2026-12-10T21:00:00.000Z",
    regularHours: 4,
    overtimeHours: 0.5,
    breakMinutes: 30,
    autoClockedOut: true,
    hourlyWage: 15.5,
    cashSales: 100,
    nonCashSales: 251,
    nonCashTips: 31.26,
    declaredCashTips: 20,
    cashGratuity: 5,
    nonCashGratuity: 12.5,
    tipsWithheld: 2,
  }, "entry");
  equal(JSON.stringify(entry).includes("555-0100"), false, "unrelated fields are never read");
});

Deno.test("parseToastTimeEntry: a missing wage is null and bad money counts as zero", () => {
  const entry = parseToastTimeEntry({
    guid: "t6",
    employeeReference: { guid: "e1" },
    businessDate: "20261210",
    inDate: "2026-12-10T17:00:00.000+0000",
    outDate: null,
    hourlyWage: null,
    nonCashTips: -5,
    declaredCashTips: "20",
    cashSales: NaN,
  });
  equal(entry?.hourlyWage, null, "no wage");
  equal(
    [entry?.nonCashTips, entry?.declaredCashTips, entry?.cashSales, entry?.tipsWithheld],
    [0, 0, 0, 0],
    "negative, non-numeric and missing amounts are zero",
  );
});

Deno.test("parseToastTimeEntry: open, deleted and malformed entries", () => {
  const open = parseToastTimeEntry({
    guid: "t2",
    employeeReference: { guid: "e1" },
    businessDate: "20261210",
    inDate: "2026-12-10T17:00:00.000+0000",
    outDate: null,
  });
  equal(open?.clockOutAt, null, "open entry has no clock out");
  equal(parseToastTimeEntry({ guid: "t3", deleted: true }), null, "deleted entry is skipped");
  for (const bad of [{ guid: "t4" }, { guid: "t5", employeeReference: { guid: "e" }, businessDate: "x", inDate: "y" }]) {
    let code = "";
    try {
      parseToastTimeEntry(bad);
    } catch (error) {
      code = error instanceof ToastError ? error.code : "other";
    }
    equal(code, "bad_response", "malformed entry fails the snapshot");
  }
});

Deno.test("ToastClient lists employees and time entries with the restaurant header", async () => {
  const seen: Array<{ url: string; header: string | null }> = [];
  const c = client((input, init) => {
    const url = String(input);
    seen.push({ url, header: new Headers(init?.headers).get("Toast-Restaurant-External-ID") });
    if (url.includes("/authentication/")) {
      return Promise.resolve(new Response(JSON.stringify({ token: { accessToken: "tok" } }), { status: 200 }));
    }
    if (url.includes("/labor/v1/employees")) {
      return Promise.resolve(new Response(JSON.stringify([{ guid: "e1", deleted: false }]), { status: 200 }));
    }
    // Like Toast: deleted entries are returned only when they are asked for.
    const archived = new URL(url).searchParams.get("includeArchived") === "true";
    return Promise.resolve(new Response(JSON.stringify([
      { guid: "t1", employeeReference: { guid: "e1" }, businessDate: "20261210", inDate: "2026-12-10T17:00:00.000+0000", outDate: null },
      ...(archived ? [{ guid: "t2", deleted: true }] : []),
    ]), { status: 200 }));
  });
  equal((await c.listEmployees()).length, 1, "employees");
  const deleted = new Set<string>();
  const entries = await c.listTimeEntries(new Date("2026-11-17T00:00:00Z"), new Date("2026-12-17T00:00:00Z"), deleted);
  equal([...deleted], ["t2"], "only explicit deletions are reported");
  equal(entries.length, 1, "deleted entry dropped");
  const dataCalls = seen.filter((x) => !x.url.includes("/authentication/"));
  equal(dataCalls.every((x) => x.header === GUID), true, "restaurant header on every data call");
  equal(dataCalls[1].url.includes("startDate=2026-11-17T00%3A00%3A00.000%2B0000"), true, "window start");
  equal(seen.filter((x) => x.url.includes("/authentication/")).length, 1, "logged in once");
});

Deno.test("ToastClient duplicate guids fail the snapshot", async () => {
  let code = "";
  try {
    await client((input) =>
      Promise.resolve(new Response(
        JSON.stringify(String(input).includes("/authentication/") ? { token: { accessToken: "t" } } : [{ guid: "e1" }, { guid: "e1" }]),
        { status: 200 },
      ))
    ).listEmployees();
  } catch (error) {
    code = error instanceof ToastError ? error.code : "other";
  }
  equal(code, "bad_response", "duplicate guid");
});

Deno.test("ToastClient looks up one entry, archived or not, and employees by id", async () => {
  const urls: string[] = [];
  let entry: unknown = { guid: "t9", deleted: true };
  const c = client((input) => {
    const url = String(input);
    urls.push(url);
    if (url.includes("/authentication/")) {
      return Promise.resolve(new Response(JSON.stringify({ token: { accessToken: "tok" } }), { status: 200 }));
    }
    return Promise.resolve(new Response(JSON.stringify(url.includes("/employees") ? [{ guid: "e1" }] : entry), { status: 200 }));
  });
  equal(await c.getTimeEntry("t9"), null, "deleted");
  equal(new URL(urls[1]).pathname + new URL(urls[1]).search, "/labor/v1/timeEntries/t9?includeArchived=true", "entry url");
  entry = { guid: "other", deleted: true };
  let code = "";
  await c.getTimeEntry("t9").catch((e) => code = e.code);
  equal(code, "bad_response", "an answer about another entry is not taken as a deletion");
  await c.listEmployees(["e1", "e2"]);
  equal(new URL(urls.at(-1)!).searchParams.getAll("employeeIds"), ["e1", "e2"], "one parameter per employee");
});
