// Test helper: runs a handler against the real supabase-js client with the network replaced, so
// tests see the requests PostgREST, Storage and the providers would really get.
import { createClient, type SupabaseClient } from "@supabase/supabase-js";

export interface HttpCall {
  method: string;
  url: URL;
  headers: Headers;
  body: string;
}

export const DB = "https://db.test";

export const jsonReply = (body: unknown, status = 200): Response =>
  new Response(JSON.stringify(body), { status, headers: { "Content-Type": "application/json" } });

/** What PostgREST answers when Postgres itself is in trouble. */
export const dbDown = (): Response =>
  jsonReply({ code: "57014", message: "canceling statement due to statement timeout", details: null, hint: null }, 500);

/** Every call must be answered by `reply`; an unexpected one fails the test. */
export async function withFetch(
  reply: (call: HttpCall) => Response | undefined,
  run: (calls: HttpCall[]) => Promise<void>,
): Promise<void> {
  const calls: HttpCall[] = [];
  const realFetch = globalThis.fetch;
  globalThis.fetch = async (input, init) => {
    const request = new Request(input, init);
    const call = {
      method: request.method,
      url: new URL(request.url),
      headers: request.headers,
      body: await request.text(),
    };
    calls.push(call);
    const response = reply(call);
    if (!response) throw new Error(`unexpected request: ${call.method} ${call.url}`);
    return response;
  };
  try {
    await run(calls);
  } finally {
    globalThis.fetch = realFetch;
  }
}

export function testClient(): SupabaseClient {
  return createClient(DB, "test-key", { auth: { autoRefreshToken: false, persistSession: false } });
}

/** Sets environment variables for one test and restores them afterwards. */
export async function withEnv(values: Record<string, string>, run: () => Promise<void>): Promise<void> {
  const before = Object.keys(values).map((name) => [name, Deno.env.get(name)] as const);
  for (const [name, value] of Object.entries(values)) Deno.env.set(name, value);
  try {
    await run();
  } finally {
    for (const [name, value] of before) {
      if (value === undefined) Deno.env.delete(name);
      else Deno.env.set(name, value);
    }
  }
}
