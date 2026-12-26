// AI assistant Edge Function (Groq-backed). Covers staff_import_parse, inventory_parse,
// scheduling_suggestion, wrangler_ask, shift_insights, and bottle_photo (see prompts.ts, and
// bottle.ts for photos, which are passed to the provider and never stored here). Every request is scoped to a
// venue the caller is actually a member of (checked via the caller's own RLS-respecting
// client — never trusted from the request body), budget-gated against a per-organization
// monthly cap using a reserve/commit/release pattern so concurrent requests can't jointly
// overspend, and logged to ai_usage_events for audit.
import { corsHeaders, handleCorsPreflight, serveWithCors } from "../_shared/cors.ts";
import { createServiceClient, createUserClient } from "../_shared/supabase-clients.ts";
import {
  callGroqJson,
  DEFAULT_GROQ_TIMEOUT_MS,
  estimateInputTokens,
  GroqCallError,
  pricingFor,
} from "../_shared/groq.ts";
import { checkEntitlement } from "../_shared/rate-limit.ts";
import { readBoundedJson, RequestTooLargeError } from "../_shared/request-body.ts";
import { systemPromptFor, TASK_TYPES, type TaskType } from "./prompts.ts";
import {
  BOTTLE_MAX_OUTPUT_TOKENS,
  BOTTLE_RATE_LIMIT_MAX_CALLS,
  bottleImageUrl,
  bottleUserPrompt,
  IMAGE_INPUT_TOKENS,
  interpretBottle,
  MAX_PRODUCTS,
  type Product,
} from "./bottle.ts";
import { initObservability, captureException, flushObservability } from "../_shared/observability.ts";

initObservability();

const MAX_INPUT_CHARS = 20_000;
// Room for the largest accepted photo (MAX_IMAGE_CHARS in bottle.ts) and the other fields.
const MAX_REQUEST_BODY_BYTES = 5 * 1024 * 1024;
const RATE_LIMIT_MAX_CALLS = 20;
const RATE_LIMIT_WINDOW_MINUTES = 10;
// Headroom between the Groq timeout and the reservation TTL: the provider call must always
// finish (or abort) before its budget reservation expires.
const RESERVATION_TTL_MARGIN_MS = 10_000;

export interface AiAssistantDeps {
  env: (name: string) => string | undefined;
  createUserClient: typeof createUserClient;
  createServiceClient: typeof createServiceClient;
  checkEntitlement: typeof checkEntitlement;
  callGroqJson: typeof callGroqJson;
}

const defaultDeps: AiAssistantDeps = {
  env: (name) => Deno.env.get(name),
  createUserClient,
  createServiceClient,
  checkEntitlement,
  callGroqJson,
};

if (import.meta.main) {
  serveWithCors((req) => handleAiAssistant(req));
}

export async function handleAiAssistant(
  req: Request,
  deps: AiAssistantDeps = defaultDeps,
): Promise<Response> {
  const preflight = handleCorsPreflight(req);
  if (preflight) return preflight;

  // Echoed back on every response (and included in server-side logs) so a client-side trace
  // can be joined with this function's logs for one request, per the convention noted in
  // apps/mobile/lib/core/errors/error_reporter.dart's newCorrelationId(). The client always
  // sends one; a fallback is generated here only for calls made outside the app (curl, etc).
  const rawCorrelationId = req.headers.get("X-Correlation-Id")?.trim();
  const correlationId = rawCorrelationId && /^[a-zA-Z0-9._-]{1,64}$/.test(rawCorrelationId)
    ? rawCorrelationId
    : crypto.randomUUID();

  function jsonResponse(body: Record<string, unknown>, status = 200): Response {
    return new Response(JSON.stringify({ ...body, correlation_id: correlationId }), {
      status,
      headers: {
        ...corsHeaders,
        "Content-Type": "application/json",
        "X-Correlation-Id": correlationId,
      },
    });
  }

  try {
    return await handleRequest(req, jsonResponse, correlationId, deps);
  } catch (error) {
    console.error(`[${correlationId}]`, "unexpected error", error);
    captureException(error, { function: "ai-assistant", path: new URL(req.url).pathname, correlation_id: correlationId });
    await flushObservability();
    return jsonResponse({ error: "internal_error" }, 500);
  }
}

async function handleRequest(
  req: Request,
  jsonResponse: (body: Record<string, unknown>, status?: number) => Response,
  correlationId: string,
  deps: AiAssistantDeps,
): Promise<Response> {
  if (req.method !== "POST") {
    return jsonResponse({ error: "method_not_allowed" }, 405);
  }

  // Global kill switch (audit AI-01): set AI_DISABLED=true to stop all AI spend instantly.
  if ((deps.env("AI_DISABLED") ?? "").trim().toLowerCase() === "true") {
    return jsonResponse({ error: "ai_unavailable" }, 503);
  }

  const authHeader = req.headers.get("Authorization");
  if (!authHeader) {
    return jsonResponse({ error: "missing_authorization_header" }, 401);
  }

  // Signed in before the body is read: a photo makes it megabytes.
  const userClient = deps.createUserClient(authHeader);
  const { data: userData, error: userError } = await userClient.auth.getUser();
  if (userError || !userData?.user) {
    return jsonResponse({ error: "invalid_or_expired_session" }, 401);
  }
  const userId = userData.user.id;

  let payload: {
    task?: string;
    venue_id?: string;
    input?: string;
    /** bottle_photo only: base64 JPEG or PNG. */
    image?: string;
    max_output_tokens?: number;
  };
  try {
    payload = await readBoundedJson(req, MAX_REQUEST_BODY_BYTES) as typeof payload;
  } catch (error) {
    if (error instanceof RequestTooLargeError) return jsonResponse({ error: "payload_too_large" }, 413);
    return jsonResponse({ error: "invalid_json_body" }, 400);
  }
  if (!payload || typeof payload !== "object" || Array.isArray(payload)) {
    return jsonResponse({ error: "invalid_json_body" }, 400);
  }

  const { task, venue_id } = payload;

  if (!task || !TASK_TYPES.includes(task as TaskType)) {
    return jsonResponse(
      { error: "invalid_task", allowed_tasks: TASK_TYPES },
      400,
    );
  }
  if (!venue_id || typeof venue_id !== "string" ||
    !/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(venue_id)) {
    return jsonResponse({ error: "invalid_venue_id" }, 400);
  }
  const isPhoto = task === "bottle_photo";
  let input = "";
  let imageUrl: string | undefined;
  if (isPhoto) {
    const url = bottleImageUrl(payload.image);
    if (!url) return jsonResponse({ error: "invalid_image" }, 400);
    imageUrl = url;
  } else {
    if (!payload.input || typeof payload.input !== "string" || payload.input.trim().length === 0) {
      return jsonResponse({ error: "missing_input" }, 400);
    }
    if (payload.input.length > MAX_INPUT_CHARS) {
      return jsonResponse(
        { error: "input_too_large", max_chars: MAX_INPUT_CHARS },
        400,
      );
    }
    input = payload.input;
  }

  // Derive organization_id from the venue the caller actually belongs to — RLS
  // (venues_select_members) returns this row only if the caller has a membership on it, so a
  // non-empty result IS the membership check. The client-supplied venue_id is never trusted
  // beyond "which row to look up."
  const { data: venue, error: venueError } = await userClient
    .from("venues")
    .select("id, organization_id")
    .eq("id", venue_id)
    .maybeSingle();

  if (venueError) {
    console.error(`[${correlationId}]`, "venue lookup failed", venueError);
    return jsonResponse({ error: "venue_lookup_failed" }, 500);
  }
  if (!venue) {
    return jsonResponse({ error: "venue_not_found_or_not_a_member" }, 403);
  }
  const organizationId = venue.organization_id as string;

  // Every task is manager-only (venue_manager on this venue, or organization_owner/admin).
  // The structured tasks lead to manager-only writes or read manager-only roster/inventory
  // data; wrangler_ask is an operator tool that spends the organization's AI budget, so it is
  // not open to every member either (audit F10). Reject before reserving AI budget.
  {
    const { data: memberships, error: membershipError } = await userClient
      .from("memberships")
      .select("venue_id,role")
      .eq("user_id", userId)
      .eq("organization_id", organizationId);
    if (membershipError) {
      return jsonResponse({ error: "membership_lookup_failed" }, 500);
    }
    const canManage = (memberships ?? []).some((membership) =>
      (membership.venue_id === venue_id && membership.role === "venue_manager") ||
      (membership.venue_id === null &&
        ["organization_owner", "organization_admin"].includes(membership.role))
    );
    if (!canManage) {
      return jsonResponse({ error: "manager_permission_required" }, 403);
    }
  }

  const serviceClient = deps.createServiceClient();

  // Org-level AI opt-in (audit AI-02). Read with the service client; fails closed if the
  // setting cannot be read.
  const { data: orgSettings, error: orgSettingsError } = await serviceClient
    .from("organizations")
    .select("ai_enabled")
    .eq("id", organizationId)
    .maybeSingle();
  if (orgSettingsError || !orgSettings) {
    console.error(`[${correlationId}]`, "organization AI settings lookup failed", orgSettingsError);
    return jsonResponse({ error: "ai_settings_unavailable" }, 503);
  }
  if (orgSettings.ai_enabled !== true) {
    return jsonResponse({ error: "ai_disabled_for_org" }, 403);
  }

  // Paywall enforcement (audit B-02): unentitled organizations get no AI spend.
  const entitlement = await deps.checkEntitlement(serviceClient, organizationId);
  if (entitlement === "not_entitled") {
    return jsonResponse({ error: "subscription_required" }, 402);
  }
  if (entitlement === "unavailable") {
    return jsonResponse({ error: "entitlement_check_failed" }, 503);
  }

  // Photos need a model that accepts images; everything else keeps the text model.
  const model = isPhoto
    ? deps.env("GROQ_VISION_MODEL")?.trim() || "qwen/qwen3.8-27b"
    : deps.env("GROQ_MODEL") ?? "openai/gpt-oss-120b";
  const apiKey = deps.env("GROQ_API_KEY");
  if (!apiKey) {
    console.error(`[${correlationId}]`, "GROQ_API_KEY is not configured");
    return jsonResponse({ error: "ai_provider_not_configured" }, 500);
  }
  const pricing = pricingFor(model, { vision: isPhoto });

  // The product list comes from the caller's own venue through RLS, never from the request.
  let products: Product[] = [];
  if (isPhoto) {
    const loaded = await loadDrinkProducts(userClient, venue_id, organizationId);
    if (!loaded) return jsonResponse({ error: "inventory_lookup_failed" }, 500);
    products = loaded;
    input = bottleUserPrompt(products);
  }

  const configuredMaxOutputTokens = parseInt(
    deps.env("AI_MAX_OUTPUT_TOKENS") ?? "2048",
    10,
  );
  // Token limits must be whole numbers in [1, configured cap]; a fractional or out-of-range
  // value is rejected here, before any budget reservation is taken.
  const requestedMaxOutputTokens = payload.max_output_tokens;
  if (
    requestedMaxOutputTokens !== undefined && requestedMaxOutputTokens !== null &&
    (!Number.isInteger(requestedMaxOutputTokens) || requestedMaxOutputTokens < 1 ||
      requestedMaxOutputTokens > configuredMaxOutputTokens)
  ) {
    return jsonResponse({ error: "invalid_max_output_tokens" }, 400);
  }
  const maxOutputTokens = requestedMaxOutputTokens ??
    (isPhoto
      ? Math.min(BOTTLE_MAX_OUTPUT_TOKENS, configuredMaxOutputTokens)
      : configuredMaxOutputTokens);

  const systemPrompt = systemPromptFor(task as TaskType);
  const estimatedInputTokens = estimateInputTokens(systemPrompt + input) +
    (isPhoto ? IMAGE_INPUT_TOKENS : 0);
  const estimatedCost =
    estimatedInputTokens * pricing.input + maxOutputTokens * pricing.output;

  const rateLimitMaxCalls = isPhoto ? BOTTLE_RATE_LIMIT_MAX_CALLS : RATE_LIMIT_MAX_CALLS;

  const reservationTtlSeconds = parseInt(
    deps.env("AI_BUDGET_RESERVATION_TTL_SECONDS") ?? "120",
    10,
  );
  // Provider timeout: GROQ_TIMEOUT_MS (default 60s), always clamped below the reservation TTL.
  const configuredTimeoutMs = parseInt(deps.env("GROQ_TIMEOUT_MS") ?? "", 10);
  const requestedTimeoutMs = Number.isFinite(configuredTimeoutMs) && configuredTimeoutMs > 0
    ? configuredTimeoutMs
    : DEFAULT_GROQ_TIMEOUT_MS;
  const groqTimeoutMs = Math.max(
    1_000,
    Math.min(requestedTimeoutMs, reservationTtlSeconds * 1000 - RESERVATION_TTL_MARGIN_MS),
  );

  // Atomic check-and-reserve: one RPC holds a per-org advisory lock, verifies org + per-user
  // monthly budgets (read from app_hidden.platform_settings) and rate limit (including
  // in-flight reservations), and inserts the reservation. Never check-then-insert in two round
  // trips — concurrent requests would overspend. p_monthly_budget_usd is ignored by the RPC and
  // passed only for signature compatibility.
  const { data: reservationId, error: reservationError } = await serviceClient.rpc(
    "reserve_ai_budget",
    {
      p_org_id: organizationId,
      p_user_id: userId,
      p_estimated_usd: estimatedCost,
      p_monthly_budget_usd: 0,
      p_rate_limit_max: rateLimitMaxCalls,
      p_rate_limit_window_minutes: RATE_LIMIT_WINDOW_MINUTES,
      p_ttl_seconds: reservationTtlSeconds,
      // Photos have their own allowance, so counting a bar does not lock out the other AI tools.
      p_rate_class: isPhoto ? "photo" : "text",
    },
  );

  if (reservationError) {
    const msg = (reservationError as { message?: string }).message ?? "";
    if (msg.includes("subscription_required")) {
      return jsonResponse({ error: "subscription_required" }, 402);
    }
    if (msg.includes("monthly_user_budget_exceeded")) {
      const { data: currentUserSpend } = await serviceClient.rpc(
        "ai_user_spend_this_month",
        { p_org_id: organizationId, p_user_id: userId },
      );
      return jsonResponse(
        {
          error: "monthly_user_budget_exceeded",
          current_user_spend_usd: currentUserSpend ?? 0,
        },
        402,
      );
    }
    if (msg.includes("monthly_budget_exceeded")) {
      const { data: currentSpend } = await serviceClient.rpc(
        "ai_org_spend_this_month",
        { p_org_id: organizationId },
      );
      return jsonResponse(
        {
          error: "monthly_budget_exceeded",
          current_spend_usd: currentSpend ?? 0,
        },
        402,
      );
    }
    if (msg.includes("rate_limited")) {
      return jsonResponse(
        {
          error: "rate_limited",
          max_calls: rateLimitMaxCalls,
          window_minutes: RATE_LIMIT_WINDOW_MINUTES,
        },
        429,
      );
    }
    console.error(`[${correlationId}]`, "reservation failed", reservationError);
    return jsonResponse({ error: "budget_reservation_failed" }, 500);
  }

  async function releaseReservation() {
    const { error } = await serviceClient
      .from("ai_budget_reservations")
      .update({ status: "released" })
      .eq("id", reservationId);
    if (error) console.error(`[${correlationId}]`, "failed to release reservation", error);
  }

  // Bills the reservation with what the provider actually consumed. Used on failure paths that
  // still cost money (truncated or non-JSON output, provider errors carrying usage) so they are
  // metered instead of released for free (audit B-03). Never throws.
  async function commitUsage(promptTokens: number, completionTokens: number): Promise<boolean> {
    const cost = promptTokens * pricing.input + completionTokens * pricing.output;
    const { error } = await serviceClient.rpc("commit_ai_reservation", {
      p_reservation_id: reservationId,
      p_organization_id: organizationId,
      p_venue_id: venue_id,
      p_user_id: userId,
      p_task: task,
      p_model: model,
      p_input_tokens: promptTokens,
      p_output_tokens: completionTokens,
      p_cost_usd: cost,
    });
    if (error) {
      console.error(`[${correlationId}]`, "AI usage accounting failed", error);
      return false;
    }
    return true;
  }

  let groqResult;
  try {
    groqResult = await deps.callGroqJson({
      apiKey,
      model,
      systemPrompt,
      userPrompt: input,
      maxOutputTokens,
      timeoutMs: groqTimeoutMs,
      ...(isPhoto ? { imageUrl } : {}),
      // Qwen thinks out loud by default, which only adds delay and cost here. Other image models
      // may refuse the setting, so it is sent to Qwen alone.
      ...(isPhoto && model.startsWith("qwen/") ? { reasoningEffort: "none" } : {}),
    });
  } catch (err) {
    console.error(`[${correlationId}]`, "Groq call failed");
    if (err instanceof GroqCallError && err.usage) {
      await commitUsage(err.usage.promptTokens, err.usage.completionTokens);
    } else {
      // No usage reported (network error, timeout, plain HTTP error): nothing known to bill.
      await releaseReservation();
    }
    return jsonResponse({ error: "ai_provider_call_failed" }, 502);
  }

  // A completion that produced output but cannot be used is still a billed failure. If the
  // provider omitted usage, fall back to the pre-call estimate so it is never free.
  const billedPrompt = groqResult.promptTokens > 0 ? groqResult.promptTokens : estimatedInputTokens;

  if (groqResult.finishReason === "length") {
    console.error(`[${correlationId}]`, "Groq response truncated at max_output_tokens");
    await commitUsage(
      billedPrompt,
      groqResult.completionTokens > 0 ? groqResult.completionTokens : maxOutputTokens,
    );
    return jsonResponse({ error: "ai_response_truncated" }, 502);
  }

  let parsedResult: unknown;
  try {
    parsedResult = JSON.parse(groqResult.content);
  } catch {
    console.error(`[${correlationId}]`, "Groq response was not valid JSON");
    await commitUsage(
      billedPrompt,
      groqResult.completionTokens > 0
        ? groqResult.completionTokens
        : Math.min(maxOutputTokens, estimateInputTokens(groqResult.content)),
    );
    return jsonResponse({ error: "ai_response_not_valid_json" }, 502);
  }

  if (!isPhoto && !hasExpectedTextTaskShape(task, parsedResult)) {
    console.error(`[${correlationId}]`, "Groq response did not match expected task schema");
    await commitUsage(
      billedPrompt,
      groqResult.completionTokens > 0
        ? groqResult.completionTokens
        : Math.min(maxOutputTokens, estimateInputTokens(groqResult.content)),
    );
    return jsonResponse({ error: "ai_response_invalid_shape" }, 502);
  }

  const billedCompletion = groqResult.completionTokens > 0
    ? groqResult.completionTokens
    : Math.min(maxOutputTokens, estimateInputTokens(groqResult.content));
  const actualCost =
    billedPrompt * pricing.input +
    billedCompletion * pricing.output;

  if (!await commitUsage(billedPrompt, billedCompletion)) {
    return jsonResponse({ error: "ai_usage_accounting_failed", correlation_id: correlationId }, 503);
  }

  return jsonResponse({
    task,
    result: isPhoto ? interpretBottle(parsedResult, products) : parsedResult,
    usage: {
      input_tokens: billedPrompt,
      output_tokens: billedCompletion,
    },
    cost_usd: actualCost,
  });
}

function hasExpectedTextTaskShape(task: string, value: unknown): boolean {
  if (!value || typeof value !== "object" || Array.isArray(value)) return false;
  const obj = value as Record<string, unknown>;
  switch (task) {
    case "staff_import_parse":
      return Array.isArray(obj.staff);
    case "inventory_parse":
      return Array.isArray(obj.items);
    case "scheduling_suggestion":
      return Array.isArray(obj.suggestions);
    case "wrangler_ask":
      // The app reads a missing needs_more_info as false, so the answer is still good without it.
      return typeof obj.answer === "string";
    case "shift_insights":
      return Array.isArray(obj.insights);
    default:
      return true;
  }
}

/** Active items in this venue that could be a bottle (food and supplies are left out). */
async function loadDrinkProducts(
  userClient: ReturnType<typeof createUserClient>,
  venueId: string,
  organizationId: string,
): Promise<Product[] | null> {
  const categories = await userClient
    .from("inventory_categories")
    .select("id")
    .eq("organization_id", organizationId)
    .in("inventory_group", ["Food", "Non-Food"]);
  if (categories.error) return null;
  // Left out in the query, not afterwards, so a long food list cannot use up the limit.
  const excluded = (categories.data ?? []).map((c) => c.id as string);
  let query = userClient
    .from("inventory_items")
    .select("id,name")
    .eq("venue_id", venueId)
    .eq("is_active", true);
  if (excluded.length > 0) {
    query = query.or(`category_id.is.null,category_id.not.in.(${excluded.join(",")})`);
  }
  // Beyond the limit a bottle is simply not matched, and the person picks it from the count.
  const items = await query.order("name").limit(MAX_PRODUCTS);
  if (items.error) return null;
  return (items.data ?? []).map((i) => ({ id: i.id as string, name: String(i.name).slice(0, 120) }));
}
