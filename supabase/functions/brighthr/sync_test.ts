import type { SupabaseClient } from "@supabase/supabase-js";
import { encryptToken } from "../_shared/crypto.ts";
import { syncConnection } from "./sync.ts";

const VENUE_ID = "11111111-1111-4111-8111-111111111111";
const CONNECTION_ID = "33333333-3333-4333-8333-333333333333";
const LEASE_UNTIL = "2026-12-03T12:10:00.000Z";
const ENC_KEY = btoa("0123456789abcdef0123456789abcdef");
const TOKEN_URL = "https://login.example/connect/token";
const API_BASE = "https://api.example";

function equal(actual: unknown, expected: unknown, label?: string) {
  const a = JSON.stringify(actual);
  const e = JSON.stringify(expected);
  if (a !== e) {
    throw new Error(`${label ? `${label}: ` : ""}expected ${e}, got ${a}`);
  }
}

interface RecordedCall {
  op: "delete" | "update" | "upsert" | "rpc";
  table?: string;
  fn?: string;
  values?: Record<string, unknown>;
  filters?: Array<[string, string, unknown]>;
  params?: Record<string, unknown>;
}

async function buildAdmin(opts: {
  deleteErrorOnTable?: string;
  pruneError?: { code?: string; message: string } | null;
  mappings?: Array<{
    external_employee_id: string;
    staff_id: string;
    external_reference_synced_at: string | null;
    data_synced_at: string | null;
  }>;
} = {}) {
  const encryptedSecret = await encryptToken("brighthr-secret", ENC_KEY, {
    venueId: VENUE_ID,
    provider: "brighthr",
  });
  const calls: RecordedCall[] = [];

  const admin = {
    rpc: (fn: string, params: Record<string, unknown>) => {
      calls.push({ op: "rpc", fn, params });
      if (fn === "prune_brighthr_sync_cache" && opts.pruneError) {
        return Promise.resolve({ data: null, error: opts.pruneError });
      }
      return Promise.resolve({ data: null, error: null });
    },
    from: (table: string) => ({
      select: () => {
        let paged = false;
        const rows = () => {
          if (table === "brighthr_employee_mappings" && !paged) {
            return opts.mappings ?? [
              {
                external_employee_id: "emp-1,weird)id",
                staff_id: "staff-1",
                external_reference_synced_at: "2026-12-01T00:00:00.000Z",
                data_synced_at: null,
              },
            ];
          }
          return [];
        };
        const builder = {
          eq: () => builder,
          lt: () => builder,
          order: () => builder,
          limit: () => builder,
          gt: () => {
            paged = true;
            return builder;
          },
          maybeSingle: () =>
            Promise.resolve({
              data: table === "brighthr_connections"
                ? {
                  id: CONNECTION_ID,
                  venue_id: VENUE_ID,
                  client_id: "client-1",
                  encrypted_client_secret: encryptedSecret,
                  venues: { timezone: "UTC" },
                }
                : null,
              error: null,
            }),
          then: (resolve: (v: { data: unknown[]; error: null }) => void) =>
            resolve({ data: rows(), error: null }),
        };
        return builder;
      },
      insert: () => ({
        select: () => ({
          single: () => Promise.resolve({ data: { id: "run-1" }, error: null }),
        }),
      }),
      upsert: () => {
        calls.push({ op: "upsert", table });
        return Promise.resolve({ error: null });
      },
      delete: () => {
        const filters: Array<[string, string, unknown]> = [];
        const record: RecordedCall = { op: "delete", table, filters };
        calls.push(record);
        const error = opts.deleteErrorOnTable === table
          ? { message: `delete failed on ${table}` }
          : null;
        const builder = {
          eq: (col: string, val: unknown) => {
            filters.push(["eq", col, val]);
            return builder;
          },
          lt: (col: string, val: unknown) => {
            filters.push(["lt", col, val]);
            return builder;
          },
          lte: (col: string, val: unknown) => {
            filters.push(["lte", col, val]);
            return builder;
          },
          gte: (col: string, val: unknown) => {
            filters.push(["gte", col, val]);
            return builder;
          },
          in: (col: string, val: unknown) => {
            filters.push(["in", col, val]);
            return builder;
          },
          then: (resolve: (v: { error: typeof error }) => void) => resolve({ error }),
        };
        return builder;
      },
      update: (values: Record<string, unknown>) => {
        const filters: Array<[string, string, unknown]> = [];
        const record: RecordedCall = { op: "update", table, values, filters };
        calls.push(record);
        const builder = {
          eq: (col: string, val: unknown) => {
            filters.push(["eq", col, val]);
            return builder;
          },
          then: (resolve: (v: { error: null }) => void) => resolve({ error: null }),
        };
        return builder;
      },
    }),
  };

  return { admin: admin as unknown as SupabaseClient, calls };
}

function fakeFetch(): typeof fetch {
  return ((input: string | URL | Request) => {
    const url = String(input);
    if (url === TOKEN_URL) {
      return Promise.resolve(
        new Response(
          JSON.stringify({ access_token: "tok", token_type: "Bearer", expires_in: 3600 }),
          { status: 200, headers: { "Content-Type": "application/json" } },
        ),
      );
    }
    if (url.includes("/employees")) {
      return Promise.resolve(
        new Response(
          JSON.stringify({
            items: [
              {
                id: "emp-1,weird)id",
                givenName: "Alex",
                familyName: "Smith",
                email: "alex@example.test",
                jobTitle: "Host",
                externalReference: "staff-1",
              },
            ],
            continuationToken: null,
          }),
          { status: 200, headers: { "Content-Type": "application/json" } },
        ),
      );
    }
    return Promise.resolve(
      new Response(JSON.stringify({ items: [], continuationToken: null }), {
        status: 200,
        headers: { "Content-Type": "application/json" },
      }),
    );
  }) as typeof fetch;
}

Deno.test("syncConnection prunes via lease-fenced SQL RPC and fences final connection update", async () => {
  const { admin, calls } = await buildAdmin();
  const fixedNow = Date.parse("2026-12-03T12:00:00.000Z");

  const result = await syncConnection(admin, CONNECTION_ID, "manual", {
    encryptionKey: ENC_KEY,
    leaseUntil: LEASE_UNTIL,
    now: () => fixedNow,
    clientOptions: {
      tokenUrl: TOKEN_URL,
      apiBase: API_BASE,
      fetchFn: fakeFetch(),
    },
  });

  equal(result.status, "succeeded", "status");
  equal(result.errorCode, null, "errorCode");

  const pruneEmpRpc = calls.find((c) => c.op === "rpc" && c.fn === "prune_brighthr_stale_employees");
  equal(
    pruneEmpRpc?.params,
    {
      p_connection_id: CONNECTION_ID,
      p_lease_until: LEASE_UNTIL,
      p_synced_at: "2026-12-03T12:00:00.000Z",
    },
    "prune_brighthr_stale_employees args",
  );

  const pruneRpc = calls.find((c) => c.op === "rpc" && c.fn === "prune_brighthr_sync_cache");
  equal(
    pruneRpc?.params,
    {
      p_connection_id: CONNECTION_ID,
      p_lease_until: LEASE_UNTIL,
      p_cutoff: "2026-09-04",
    },
    "prune_brighthr_sync_cache args",
  );

  const connUpdate = calls.find((c) => c.op === "update" && c.table === "brighthr_connections");
  equal(
    connUpdate?.filters,
    [
      ["eq", "id", CONNECTION_ID],
      ["eq", "sync_lease_until", LEASE_UNTIL],
    ],
    "final update fenced by sync_lease_until",
  );
  equal(connUpdate?.values?.sync_lease_until, null, "clears lease on finish");
});

Deno.test("syncConnection surfaces per-employee absence delete errors instead of reporting succeeded", async () => {
  const { admin } = await buildAdmin({ deleteErrorOnTable: "brighthr_absences" });
  const result = await syncConnection(admin, CONNECTION_ID, "manual", {
    encryptionKey: ENC_KEY,
    leaseUntil: LEASE_UNTIL,
    now: () => Date.parse("2026-12-03T12:00:00.000Z"),
    clientOptions: {
      tokenUrl: TOKEN_URL,
      apiBase: API_BASE,
      fetchFn: fakeFetch(),
    },
  });

  equal(result.status, "partial", "status");
  equal(result.errorCode, "employee_sync_failed", "errorCode");
});

Deno.test("syncConnection surfaces prune_brighthr_sync_cache lease loss (55000) as failed/lease_lost", async () => {
  const { admin } = await buildAdmin({
    pruneError: { code: "55000", message: "BrightHR sync lease lost" },
  });
  const result = await syncConnection(admin, CONNECTION_ID, "manual", {
    encryptionKey: ENC_KEY,
    leaseUntil: LEASE_UNTIL,
    now: () => Date.parse("2026-12-03T12:00:00.000Z"),
    clientOptions: {
      tokenUrl: TOKEN_URL,
      apiBase: API_BASE,
      fetchFn: fakeFetch(),
    },
  });

  equal(result.status, "failed", "status");
  equal(result.errorCode, "lease_lost", "errorCode");
});
