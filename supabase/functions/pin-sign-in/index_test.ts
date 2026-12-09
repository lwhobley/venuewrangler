import type { SupabaseClient } from "@supabase/supabase-js";
import { handlePinSignIn, type PinSignInDeps } from "./index.ts";

function assertEquals(actual: unknown, expected: unknown): void {
  if (actual !== expected) {
    throw new Error(`Expected ${JSON.stringify(expected)}, got ${JSON.stringify(actual)}`);
  }
}

function fakeDeps(opts: {
  rateLimited?: boolean;
  verifyRow?: Record<string, unknown> | null;
  tokenHash?: string | null;
} = {}): PinSignInDeps {
  const client = {
    rpc: (_fn: string, _args: Record<string, unknown>) =>
      Promise.resolve({
        data: opts.verifyRow === undefined
          ? [{ outcome: "ok", user_id: "u1", email: "staff@example.com", retry_after_seconds: null }]
          : opts.verifyRow === null
          ? []
          : [opts.verifyRow],
        error: null,
      }),
    auth: {
      admin: {
        generateLink: () =>
          Promise.resolve({
            data: opts.tokenHash === null
              ? null
              : { properties: { hashed_token: opts.tokenHash ?? "tok-hash-123" } },
            error: opts.tokenHash === null ? { message: "boom" } : null,
          }),
      },
    },
  } as unknown as SupabaseClient;

  return {
    serviceClient: () => client,
    rateLimit: () =>
      Promise.resolve(
        opts.rateLimited
          ? new Response(JSON.stringify({ error: "rate_limited" }), { status: 429 })
          : null,
      ),
  };
}

function post(body: unknown): Request {
  return new Request("https://example.test/pin-sign-in", {
    method: "POST",
    headers: { "Content-Type": "application/json", "cf-connecting-ip": "203.0.113.9" },
    body: JSON.stringify(body),
  });
}

Deno.test("pin-sign-in rejects malformed payloads and non-4-digit PINs with 400", async () => {
  const deps = fakeDeps();
  for (const bad of [null, { email: "bad", pin: "1234" }, { email: "a@b.com", pin: "123" }, { email: "a@b.com", pin: "abcd" }]) {
    const res = await handlePinSignIn(post(bad), deps);
    assertEquals(res.status, 400);
  }
});

Deno.test("pin-sign-in enforces rate limiting before verification", async () => {
  const res = await handlePinSignIn(
    post({ email: "staff@example.com", pin: "4829" }),
    fakeDeps({ rateLimited: true }),
  );
  assertEquals(res.status, 429);
});

Deno.test("pin-sign-in returns 401 on wrong PIN or excluded owner", async () => {
  const res = await handlePinSignIn(
    post({ email: "owner@example.com", pin: "4829" }),
    fakeDeps({ verifyRow: { outcome: "invalid_credentials", user_id: null, email: null } }),
  );
  assertEquals(res.status, 401);
  assertEquals((await res.json()).error, "invalid_credentials");
});

Deno.test("pin-sign-in returns 429 pin_locked when account is locked", async () => {
  const res = await handlePinSignIn(
    post({ email: "staff@example.com", pin: "4829" }),
    fakeDeps({ verifyRow: { outcome: "locked", retry_after_seconds: 600 } }),
  );
  assertEquals(res.status, 429);
  const body = await res.json();
  assertEquals(body.error, "pin_locked");
  assertEquals(body.retry_after_seconds, 600);
});

Deno.test("pin-sign-in returns one-time token_hash on valid Email + PIN", async () => {
  const res = await handlePinSignIn(
    post({ email: "Staff@Example.com", pin: "4829" }),
    fakeDeps({ tokenHash: "one-time-token" }),
  );
  assertEquals(res.status, 200);
  const body = await res.json();
  assertEquals(body.token_hash, "one-time-token");
  assertEquals(body.email, "staff@example.com");
});
