// Toast API client: machine-client login and a restaurant access check.
//
// Login: POST https://<hostname>/authentication/v1/authentication/login with
// {clientId, clientSecret, userAccessType}. The response carries token.accessToken, sent as
// `Authorization: Bearer` with the `Toast-Restaurant-External-ID` header on data calls.
//
// NOT verified against a live Toast tenant from this repo (no credentials were available when it
// was written). The hostname is user-supplied and the server calls it, so it must be a
// *.toasttab.com host over https with no port, path, credentials or IP literal.

export const TOAST_USER_ACCESS_TYPES = ["TOAST_MACHINE_CLIENT"] as const;
export type ToastUserAccessType = (typeof TOAST_USER_ACCESS_TYPES)[number];

const REQUEST_TIMEOUT_MS = 15_000;
const HOST_PATTERN = /^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)*\.toasttab\.com$/;
const GUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export type ToastErrorCode =
  | "invalid_credentials"
  | "forbidden"
  | "restaurant_not_found"
  | "upstream_error"
  | "bad_response";

export class ToastError extends Error {
  constructor(readonly code: ToastErrorCode, readonly status?: number) {
    super(`Toast ${code}${status ? ` (${status})` : ""}`);
    this.name = "ToastError";
  }
}

/**
 * Normalizes "https://ws-api.toasttab.com/" or "ws-api.toasttab.com" to the bare lowercase host,
 * or null when it is not an acceptable Toast API host.
 */
export function normalizeToastHostname(raw: unknown): string | null {
  if (typeof raw !== "string") return null;
  let value = raw.trim().toLowerCase();
  if (value.startsWith("https://")) value = value.slice("https://".length);
  value = value.replace(/\/+$/, "");
  if (value.length === 0 || value.length > 253) return null;
  return HOST_PATTERN.test(value) ? value : null;
}

export function isToastRestaurantGuid(value: unknown): value is string {
  return typeof value === "string" && GUID_PATTERN.test(value);
}

export function isToastUserAccessType(value: unknown): value is ToastUserAccessType {
  return typeof value === "string" && (TOAST_USER_ACCESS_TYPES as readonly string[]).includes(value);
}

export interface ToastClientOptions {
  hostname: string;
  clientId: string;
  clientSecret: string;
  userAccessType: ToastUserAccessType;
  restaurantGuid: string;
  fetchFn?: typeof fetch;
}

export class ToastClient {
  private readonly fetchFn: typeof fetch;

  constructor(private readonly options: ToastClientOptions) {
    // Defense in depth: never call a host that did not pass normalizeToastHostname.
    if (normalizeToastHostname(options.hostname) !== options.hostname) {
      throw new ToastError("bad_response");
    }
    this.fetchFn = options.fetchFn ?? fetch;
  }

  /** Logs in and returns the bearer token. 400/401/403 from Toast means the credentials are wrong. */
  async login(): Promise<string> {
    let response: Response;
    try {
      response = await this.fetchFn(
        `https://${this.options.hostname}/authentication/v1/authentication/login`,
        {
          method: "POST",
          headers: { "Content-Type": "application/json", "Accept": "application/json" },
          body: JSON.stringify({
            clientId: this.options.clientId,
            clientSecret: this.options.clientSecret,
            userAccessType: this.options.userAccessType,
          }),
          redirect: "error",
          signal: AbortSignal.timeout(REQUEST_TIMEOUT_MS),
        },
      );
    } catch {
      throw new ToastError("upstream_error");
    }
    if (response.status === 400 || response.status === 401 || response.status === 403) {
      await response.body?.cancel();
      throw new ToastError("invalid_credentials", response.status);
    }
    if (!response.ok) {
      await response.body?.cancel();
      throw new ToastError("upstream_error", response.status);
    }
    const body = await response.json().catch(() => null) as
      | { token?: { accessToken?: unknown } }
      | null;
    const token = body?.token?.accessToken;
    if (typeof token !== "string" || token.length === 0 || token.length > 10_000) {
      throw new ToastError("bad_response");
    }
    return token;
  }

  /**
   * Confirms the restaurant GUID exists for these credentials. A 404 means the GUID is wrong. Any
   * other non-success (for example 403 when the API client lacks the restaurants scope) is not a
   * verdict on the GUID, so it is reported as unverified rather than rejected.
   */
  async checkRestaurant(token: string): Promise<"verified" | "unverified"> {
    let response: Response;
    try {
      response = await this.fetchFn(
        `https://${this.options.hostname}/restaurants/v1/restaurants/${this.options.restaurantGuid}`,
        {
          method: "GET",
          headers: {
            "Authorization": `Bearer ${token}`,
            "Toast-Restaurant-External-ID": this.options.restaurantGuid,
            "Accept": "application/json",
          },
          redirect: "error",
          signal: AbortSignal.timeout(REQUEST_TIMEOUT_MS),
        },
      );
    } catch {
      return "unverified";
    }
    await response.body?.cancel();
    if (response.status === 404) throw new ToastError("restaurant_not_found", 404);
    return response.ok ? "verified" : "unverified";
  }
}
