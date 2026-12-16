// Ported from packages/api/src/modules/documents/document-malware-scanner.service.ts. Fails
// closed exactly like legacy: if CLAMAV_HOST isn't configured, a document upload is refused
// outright (503) rather than silently skipping the scan.
//
// Uses Deno.connect (raw TCP) to speak clamd's own INSTREAM protocol directly — Supabase's
// Edge Runtime supports raw TCP sockets (it's the same mechanism official docs use for a
// direct, driver-less Postgres connection from a function), but this has NOT been exercised
// against a real clamd instance in this environment (none is reachable here). The protocol
// itself (zINSTREAM + 4-byte-BE-length-prefixed chunks + a zero-length terminator chunk) is
// clamd's standard wire format, unchanged from the Node implementation this was ported from.
//
// Transport gate. This module does not implement TLS. The scanner must be reached over a link
// that is already encrypted, e.g. a private network or a TLS-terminating tunnel sidecar.
//   CLAMAV_HOST            scanner host (required; unset means uploads are refused)
//   CLAMAV_PORT            optional, default 3310
//   CLAMAV_TIMEOUT_MS      optional, default 10000
//   CLAMAV_TLS             must be "true" to assert the link above is encrypted. Any other value
//                          makes the TCP path refuse every scan (fail closed).
//   CLAMAV_ALLOW_PLAINTEXT "true" overrides the CLAMAV_TLS gate. Local development only. Never
//                          set it in a hosted environment.

const DEFAULT_CLAMAV_PORT = 3310;
const DEFAULT_CLAMAV_TIMEOUT_MS = 10_000;
const CLAMAV_CHUNK_BYTES = 64 * 1024;
const MAX_CLAMAV_RESPONSE_BYTES = 4096;
// One scan, connect to verdict, may take at most this many multiples of the per-operation
// timeout. Without it, a scanner that accepts each write just inside the timeout could keep a
// large upload open for chunks x timeout.
const CLAMAV_TOTAL_TIMEOUT_FACTOR = 3;

export class DocumentScanUnavailableError extends Error {}
export class DocumentScanRejectedError extends Error {}

export function assertCleanClamAvResponse(response: string): void {
  const normalized = response.replace(/\0/g, "").trim();
  if (/\bOK$/i.test(normalized)) return;
  if (/\bFOUND$/i.test(normalized)) {
    throw new DocumentScanRejectedError("Document was rejected by malware scanning.");
  }
  throw new DocumentScanUnavailableError("Document malware scanning did not return a valid result.");
}

function positiveInteger(raw: string | undefined, fallback: number): number {
  const value = Number.parseInt(raw ?? "", 10);
  return Number.isInteger(value) && value > 0 ? value : fallback;
}

async function writeAll(conn: Deno.Conn, bytes: Uint8Array): Promise<void> {
  let written = 0;
  while (written < bytes.length) {
    const n = await conn.write(bytes.subarray(written));
    if (n <= 0) {
      throw new DocumentScanUnavailableError("Document malware scanner closed the connection early.");
    }
    written += n;
  }
}

async function withTimeout<T>(promise: Promise<T>, timeoutMs: number, message: string): Promise<T> {
  let timerId: ReturnType<typeof setTimeout> | undefined;
  try {
    return await Promise.race([
      promise,
      new Promise<never>((_, reject) => {
        timerId = setTimeout(() => reject(new DocumentScanUnavailableError(message)), timeoutMs);
      }),
    ]);
  } finally {
    if (timerId !== undefined) clearTimeout(timerId);
  }
}

async function scanClamAvStream(host: string, port: number, timeoutMs: number, data: Uint8Array): Promise<string> {
  let timedOut = false;
  const connectPromise = Deno.connect({ hostname: host, port }).then((c) => {
    if (timedOut) {
      try {
        c.close();
      } catch {
        // already closed
      }
      throw new DocumentScanUnavailableError("Document malware scanning is temporarily unavailable.");
    }
    return c;
  });

  const deadline = Date.now() + timeoutMs * CLAMAV_TOTAL_TIMEOUT_FACTOR;
  // Each operation is bounded by the per-operation timeout and by what is left of the overall
  // scan budget.
  const budget = () => {
    const remaining = deadline - Date.now();
    if (remaining <= 0) {
      throw new DocumentScanUnavailableError("Document malware scanning timed out.");
    }
    return Math.min(timeoutMs, remaining);
  };

  let conn: Deno.Conn;
  try {
    conn = await withTimeout(
      connectPromise,
      timeoutMs,
      "Document malware scanning is temporarily unavailable.",
    );
  } catch (err) {
    timedOut = true;
    connectPromise.catch(() => {});
    throw err;
  }

  try {
    const encoder = new TextEncoder();
    // Each write is bounded too: a scanner that accepts the connection but stops reading
    // would otherwise block until the function's wall-clock limit. The finally below closes
    // the connection, which settles any write still pending after a timeout.
    const write = (bytes: Uint8Array) =>
      withTimeout(writeAll(conn, bytes), budget(), "Document malware scanning timed out.");
    await write(encoder.encode("zINSTREAM\0"));

    for (let offset = 0; offset < data.length; offset += CLAMAV_CHUNK_BYTES) {
      const chunk = data.subarray(offset, Math.min(offset + CLAMAV_CHUNK_BYTES, data.length));
      const length = new Uint8Array(4);
      new DataView(length.buffer).setUint32(0, chunk.length, false);
      await write(length);
      await write(chunk);
    }
    // Zero-length chunk terminates the stream, per clamd's INSTREAM protocol.
    await write(new Uint8Array(4));

    const responseChunks: Uint8Array[] = [];
    let responseBytes = 0;
    const buf = new Uint8Array(4096);

    const readLoop = (async () => {
      while (true) {
        const n = await withTimeout(
          conn.read(buf),
          budget(),
          "Document malware scanning timed out.",
        );
        if (n === null) break;
        responseBytes += n;
        if (responseBytes > MAX_CLAMAV_RESPONSE_BYTES) {
          throw new DocumentScanUnavailableError("Document malware scanning returned an unexpectedly large response.");
        }
        const slice = buf.subarray(0, n);
        responseChunks.push(slice.slice());
        if (slice.includes(0) || slice.includes(10)) break;
      }
    })();

    await readLoop;
    const total = responseChunks.reduce((acc, c) => acc + c.length, 0);
    const merged = new Uint8Array(total);
    let pos = 0;
    for (const c of responseChunks) {
      merged.set(c, pos);
      pos += c.length;
    }
    return new TextDecoder().decode(merged);
  } finally {
    try {
      conn.close();
    } catch {
      // already closed
    }
  }
}

/** Throws DocumentScanRejectedError if infected, DocumentScanUnavailableError if ClamAV can't be reached or isn't configured. */
export async function assertDocumentClean(data: Uint8Array): Promise<void> {
  const host = Deno.env.get("CLAMAV_HOST")?.trim();
  if (!host) {
    throw new DocumentScanUnavailableError("Document malware scanning is not configured.");
  }
  const tlsAsserted = Deno.env.get("CLAMAV_TLS")?.trim() === "true";
  const plaintextAllowed = Deno.env.get("CLAMAV_ALLOW_PLAINTEXT")?.trim() === "true";
  if (!tlsAsserted && !plaintextAllowed) {
    console.error("clamav: refusing plaintext scanner connection (CLAMAV_TLS is not true)");
    throw new DocumentScanUnavailableError("Document malware scanning is not configured for a secure connection.");
  }
  const port = positiveInteger(Deno.env.get("CLAMAV_PORT"), DEFAULT_CLAMAV_PORT);
  const timeoutMs = positiveInteger(Deno.env.get("CLAMAV_TIMEOUT_MS"), DEFAULT_CLAMAV_TIMEOUT_MS);
  const response = await scanClamAvStream(host, port, timeoutMs, data);
  assertCleanClamAvResponse(response);
}
