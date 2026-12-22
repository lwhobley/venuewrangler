import { handleInvite, type InviteDeps } from "./index.ts";

function fixture(
  options: {
    forbidden?: boolean;
    rpcError?: { code: string; message: string };
    emailFailure?: boolean;
    missingConfig?: boolean;
    limited?: boolean;
  } = {},
) {
  const sent: Record<string, unknown>[] = [];
  const keys: (string | null)[] = [];
  let prepared = 0;
  const deps: InviteDeps = {
    userClient: () =>
      ({
        auth: {
          getUser: () =>
            Promise.resolve({ data: { user: { id: "caller" } }, error: null }),
        },
        rpc: () => {
          prepared++;
          return Promise.resolve(
            options.rpcError ? { data: null, error: options.rpcError } : options.forbidden ? { data: null, error: { code: "42501" } } : {
              data: { id: "invite-id", email: "stored@example.test" },
              error: null,
            },
          );
        },
      }) as unknown as ReturnType<InviteDeps["userClient"]>,
    serviceClient: () => ({}) as ReturnType<InviteDeps["serviceClient"]>,
    rateLimit: () =>
      Promise.resolve(
        options.limited ? new Response(null, { status: 429 }) : null,
      ),
    env: (name) =>
      options.missingConfig ? undefined : ({
        RESEND_API_KEY: "fixture",
        EMAIL_FROM: "team@example.test",
        INVITE_APP_URL: "https://app.example.test/#/sign-up?join=1",
      } as Record<string, string>)[name],
    send: (_url, init) => {
      sent.push(JSON.parse(String(init?.body)));
      keys.push(new Headers(init?.headers).get("Idempotency-Key"));
      return Promise.resolve(
        new Response(null, { status: options.emailFailure ? 502 : 200 }),
      );
    },
  };
  const request = (body: Record<string, unknown> = {}) =>
    new Request("https://functions.test/invite-member", {
      method: "POST",
      headers: {
        Authorization: "Bearer fixture",
        "Content-Type": "application/json",
      },
      body: JSON.stringify({
        venue_id: "e3000000-0000-0000-0000-000000000001",
        email: "input@example.test",
        role: "staff",
        ...body,
      }),
    });
  return { deps, sent, keys, request, prepared: () => prepared };
}
function equal(actual: unknown, expected: unknown) {
  if (JSON.stringify(actual) !== JSON.stringify(expected)) {
    throw new Error(
      `Expected ${JSON.stringify(expected)}, got ${JSON.stringify(actual)}`,
    );
  }
}

Deno.test("invite refuses unauthenticated requests before preparing or sending", async () => {
  const f = fixture();
  equal(
    (await handleInvite(
      new Request("https://functions.test", { method: "POST" }),
      f.deps,
    )).status,
    401,
  );
  equal(f.prepared(), 0);
  equal(f.sent.length, 0);
});
Deno.test("invite cannot bypass the venue authorization RPC", async () => {
  const f = fixture({ forbidden: true });
  equal((await handleInvite(f.request(), f.deps)).status, 403);
  equal(f.sent.length, 0);
});
Deno.test("invite rejects elevated roles and malformed recipients", async () => {
  const f = fixture();
  equal(
    (await handleInvite(f.request({ role: "organization_owner" }), f.deps))
      .status,
    400,
  );
  equal(
    (await handleInvite(f.request({ email: "broken" }), f.deps)).status,
    400,
  );
  equal(f.prepared(), 0);
  equal(f.sent.length, 0);
});
Deno.test("invite limits sends before preparing an invitation", async () => {
  const f = fixture({ limited: true });
  equal((await handleInvite(f.request(), f.deps)).status, 429);
  equal(f.prepared(), 0);
});
Deno.test("invite reports missing configuration and delivery failures", async () => {
  const missing = fixture({ missingConfig: true });
  equal((await handleInvite(missing.request(), missing.deps)).status, 503);
  const failed = fixture({ emailFailure: true });
  equal((await handleInvite(failed.request(), failed.deps)).status, 502);
});
Deno.test("invite sends only to the stored authorized recipient", async () => {
  const f = fixture();
  equal((await handleInvite(f.request(), f.deps)).status, 200);
  equal(f.sent[0].to, ["stored@example.test"]);
});
// The RPC returns the same pending invite for a repeat invite, and the email provider replays
// its stored response for a repeated idempotency key without sending anything.
Deno.test("a repeated request shares an email idempotency key but a later re-invite does not", async () => {
  const f = fixture();
  const realNow = Date.now;
  try {
    for (const now of [6_000_000, 6_001_000, 6_060_000]) {
      Date.now = () => now;
      equal((await handleInvite(f.request(), f.deps)).status, 200);
    }
  } finally {
    Date.now = realNow;
  }
  equal(f.keys[1], f.keys[0]);
  equal(f.keys[2] === f.keys[0], false);
});
Deno.test("invite rejects null and non-object JSON bodies with 400", async () => {
  const f = fixture();
  for (const raw of ["null", "[]", "42", '"text"']) {
    const response = await handleInvite(
      new Request("https://functions.test/invite-member", {
        method: "POST",
        headers: {
          Authorization: "Bearer fixture",
          "Content-Type": "application/json",
        },
        body: raw,
      }),
      f.deps,
    );
    equal(response.status, 400);
    equal(await response.json(), { error: "invalid_invite" });
  }
  equal(f.prepared(), 0);
  equal(f.sent.length, 0);
});
Deno.test("invite rejects a venue_id that is not a UUID before the RPC", async () => {
  const f = fixture();
  for (
    const venueId of [
      "not-a-uuid",
      "------------------------------------",
      "e3000000-0000-0000-0000-00000000000g",
      42,
    ]
  ) {
    const response = await handleInvite(
      f.request({ venue_id: venueId }),
      f.deps,
    );
    equal(response.status, 400);
    equal(await response.json(), { error: "invalid_invite" });
  }
  equal(f.prepared(), 0);
  equal(f.sent.length, 0);
});

// Codes and texts as Postgres, PostgREST and supabase-js report them.
Deno.test("invite tells a two-factor step-up, a refusal and a database problem apart", async () => {
  for (
    const [code, message, status, error] of [
      ["42501", "mfa_required", 403, "mfa_required"],
      ["42501", "Only managers may invite staff", 403, "invite_not_allowed"],
      ["22023", "Invalid invite email or role", 400, "invite_not_allowed"],
      ["23505", "duplicate key value", 400, "invite_not_allowed"],
      ["P0001", "raised by a trigger", 400, "invite_not_allowed"],
      ["57014", "canceling statement due to statement timeout", 503, "temporarily_unavailable"],
      ["PGRST002", "Could not query the database for the schema cache", 503, "temporarily_unavailable"],
      ["", "TypeError: fetch failed", 503, "temporarily_unavailable"],
    ] as const
  ) {
    const f = fixture({ rpcError: { code, message } });
    const response = await handleInvite(f.request(), f.deps);
    equal([response.status, await response.json()], [status, { error }]);
    equal(f.sent.length, 0);
  }
});
