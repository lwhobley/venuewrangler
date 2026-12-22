import { decodeDocumentBase64, DocumentValidationError, safeDocumentFileName } from "./document-bytes.ts";

Deno.test("non-Latin document names retain a supported extension", () => {
  const name = safeDocumentFileName("Меню.pdf");
  if (name !== "document.pdf") throw new Error(`Unexpected file name: ${name}`);
});

Deno.test("document object keys cannot contain doubled dots", () => {
  const name = safeDocumentFileName("report..final.pdf");
  if (name.includes("..") || !name.endsWith(".pdf")) {
    throw new Error(`Unsafe file name: ${name}`);
  }
});

function threw(b64: string): boolean {
  try {
    decodeDocumentBase64(b64);
    return false;
  } catch (error) {
    return error instanceof DocumentValidationError;
  }
}

Deno.test("decodeDocumentBase64 matches the input across slices and padding", () => {
  for (const length of [1, 2, 3, 24_575, 24_576, 24_577, 100_000]) {
    const bytes = Uint8Array.from({ length }, (_, i) => (i * 31) % 256);
    let binary = "";
    for (const byte of bytes) binary += String.fromCharCode(byte);
    const b64 = btoa(binary);
    // Line-wrapped base64 is accepted too.
    for (const input of [b64, b64.replace(/(.{76})/g, "$1\r\n")]) {
      const decoded = decodeDocumentBase64(input);
      if (decoded.length !== length || !decoded.every((byte, i) => byte === bytes[i])) {
        throw new Error(`wrong bytes for length ${length}`);
      }
    }
  }
  for (const bad of ["", "   ", "abc", "ab=c", "a===", "ab$="]) {
    if (!threw(bad)) throw new Error(`accepted ${JSON.stringify(bad)}`);
  }
});

// Mapping every character through Uint8Array.from() used about 300 MB of heap here, above what
// an Edge Function is allowed.
Deno.test("decoding the largest allowed document needs little memory beyond the file itself", () => {
  const b64 = btoa("x".repeat(30_720)).repeat(341);
  b64.charCodeAt(0); // Flatten the repeated string before measuring.
  const before = Deno.memoryUsage().heapUsed;
  const { length } = decodeDocumentBase64(b64);
  const usedMb = (Deno.memoryUsage().heapUsed - before) / 1024 / 1024;
  if (length !== 30_720 * 341) throw new Error(`wrong length ${length}`);
  if (usedMb > 60) throw new Error(`decoding used ${Math.round(usedMb)} MB of heap`);
});
