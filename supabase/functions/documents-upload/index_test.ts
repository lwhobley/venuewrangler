import { dbDown, jsonReply, withEnv, withFetch } from "../_shared/test-http.ts";
import { handleRequest } from "./index.ts";

// supabase-js starts a session-refresh timer per client, which the handler never needs to stop.
const noTimerChecks = { sanitizeOps: false, sanitizeResources: false };

const VENUE = "11111111-1111-4111-8111-111111111111";
const ENV = {
  SUPABASE_URL: "https://db.test",
  SUPABASE_ANON_KEY: "anon",
  SUPABASE_SERVICE_ROLE_KEY: "service",
  CLOUDMERSIVE_API_KEY: "scanner",
};

function upload(bytes: Uint8Array<ArrayBuffer>, title = "Menu", requestId?: string): Request {
  let binary = "";
  for (const byte of bytes) binary += String.fromCharCode(byte);
  const body = new TextEncoder().encode(JSON.stringify({
    request_id: requestId,
    venue_id: VENUE,
    title,
    file_name: "menu.pdf",
    mime_type: "application/pdf",
    category: "menu",
    data_base64: btoa(binary),
  }));
  // Small chunks, so multi-byte characters in the title are split between them.
  const stream = new ReadableStream({
    start(controller) {
      for (let i = 0; i < body.length; i += 7) controller.enqueue(body.subarray(i, i + 7));
      controller.close();
    },
  });
  return new Request("https://functions.test/documents-upload", {
    method: "POST",
    headers: { Authorization: "Bearer fixture", "Content-Type": "application/json" },
    body: stream,
  });
}

Deno.test("documents-upload stores the title and size it was sent", noTimerChecks, async () => {
  const bytes = new Uint8Array(5000).map((_, i) => i % 256);
  bytes.set(new TextEncoder().encode("%PDF-"));
  let row: Record<string, unknown> = {};
  let scannedBytes = 0;
  await withEnv(ENV, () =>
    withFetch((call) => {
      const path = call.url.pathname;
      if (call.url.hostname === "api.cloudmersive.com") {
        scannedBytes = call.body.length;
        return jsonReply({ CleanResult: true, FoundViruses: null });
      }
      if (path.endsWith("/user")) return jsonReply({ id: "22222222-2222-4222-8222-222222222222" });
      if (path.endsWith("/venues")) return jsonReply([{ organization_id: "org-1" }]);
      if (path.endsWith("/memberships")) return jsonReply([{ role: "venue_manager" }]);
      if (path.includes("/rpc/")) return jsonReply(true);
      if (path.includes("/storage/")) return jsonReply({ Id: "o", Key: "k" });
      if (path.endsWith("/documents")) {
        row = JSON.parse(call.body);
        return jsonReply({ id: "doc-1" }, 201);
      }
    }, async () => {
      const res = await handleRequest(upload(bytes, "Меню 🍸"));
      if (res.status !== 201) throw new Error(`upload failed: ${res.status} ${await res.text()}`);
    }));
  if (row.title !== "Меню 🍸" || row.size_bytes !== 5000) throw new Error(`wrong row: ${JSON.stringify(row)}`);
  if (scannedBytes < 5000) throw new Error("the scanner did not get the whole file");
});

Deno.test("documents-upload answers 503, not a role refusal, when the role lookup fails", noTimerChecks, async () => {
  await withEnv(ENV, () =>
    withFetch((call) => {
      if (call.url.pathname.endsWith("/user")) return jsonReply({ id: "22222222-2222-4222-8222-222222222222" });
      if (call.url.pathname.endsWith("/venues")) return dbDown();
    }, async () => {
      const res = await handleRequest(upload(new Uint8Array(10)));
      const { error } = await res.json();
      if (res.status !== 503 || error !== "temporarily_unavailable") throw new Error(`${res.status} ${error}`);
    }));
});

const REQUEST = "33333333-3333-4333-8333-333333333333";

/** Runs one upload; [saved] says whether each lookup of the request id finds the document. */
async function uploadWithId(saved: boolean[], requestId = REQUEST) {
  const bytes = new Uint8Array(200);
  bytes.set(new TextEncoder().encode("%PDF-"));
  const lookups: URLSearchParams[] = [];
  let scans = 0, stored = 0, removed = 0, row: Record<string, unknown> | null = null;
  let answer = { status: 0, body: {} as Record<string, unknown> };
  await withEnv(ENV, () =>
    withFetch((call) => {
      const path = call.url.pathname;
      if (call.url.hostname === "api.cloudmersive.com") {
        scans++;
        return jsonReply({ CleanResult: true, FoundViruses: null });
      }
      if (path.endsWith("/user")) return jsonReply({ id: "22222222-2222-4222-8222-222222222222" });
      if (path.endsWith("/venues")) return jsonReply([{ organization_id: "org-1" }]);
      if (path.endsWith("/memberships")) return jsonReply([{ role: "venue_manager" }]);
      if (path.includes("/rpc/")) return jsonReply(true);
      if (path.includes("/storage/")) {
        if (call.method === "DELETE") removed++;
        else stored++;
        return jsonReply(call.method === "DELETE" ? [] : { Id: "o", Key: "k" });
      }
      if (path.endsWith("/documents")) {
        if (call.method === "GET") {
          lookups.push(call.url.searchParams);
          return jsonReply(saved.shift() ? [{ id: REQUEST }] : []);
        }
        row = JSON.parse(call.body);
        return saved.length > 0
          ? jsonReply({ code: "23505", message: "duplicate key" }, 409)
          : jsonReply({ id: REQUEST }, 201);
      }
    }, async () => {
      const res = await handleRequest(upload(bytes, "Menu", requestId));
      answer = { status: res.status, body: await res.json() };
    }));
  return { answer, lookups, scans, stored, removed, row: row as Record<string, unknown> | null };
}

function check(ok: boolean, message: string, detail: unknown) {
  if (!ok) throw new Error(`${message}: ${JSON.stringify(detail)}`);
}

Deno.test("documents-upload saves the document under its request id", noTimerChecks, async () => {
  const r = await uploadWithId([false]);
  check(r.answer.status === 201 && r.row?.id === REQUEST, "wrong id", r);
});

Deno.test("documents-upload answers a retry with the saved document, for its uploader only", noTimerChecks, async () => {
  const r = await uploadWithId([true]);
  check(r.answer.status === 200 && r.answer.body.id === REQUEST, "not returned", r);
  check(r.scans === 0 && r.stored === 0 && r.row === null, "stored again", r);
  check(
    r.lookups[0].get("venue_id") === `eq.${VENUE}` &&
      r.lookups[0].get("uploaded_by") === "eq.22222222-2222-4222-8222-222222222222",
    "lookup is not limited to the caller",
    [...r.lookups[0]],
  );
});

Deno.test("documents-upload drops its copy when the first attempt finished meanwhile", noTimerChecks, async () => {
  const r = await uploadWithId([false, true]);
  check(r.answer.status === 200 && r.stored === 1 && r.removed === 1, "copy kept", r);
});

Deno.test("documents-upload refuses an id that belongs to someone else", noTimerChecks, async () => {
  const r = await uploadWithId([false, false]);
  check(r.answer.status === 500 && r.answer.body.id === undefined && r.removed === 1, "leaked", r);
});

Deno.test("documents-upload refuses a request id that is not a uuid", noTimerChecks, async () => {
  const r = await uploadWithId([], "x");
  check(r.answer.status === 400 && r.stored === 0, "accepted", r);
});
