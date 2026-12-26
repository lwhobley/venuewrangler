import { handleAiAssistant, type AiAssistantDeps } from "./index.ts";

const VENUE_ID = "11111111-1111-4111-8111-111111111111";
const ORG_ID = "22222222-2222-4222-8222-222222222222";
const USER_ID = "33333333-3333-4333-8333-333333333333";

function equal(actual: unknown, expected: unknown, label?: string) {
  const a = JSON.stringify(actual);
  const e = JSON.stringify(expected);
  if (a !== e) {
    throw new Error(`${label ? `${label}: ` : ""}expected ${e}, got ${a}`);
  }
}

function makeFixture(opts: {
  reserveError: string;
  currentOrgSpend?: number;
  currentUserSpend?: number;
}) {
  const rpcCalls: Array<{ fn: string; params: Record<string, unknown> }> = [];
  const envReads: string[] = [];

  const envMap: Record<string, string> = {
    GROQ_API_KEY: "test-groq-key",
    // Set stale env vars explicitly to verify ai-assistant neither reads nor echoes them.
    AI_MONTHLY_ORG_BUDGET_USD: "99.5",
    AI_MONTHLY_USER_BUDGET_USD: "42.25",
  };

  const userClient = {
    auth: {
      getUser: () => Promise.resolve({ data: { user: { id: USER_ID } }, error: null }),
    },
    from: (table: string) => ({
      select: () => ({
        eq: () => {
          if (table === "venues") {
            return {
              maybeSingle: () =>
                Promise.resolve({
                  data: { id: VENUE_ID, organization_id: ORG_ID },
                  error: null,
                }),
            };
          }
          return {
            eq: () =>
              Promise.resolve({
                data: [{ venue_id: VENUE_ID, role: "venue_manager" }],
                error: null,
              }),
          };
        },
      }),
    }),
  };

  const serviceClient = {
    from: () => ({
      select: () => ({
        eq: () => ({
          maybeSingle: () => Promise.resolve({ data: { ai_enabled: true }, error: null }),
        }),
      }),
    }),
    rpc: (fn: string, params: Record<string, unknown>) => {
      rpcCalls.push({ fn, params });
      if (fn === "reserve_ai_budget") {
        return Promise.resolve({ data: null, error: { message: opts.reserveError } });
      }
      if (fn === "ai_org_spend_this_month") {
        return Promise.resolve({ data: opts.currentOrgSpend ?? 0, error: null });
      }
      if (fn === "ai_user_spend_this_month") {
        return Promise.resolve({ data: opts.currentUserSpend ?? 0, error: null });
      }
      return Promise.resolve({ data: null, error: null });
    },
  };

  const deps: AiAssistantDeps = {
    env: (name) => {
      envReads.push(name);
      return envMap[name];
    },
    createUserClient: () =>
      userClient as unknown as ReturnType<AiAssistantDeps["createUserClient"]>,
    createServiceClient: () =>
      serviceClient as unknown as ReturnType<AiAssistantDeps["createServiceClient"]>,
    checkEntitlement: () => Promise.resolve("entitled"),
    callGroqJson: () => {
      throw new Error("callGroqJson should not be invoked when budget is exceeded");
    },
  };

  const req = new Request("https://functions.test/ai-assistant", {
    method: "POST",
    headers: {
      Authorization: "Bearer fixture",
      "Content-Type": "application/json",
      "X-Correlation-Id": "corr-test-1",
    },
    body: JSON.stringify({
      task: "wrangler_ask",
      venue_id: VENUE_ID,
      input: "Who is on shift tonight?",
    }),
  });

  return { deps, req, rpcCalls, envReads };
}

Deno.test("ai-assistant 402 monthly_budget_exceeded omits stale env cap and keeps current_spend_usd", async () => {
  const f = makeFixture({
    reserveError: "monthly_budget_exceeded",
    currentOrgSpend: 10.42,
  });
  const res = await handleAiAssistant(f.req, f.deps);
  equal(res.status, 402, "status");
  const body = await res.json();
  equal(body, {
    error: "monthly_budget_exceeded",
    current_spend_usd: 10.42,
    correlation_id: "corr-test-1",
  }, "402 org budget body");
  equal("monthly_budget_usd" in body, false, "no monthly_budget_usd field");
  equal(f.envReads.includes("AI_MONTHLY_ORG_BUDGET_USD"), false, "does not read AI_MONTHLY_ORG_BUDGET_USD");
  equal(f.envReads.includes("AI_MONTHLY_USER_BUDGET_USD"), false, "does not read AI_MONTHLY_USER_BUDGET_USD");
  const reserveCall = f.rpcCalls.find((c) => c.fn === "reserve_ai_budget");
  equal(reserveCall?.params.p_monthly_budget_usd, 0, "passes placeholder p_monthly_budget_usd");
});

Deno.test("ai-assistant 402 monthly_user_budget_exceeded omits stale env cap and keeps current_user_spend_usd", async () => {
  const f = makeFixture({
    reserveError: "monthly_user_budget_exceeded",
    currentUserSpend: 3.15,
  });
  const res = await handleAiAssistant(f.req, f.deps);
  equal(res.status, 402, "status");
  const body = await res.json();
  equal(body, {
    error: "monthly_user_budget_exceeded",
    current_user_spend_usd: 3.15,
    correlation_id: "corr-test-1",
  }, "402 user budget body");
  equal("monthly_user_budget_usd" in body, false, "no monthly_user_budget_usd field");
  equal(f.envReads.includes("AI_MONTHLY_ORG_BUDGET_USD"), false, "does not read AI_MONTHLY_ORG_BUDGET_USD");
  equal(f.envReads.includes("AI_MONTHLY_USER_BUDGET_USD"), false, "does not read AI_MONTHLY_USER_BUDGET_USD");
});

// The model sometimes leaves needs_more_info out. The app treats that as false, so the answer is
// good: it must not be charged for and thrown away.
Deno.test("ai-assistant returns an answer that omits needs_more_info", async () => {
  const f = makeFixture({ reserveError: "" });
  const service = f.deps.createServiceClient() as unknown as {
    rpc: (fn: string, params: Record<string, unknown>) => Promise<unknown>;
  };
  service.rpc = (fn) =>
    Promise.resolve({ data: fn === "reserve_ai_budget" ? "reservation-1" : true, error: null });
  const res = await handleAiAssistant(f.req, {
    ...f.deps,
    createServiceClient: () => service as unknown as ReturnType<AiAssistantDeps["createServiceClient"]>,
    callGroqJson: () =>
      Promise.resolve({
        content: JSON.stringify({ answer: "Sam is on until ten." }),
        promptTokens: 10,
        completionTokens: 5,
        finishReason: "stop",
      } as unknown as Awaited<ReturnType<AiAssistantDeps["callGroqJson"]>>),
  });
  const body = await res.json();
  equal(res.status, 200, JSON.stringify(body));
  equal(body.result, { answer: "Sam is on until ten." }, "answer");
});
