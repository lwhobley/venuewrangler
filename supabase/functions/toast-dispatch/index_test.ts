import { handleRequest, type ToastDispatchDeps } from "./index.ts";

const CONNECTION = "11111111-1111-4111-8111-111111111111";
const SECRET = "s".repeat(64);
const LEASE = "2026-12-23T18:10:00+00:00";

function equal(actual: unknown, expected: unknown, label: string) {
  if (JSON.stringify(actual) !== JSON.stringify(expected)) {
    throw new Error(`${label}: expected ${JSON.stringify(expected)}, got ${JSON.stringify(actual)}`);
  }
}

function fixture(opts: { claim?: { data?: unknown; error?: { code: string } | null }; syncFails?: boolean; key?: string } = {}) {
  const rpcs: unknown[] = [];
  const syncs: unknown[] = [];
  const work: Promise<void>[] = [];
  const deps = {
    env: (name: string) => name === "PAYROLL_TOKEN_ENCRYPTION_KEY" ? opts.key ?? "key" : undefined,
    createServiceClient: () => ({
      rpc: (fn: string, params: unknown) => {
        rpcs.push([fn, params]);
        return Promise.resolve({
          data: opts.claim?.data ?? [{ connection_id: CONNECTION, lease_until: LEASE }],
          error: opts.claim?.error ?? null,
        });
      },
    }),
    syncToastConnection: (_admin: unknown, id: string, o: unknown) => {
      syncs.push([id, o]);
      return opts.syncFails
        ? Promise.reject(new Error("boom"))
        : Promise.resolve({ status: "succeeded", employees: 1, unmatched: 0, timeEntries: 1, errorCode: null });
    },
    waitUntil: (p: Promise<void>) => work.push(p),
  } as unknown as ToastDispatchDeps;
  const call = async (body: unknown = { connection_id: CONNECTION }, secret: string | null = SECRET, method = "POST") => {
    const res = await handleRequest(
      new Request("https://functions.test/toast-dispatch", {
        method,
        headers: secret === null ? {} : { "x-dispatch-secret": secret },
        body: method === "POST" ? JSON.stringify(body) : undefined,
      }),
      deps,
    );
    await Promise.all(work);
    return [res.status, await res.json()];
  };
  return { call, rpcs, syncs };
}

Deno.test("toast-dispatch claims the connection with the secret it was sent and syncs it under that lease", async () => {
  const f = fixture();
  equal(await f.call(), [202, { ok: true }], "accepted");
  equal(f.rpcs, [["claim_scheduled_toast_sync", { p_connection_id: CONNECTION, p_secret: SECRET }]], "claim");
  equal(f.syncs, [[CONNECTION, { encryptionKey: "key", leaseUntil: LEASE }]], "sync");
});

Deno.test("toast-dispatch syncs nothing without the right secret", async () => {
  for (const secret of [null, "", "short"]) {
    const f = fixture();
    equal(await f.call(undefined, secret), [401, { error: "unauthorized" }], `secret ${secret}`);
    equal(f.rpcs.length, 0, "the database is not asked");
  }
  const wrong = fixture({ claim: { data: null, error: { code: "42501" } } });
  equal(await wrong.call(), [401, { error: "unauthorized" }], "refused by the database");
  equal(wrong.syncs.length, 0, "no sync");
});

Deno.test("toast-dispatch does nothing when the connection is not due", async () => {
  const f = fixture({ claim: { data: [] } });
  equal(await f.call(), [200, { ok: true, skipped: true }], "skipped");
  equal(f.syncs.length, 0, "no sync");
});

Deno.test("toast-dispatch reports bad requests and failures", async () => {
  equal((await fixture().call({ connection_id: "x" }))[0], 400, "bad id");
  equal((await fixture().call(null))[0], 400, "no body");
  equal((await fixture().call(undefined, SECRET, "GET"))[0], 405, "method");
  equal((await fixture({ key: "" }).call())[0], 500, "not configured");
  equal(await fixture({ claim: { data: null, error: { code: "57014" } } }).call(), [500, { error: "claim_failed" }], "database down");
  equal((await fixture({ syncFails: true }).call())[0], 202, "a failing sync does not crash the worker");
});
