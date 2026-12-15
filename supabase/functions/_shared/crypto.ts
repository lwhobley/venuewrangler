// AES-256-GCM encryption for OAuth tokens at rest (PAYROLL_TOKEN_ENCRYPTION_KEY, >=32 random
// bytes, base64-encoded — see supabase/.env.example) and HMAC-SHA256 signing for the OAuth
// `state` parameter carried through a provider's redirect, using Web Crypto (SubtleCrypto)
// since Deno's edge runtime has no Node `crypto` module.

// Uint8Array<ArrayBuffer>, not the default Uint8Array<ArrayBufferLike>: Web Crypto's
// BufferSource rejects the wider type (it admits SharedArrayBuffer) under current TypeScript.
function base64ToBytes(b64: string): Uint8Array<ArrayBuffer> {
  const binary = atob(b64);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
  return bytes;
}

function bytesToBase64(bytes: Uint8Array): string {
  let binary = "";
  for (const byte of bytes) binary += String.fromCharCode(byte);
  return btoa(binary);
}

// Used to look up an attestation_challenges row by its nonce without storing the nonce itself.
export async function sha256Hex(bytes: Uint8Array<ArrayBuffer>): Promise<string> {
  const digest = await crypto.subtle.digest("SHA-256", bytes);
  return Array.from(new Uint8Array(digest))
    .map((b) => b.toString(16).padStart(2, "0"))
    .join("");
}

function importAesKey(base64Key: string): Promise<CryptoKey> {
  return crypto.subtle.importKey("raw", base64ToBytes(base64Key), "AES-GCM", false, [
    "encrypt",
    "decrypt",
  ]);
}

function importHmacKey(base64Key: string): Promise<CryptoKey> {
  return crypto.subtle.importKey(
    "raw",
    base64ToBytes(base64Key),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign", "verify"],
  );
}

export type OAuthProvider = "square" | "quickbooks" | "gusto";

/** Providers whose credentials are stored with encryptToken (OAuth tokens or API secrets). */
export type CredentialProvider = OAuthProvider | "brighthr" | "toast";

/** What a stored token is bound to. Used as AES-GCM additional authenticated data. */
export interface TokenContext {
  venueId: string;
  provider: CredentialProvider;
}

const TOKEN_FORMAT_V1 = "v1";

function tokenAad(context: TokenContext): Uint8Array<ArrayBuffer> {
  return new TextEncoder().encode(`${context.venueId}:${context.provider}`);
}

// Output (current): "v1." + base64(iv) + "." + base64(ciphertext), with AES-GCM additional data
// `${venue_id}:${provider}`. Binding the ciphertext to its venue and provider means a database
// row copied to another venue/provider (or a token swapped between rows) fails authentication
// instead of decrypting. A fresh random IV every call, per AES-GCM's requirement that an
// (key, iv) pair never repeat.
export async function encryptToken(
  plaintext: string,
  base64Key: string,
  context: TokenContext,
): Promise<string> {
  const key = await importAesKey(base64Key);
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const ciphertext = await crypto.subtle.encrypt(
    { name: "AES-GCM", iv, additionalData: tokenAad(context) },
    key,
    new TextEncoder().encode(plaintext),
  );
  return `${TOKEN_FORMAT_V1}.${bytesToBase64(iv)}.${bytesToBase64(new Uint8Array(ciphertext))}`;
}

// Accepts both formats so rows written before versioning keep working:
//  - "v1.<iv>.<ct>": authenticated against `context` (required; throws without it).
//  - "<iv>.<ct>" (legacy, no AAD): `context` is ignored.
export async function decryptToken(
  encoded: string,
  base64Key: string,
  context?: TokenContext,
): Promise<string> {
  const parts = encoded.split(".");
  let ivB64: string;
  let ciphertextB64: string;
  let additionalData: Uint8Array<ArrayBuffer> | undefined;
  if (parts.length === 3 && parts[0] === TOKEN_FORMAT_V1) {
    if (!context) throw new Error("decryptToken: v1 ciphertext requires a venue/provider context");
    [, ivB64, ciphertextB64] = parts;
    additionalData = tokenAad(context);
  } else if (parts.length === 2) {
    [ivB64, ciphertextB64] = parts;
  } else {
    throw new Error("decryptToken: unrecognized ciphertext format");
  }
  const key = await importAesKey(base64Key);
  const params: AesGcmParams = { name: "AES-GCM", iv: base64ToBytes(ivB64) };
  if (additionalData) params.additionalData = additionalData;
  const plaintext = await crypto.subtle.decrypt(params, key, base64ToBytes(ciphertextB64));
  return new TextDecoder().decode(plaintext);
}

// `aud` names the one provider callback a state may be redeemed at, and `purpose` names the flow,
// so a state minted for one provider can never be replayed at another provider's callback even
// though they share OAUTH_STATE_SIGNING_KEY.
const OAUTH_STATE_PURPOSE = "payroll_connect";

export interface OAuthStatePayload {
  venue_id: string;
  user_id: string;
  aud: OAuthProvider;
  purpose: typeof OAUTH_STATE_PURPOSE;
  issued_at: number;
  /**
   * Random per-state value (uuid). The callback records it in
   * oauth_pending_connections.state_nonce (UNIQUE), which is what makes a state single-use.
   */
  nonce: string;
}

const NONCE_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

const STATE_TTL_MS = 10 * 60 * 1000; // 10 minutes — long enough for a provider's consent screen.

// Signed, not encrypted: venue_id/user_id aren't secret, but the signature stops a forged
// state value from redirecting a token exchange onto a venue the requester was never checked
// against in the first place.
// The key must be OAUTH_STATE_SIGNING_KEY, never PAYROLL_TOKEN_ENCRYPTION_KEY. Rotating it
// invalidates in-flight authorizations (users must restart the connect flow), which is accepted.
export async function signOAuthState(
  payload: { venue_id: string; user_id: string; aud: OAuthProvider },
  base64Key: string,
): Promise<string> {
  const fullPayload: OAuthStatePayload = {
    ...payload,
    purpose: OAUTH_STATE_PURPOSE,
    issued_at: Date.now(),
    nonce: crypto.randomUUID(),
  };
  const payloadB64 = bytesToBase64(new TextEncoder().encode(JSON.stringify(fullPayload)));
  const key = await importHmacKey(base64Key);
  const signature = await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(payloadB64));
  return `${payloadB64}.${bytesToBase64(new Uint8Array(signature))}`;
}

// `expectedAud` is the provider whose callback is verifying the state; a state minted for any
// other provider is rejected.
export async function verifyOAuthState(
  token: string,
  base64Key: string,
  expectedAud: OAuthProvider,
): Promise<OAuthStatePayload | null> {
  const parts = token.split(".");
  if (parts.length !== 2) return null;
  const [payloadB64, signatureB64] = parts;
  if (!payloadB64 || !signatureB64) return null;

  const key = await importHmacKey(base64Key);
  try {
    const valid = await crypto.subtle.verify(
      "HMAC",
      key,
      base64ToBytes(signatureB64),
      new TextEncoder().encode(payloadB64),
    );
    if (!valid) return null;

    const payload = JSON.parse(new TextDecoder().decode(base64ToBytes(payloadB64))) as OAuthStatePayload;
    if (!payload || typeof payload.issued_at !== "number" ||
      payload.issued_at > Date.now() ||
      Date.now() - payload.issued_at > STATE_TTL_MS ||
      typeof payload.venue_id !== "string" ||
      typeof payload.user_id !== "string" ||
      typeof payload.nonce !== "string" || !NONCE_PATTERN.test(payload.nonce) ||
      payload.aud !== expectedAud ||
      payload.purpose !== OAUTH_STATE_PURPOSE) return null;
    return payload;
  } catch {
    return null;
  }
}

export interface AttestationChallengePayload {
  user_id: string;
  device_id: string;
  nonce_b64: string;
  issued_at: number;
}

const ATTESTATION_CHALLENGE_TTL_MS = 5 * 60 * 1000; // 5 minutes — long enough for Secure
// Enclave key generation + attestKey(), short enough to keep the replay window this signed,
// stateless token can't fully close (no server-side single-use tracking exists — see
// device-attestation/index.ts's header comment) acceptably small for an observe-mode feature.

// Same signed-not-encrypted pattern as signOAuthState: binds a fresh random nonce to the exact
// user and device that requested it, so an attestation generated for one user/device's
// challenge can't be replayed against another's.
export interface SignedAttestationChallenge {
  token: string;
  nonceBytes: Uint8Array<ArrayBuffer>;
}

// Returns the nonce bytes alongside the signed token so the caller can record a server-side,
// single-use row for it (see attestation_challenges table) without needing to re-decode the
// token or duplicate the random-generation logic.
export async function signAttestationChallenge(
  userId: string,
  deviceId: string,
  base64Key: string,
): Promise<SignedAttestationChallenge> {
  const nonceBytes = crypto.getRandomValues(new Uint8Array(32));
  const payload: AttestationChallengePayload = {
    user_id: userId,
    device_id: deviceId,
    nonce_b64: bytesToBase64(nonceBytes),
    issued_at: Date.now(),
  };
  const payloadB64 = bytesToBase64(new TextEncoder().encode(JSON.stringify(payload)));
  const key = await importHmacKey(base64Key);
  const signature = await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(payloadB64));
  return { token: `${payloadB64}.${bytesToBase64(new Uint8Array(signature))}`, nonceBytes };
}

export async function verifyAttestationChallenge(
  token: string,
  userId: string,
  deviceId: string,
  base64Key: string,
): Promise<Uint8Array<ArrayBuffer> | null> {
  const parts = token.split(".");
  if (parts.length !== 2) return null;
  const [payloadB64, signatureB64] = parts;
  if (!payloadB64 || !signatureB64) return null;

  const key = await importHmacKey(base64Key);
  try {
    const valid = await crypto.subtle.verify(
      "HMAC",
      key,
      base64ToBytes(signatureB64),
      new TextEncoder().encode(payloadB64),
    );
    if (!valid) return null;

    const payload = JSON.parse(new TextDecoder().decode(base64ToBytes(payloadB64))) as AttestationChallengePayload;
    if (!payload || typeof payload.issued_at !== "number" ||
      payload.issued_at > Date.now() ||
      Date.now() - payload.issued_at > ATTESTATION_CHALLENGE_TTL_MS ||
      payload.user_id !== userId || payload.device_id !== deviceId ||
      typeof payload.nonce_b64 !== "string") return null;
    const nonce = base64ToBytes(payload.nonce_b64);
    return nonce.length === 32 ? nonce : null;
  } catch {
    return null;
  }
}
