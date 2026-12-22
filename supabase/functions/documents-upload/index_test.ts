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

function upload(bytes: Uint8Array<ArrayBuffer>, title = "Menu"): Request {
  let binary = "";
  for (const byte of bytes) binary += String.fromCharCode(byte);
  const body = new TextEncoder().encode(JSON.stringify({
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
