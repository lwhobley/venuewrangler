export class RequestTooLargeError extends Error {}

// Reads a text body without ever buffering more than `maxBytes`: rejects early on a declared
// Content-Length, and also counts streamed bytes so a missing/lying header (chunked transfer)
// cannot bypass the cap.
export async function readBoundedText(req: Request, maxBytes: number): Promise<string> {
  const declared = req.headers.get("Content-Length");
  if (declared !== null) {
    const length = Number(declared);
    if (!Number.isFinite(length) || length < 0) throw new SyntaxError("bad content-length");
    if (length > maxBytes) throw new RequestTooLargeError();
  }
  if (!req.body) throw new SyntaxError("empty body");
  const reader = req.body.getReader();
  // Decoded as it arrives, so the raw body is never held as well as its text.
  const decoder = new TextDecoder();
  let text = "";
  let total = 0;
  while (true) {
    const { done, value } = await reader.read();
    if (done) break;
    total += value.byteLength;
    if (total > maxBytes) {
      await reader.cancel().catch(() => undefined);
      throw new RequestTooLargeError();
    }
    text += decoder.decode(value, { stream: true });
  }
  return text + decoder.decode();
}

export async function readBoundedJson(req: Request, maxBytes: number): Promise<unknown> {
  return JSON.parse(await readBoundedText(req, maxBytes));
}
