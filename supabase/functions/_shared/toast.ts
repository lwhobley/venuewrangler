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
  private token: string | null = null;

  constructor(private readonly options: ToastClientOptions) {
    // Defense in depth: never call a host that did not pass normalizeToastHostname.
    if (normalizeToastHostname(options.hostname) !== options.hostname) {
      throw new ToastError("bad_response");
    }
    this.fetchFn = options.fetchFn ?? fetch;
  }

  /** Logs in and returns the bearer token. 400/401/403 from Toast means the credentials are wrong. */
  async login(): Promise<string> {
    this.token = await this.requestToken();
    return this.token;
  }

  private async requestToken(): Promise<string> {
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
  private async getJson(path: string): Promise<unknown> {
    let reauthenticated = false;
    let rateLimitRetries = 0;
    for (;;) {
      const token = this.token ?? await this.login();
      let response: Response;
      try {
        response = await this.fetchFn(`https://${this.options.hostname}${path}`, {
          method: "GET",
          headers: {
            "Authorization": `Bearer ${token}`,
            "Toast-Restaurant-External-ID": this.options.restaurantGuid,
            "Accept": "application/json",
          },
          redirect: "error",
          signal: AbortSignal.timeout(REQUEST_TIMEOUT_MS * 2),
        });
      } catch {
        throw new ToastError("upstream_error");
      }
      if (response.status === 401 && !reauthenticated) {
        await response.body?.cancel();
        reauthenticated = true;
        this.token = null;
        continue;
      }
      if (response.status === 429 && rateLimitRetries < 3) {
        await response.body?.cancel();
        rateLimitRetries++;
        const retryAfter = Number(response.headers.get("Retry-After"));
        const waitMs = Number.isFinite(retryAfter) && retryAfter > 0
          ? Math.min(retryAfter, 30) * 1000
          : 1000 * 2 ** rateLimitRetries;
        await new Promise((resolve) => setTimeout(resolve, waitMs));
        continue;
      }
      if (response.status === 401 || response.status === 403) {
        await response.body?.cancel();
        throw new ToastError(response.status === 401 ? "invalid_credentials" : "forbidden", response.status);
      }
      if (!response.ok) {
        await response.body?.cancel();
        throw new ToastError("upstream_error", response.status);
      }
      const json = await response.json().catch(() => null);
      if (json === null) throw new ToastError("bad_response", response.status);
      return json;
    }
  }

  /**
   * The restaurant's employee directory (labor.employees:read), or only the employees with these
   * GUIDs (at most 100). Deleted employees are included.
   */
  async listEmployees(guids?: string[]): Promise<ToastEmployee[]> {
    const query = guids ? `?${new URLSearchParams(guids.map((guid) => ["employeeIds", guid]))}` : "";
    const raw = await this.getJson(`/labor/v1/employees${query}`);
    if (!Array.isArray(raw)) throw new ToastError("bad_response");
    return parseToastSnapshot(raw, parseToastEmployee);
  }

  /**
   * Time entries whose clock-in falls in [from, to). Collect explicit deletions separately from
   * missing rows. Toast leaves deleted entries out of a startDate/endDate query unless
   * includeArchived is set; without it a deletion looks like missing data and blocks every sync.
   */
  async listTimeEntries(from: Date, to: Date, deletedIds?: Set<string>): Promise<ToastTimeEntry[]> {
    const query = new URLSearchParams({
      startDate: toToastDate(from),
      endDate: toToastDate(to),
      includeArchived: "true",
    });
    const raw = await this.getJson(`/labor/v1/timeEntries?${query}`);
    if (!Array.isArray(raw)) throw new ToastError("bad_response");
    const parsed = parseToastSnapshot(raw, parseToastTimeEntry);
    for (const [index, entry] of parsed.entries()) {
      if (entry !== null || !deletedIds) continue;
      // parseToastSnapshot has already validated the GUID and rejected duplicates.
      const id = str(raw[index].guid, 100)!;
      if (deletedIds.has(id)) throw new ToastError("bad_response");
      deletedIds.add(id);
    }
    return parsed.filter((entry): entry is ToastTimeEntry => entry !== null);
  }

  /** One time entry wherever its clock-in is now, or null when it was deleted in Toast. */
  async getTimeEntry(guid: string): Promise<ToastTimeEntry | null> {
    const raw = await this.getJson(`/labor/v1/timeEntries/${encodeURIComponent(guid)}?includeArchived=true`);
    if (!isObject(raw) || str(raw.guid, 100) !== guid) throw new ToastError("bad_response");
    return parseToastTimeEntry(raw);
  }
}

// ---------------------------------------------------------------------------
// Parsers. Per time entry the sync keeps hours plus the wage, tips, gratuities and sales Toast
// attributes to that entry; they are managers-only (see 20261221100000_toast_sales_tips_wages).
// Phone numbers, wage overrides and every other field Toast returns are not read, so they can
// never be stored.
// ---------------------------------------------------------------------------

type Json = Record<string, unknown>;

function isObject(value: unknown): value is Json {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function str(value: unknown, max = 500): string | null {
  if (typeof value !== "string") return null;
  const trimmed = value.trim();
  return trimmed.length === 0 ? null : trimmed.slice(0, max);
}

/** "2026-12-10T17:01:46.098+0000" is the format Toast both accepts and returns. */
export function toToastDate(date: Date): string {
  return date.toISOString().replace("Z", "+0000");
}

/** Parses a Toast timestamp (offset written +0000 or +00:00 or Z) to a UTC ISO string, or null. */
export function parseToastTimestamp(value: unknown): string | null {
  if (typeof value !== "string") return null;
  const normalized = value.trim().replace(/([+-]\d{2})(\d{2})$/, "$1:$2");
  const parsed = new Date(normalized);
  return Number.isNaN(parsed.getTime()) ? null : parsed.toISOString();
}

/** Toast business dates are "YYYYMMDD". */
export function parseToastBusinessDate(value: unknown): string | null {
  const text = typeof value === "number" ? String(value) : typeof value === "string" ? value.trim() : "";
  const match = /^(\d{4})(\d{2})(\d{2})$/.exec(text);
  if (!match) return null;
  const iso = `${match[1]}-${match[2]}-${match[3]}`;
  const parsed = new Date(`${iso}T00:00:00Z`);
  return Number.isNaN(parsed.getTime()) || parsed.toISOString().slice(0, 10) !== iso ? null : iso;
}

// Sync prunes missing rows, so an unparseable or duplicate record must fail the run before pruning.
function parseToastSnapshot<T>(rows: unknown[], parse: (row: unknown) => T): T[] {
  const ids = new Set<string>();
  return rows.map((row) => {
    const id = isObject(row) ? str(row.guid, 100) : null;
    if (!id || ids.has(id)) throw new ToastError("bad_response");
    ids.add(id);
    return parse(row);
  });
}

export interface ToastEmployee {
  guid: string;
  firstName: string | null;
  lastName: string | null;
  chosenName: string | null;
  email: string | null;
  deleted: boolean;
}

export function parseToastEmployee(raw: unknown): ToastEmployee {
  if (!isObject(raw)) throw new ToastError("bad_response");
  const guid = str(raw.guid, 100);
  if (!guid) throw new ToastError("bad_response");
  const email = str(raw.email, 320);
  return {
    guid,
    firstName: str(raw.firstName, 200),
    lastName: str(raw.lastName, 200),
    chosenName: str(raw.chosenName, 200),
    email: email ? email.toLowerCase() : null,
    deleted: raw.deleted === true,
  };
}

export interface ToastTimeEntry {
  guid: string;
  employeeGuid: string;
  businessDate: string;
  clockInAt: string;
  clockOutAt: string | null;
  regularHours: number;
  overtimeHours: number;
  breakMinutes: number;
  autoClockedOut: boolean;
  /** Null when Toast reports no wage for the entry. */
  hourlyWage: number | null;
  cashSales: number;
  nonCashSales: number;
  nonCashTips: number;
  declaredCashTips: number;
  cashGratuity: number;
  nonCashGratuity: number;
  tipsWithheld: number;
}

function hours(value: unknown): number {
  return typeof value === "number" && Number.isFinite(value) && value >= 0 ? value : 0;
}

/** A money amount: a finite, non-negative number rounded to cents; anything else counts as 0. */
function money(value: unknown): number {
  return typeof value === "number" && Number.isFinite(value) && value >= 0
    ? Math.round(value * 100) / 100
    : 0;
}

/** Returns null for a deleted entry, which the sync removes rather than stores. */
export function parseToastTimeEntry(raw: unknown): ToastTimeEntry | null {
  if (!isObject(raw)) throw new ToastError("bad_response");
  if (raw.deleted === true) return null;
  const guid = str(raw.guid, 100);
  const employee = isObject(raw.employeeReference) ? str(raw.employeeReference.guid, 100) : null;
  const businessDate = parseToastBusinessDate(raw.businessDate);
  const clockInAt = parseToastTimestamp(raw.inDate);
  if (!guid || !employee || !businessDate || !clockInAt) throw new ToastError("bad_response");
  let clockOutAt = parseToastTimestamp(raw.outDate);
  if (clockOutAt && clockOutAt < clockInAt) clockOutAt = null;
  let breakMinutes = 0;
  for (const entry of Array.isArray(raw.breaks) ? raw.breaks.slice(0, 50) : []) {
    if (!isObject(entry)) continue;
    const start = parseToastTimestamp(entry.inDate);
    const end = parseToastTimestamp(entry.outDate);
    if (start && end && end > start) {
      breakMinutes += Math.round((Date.parse(end) - Date.parse(start)) / 60_000);
    }
  }
  return {
    guid,
    employeeGuid: employee,
    businessDate,
    clockInAt,
    clockOutAt,
    regularHours: hours(raw.regularHours),
    overtimeHours: hours(raw.overtimeHours),
    breakMinutes,
    autoClockedOut: raw.autoClockedOut === true,
    hourlyWage: typeof raw.hourlyWage === "number" && Number.isFinite(raw.hourlyWage) && raw.hourlyWage >= 0
      ? Math.round(raw.hourlyWage * 100) / 100
      : null,
    cashSales: money(raw.cashSales),
    nonCashSales: money(raw.nonCashSales),
    nonCashTips: money(raw.nonCashTips),
    declaredCashTips: money(raw.declaredCashTips),
    cashGratuity: money(raw.cashGratuityServiceCharges),
    nonCashGratuity: money(raw.nonCashGratuityServiceCharges),
    tipsWithheld: money(raw.tipsWithheld),
  };
}
