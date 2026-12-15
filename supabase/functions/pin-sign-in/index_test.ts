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

Deno.test("pin-sign-in answers an unexpected outcome like a wrong PIN (no enumeration)", async () => {
  const res = await handlePinSignIn(
    post({ email: "staff@example.com", pin: "4829" }),
    fakeDeps({ verifyRow: { outcome: "locked", retry_after_seconds: 600 } }),
  );
  assertEquals(res.status, 401);
  const body = await res.json();
  assertEquals(body.error, "invalid_credentials");
  assertEquals(body.retry_after_seconds, undefined);
});

Deno.test("pin-sign-in rate-limits requests with no client IP in a shared bucket", async () => {
  const keys: string[] = [];
  const deps = fakeDeps();
  deps.rateLimit = (_client, key) => {
    keys.push(key);
    return Promise.resolve(null);
  };
  const res = await handlePinSignIn(
    new Request("https://example.test/pin-sign-in", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ email: "staff@example.com", pin: "4829" }),
    }),
    deps,
  );
  assertEquals(res.status, 200);
  assertEquals(keys.filter((key) => key.startsWith("pin-signin:ip:")).length, 1);
  assertEquals(keys.filter((key) => key.startsWith("pin-signin:email:")).length, 1);
});

Deno.test("pin-sign-in ignores client-supplied X-Forwarded-For for the IP bucket", async () => {
  const keys: string[] = [];
  const deps = fakeDeps();
  deps.rateLimit = (_client, key) => {
    keys.push(key);
    return Promise.resolve(null);
  };
  const withoutPlatformIp = await handlePinSignIn(
    new Request("https://example.test/pin-sign-in", {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        "x-forwarded-for": "198.51.100.10, 203.0.113.1",
      },
      body: JSON.stringify({ email: "staff@example.com", pin: "4829" }),
    }),
    deps,
  );
  assertEquals(withoutPlatformIp.status, 200);
  const unknownIpKey = keys.find((key) => key.startsWith("pin-signin:ip:"));
  if (!unknownIpKey) throw new Error("missing ip rate-limit key");

  keys.length = 0;
  const withCfIp = await handlePinSignIn(
    new Request("https://example.test/pin-sign-in", {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        "cf-connecting-ip": "203.0.113.9",
        "x-forwarded-for": "198.51.100.10",
      },
      body: JSON.stringify({ email: "staff@example.com", pin: "4829" }),
    }),
    deps,
  );
  assertEquals(withCfIp.status, 200);
  const cfIpKey = keys.find((key) => key.startsWith("pin-signin:ip:"));
  if (!cfIpKey) throw new Error("missing cf ip rate-limit key");
  if (cfIpKey === unknownIpKey) {
    throw new Error("cf-connecting-ip should not share the unknown/XFF bucket");
  }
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
  assertEquals(res.headers.get("Cache-Control"), "no-store");
});
