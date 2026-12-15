// Cosmo Points redemption for the Mastercard demo pages (TECH-10886).
// The pages cannot call Cosmo's sandbox from the browser (no CORS), so this function sits in between and
// holds the sandbox credentials. It serves the same API the pages used against Pulse:
//   POST /api/demo/v1/redemption_orders               create an order, then send it to Cosmo in the background
//   GET  /api/demo/v1/redemption_orders[?customer_ref] list orders (all of them without customer_ref)
//   GET  /api/demo/v1/redemption_orders/:id           one order; a stalled or unconfirmed one is re-checked first
//   GET  /api/demo/v1/cosmo/programs/fields?partner_key  the destination fields a partner needs (Cosmo Get Program Fields)
//   POST /api/demo/v1/cosmo/members/validate          check a partner membership number with Cosmo
//   POST /api/demo/v1/earnings                        Shop now in the wallet: an In progress purchase, no points yet (TECH-10898)
//   POST /api/demo/v1/earnings/settle                 the bank's transaction upload (LuneHub, demo): settles it, 1 point per AED
//   GET  /api/demo/v1/earnings[?customer_ref]         list purchases (all of them without customer_ref)
//   POST /api/demo/v1/game/sync                       progress on the selected missions, streaks and badges; credits completed ones
//   GET  /api/demo/v1/customers                       wallet customers (purchases, orders or activations), newest activity first
//   GET  /api/demo/v1/rewards[?customer_ref]          rewards credited for completed rules
//   GET  /api/demo/v1/admitad/report?date_start&date_end  Admitad clicks, sales and orders for the lunedata ad space (read-only)
// Orders live in public.pulse_redemptions, mock purchases in public.pulse_earnings (see supabase/migrations).

import { createClient } from "npm:@supabase/supabase-js@2.49.4";

const COSMO_BASE_URL = "https://api.sandbox.cosmopoints.com";
const START_POINTS = 12000;   // every wallet customer starts with 12,000 points (demo review, 14 Dec 2026)
const RECENT_LIMIT = 100;
const INTERACTIVE_TIMEOUT_MS = 8_000;
const TIMEOUT_MS = 30_000;
const RECHECK_AFTER_MS = 20_000;
const MAX_ATTEMPTS = 5;
const RESEND_SAFE_STATUSES = [401, 429, 502, 504];
const CUSTOMER_REF = /^WALLET-[A-F0-9]{16}$/;
const ALLOWED_ORIGINS = [   // the demo pages: Dennis's GitHub Pages, Kareem's forks, any lunedata.io host over HTTPS, and local development
  /^https:\/\/dennisjed-lune\.github\.io$/, /^https:\/\/kareem-lunedata\.github\.io$/,
  /^https:\/\/([a-z0-9-]+\.)*lunedata\.io$/,   // lunedata.io and every subdomain (mcdemo., or one per app), so a rename needs no change here
  /^http:\/\/(localhost|127\.0\.0\.1)(:\d+)?$/,
];

type Partner = { name: string; program: string; rate: number };
const PARTNERS: Record<string, Partner> = {
  etihad: { name: "Etihad Guest", program: "TEST_AIRLINE", rate: 0.5 },
  airarabia: { name: "Air Arabia Airewards", program: "TEST_AIRLINE", rate: 0.6 },
  qatar: { name: "Qatar Airways Privilege Club", program: "TEST_AIRLINE", rate: 0.4 },
  turkish: { name: "Turkish Airlines Miles&Smiles", program: "TEST_AIRLINE", rate: 0.5 },
  flynas: { name: "flynas nasmiles", program: "TEST_AIRLINE", rate: 0.8 },
  accor: { name: "Accor ALL", program: "TEST_HOTEL", rate: 0.25 },
  ihg: { name: "IHG One Rewards", program: "TEST_HOTEL", rate: 1.5 },
};
const PARTNER_CODE = "TEST_PARTNERCODE";

const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, {
  auth: { persistSession: false },
});

type Order = Record<string, any>;
type Outcome = {
  state: "completed" | "failed" | "unknown" | "not_found";
  transactionId?: string;
  totalPoints?: number;
  errorCode?: string;
  errorMessage?: string;
};

class HttpError extends Error {
  constructor(public status: number, message: string) {
    super(message);
  }
}

// ---------- Cosmo client ----------

let token: { value: string; expiresAt: number } | null = null;

async function cosmoFetch(path: string, init: RequestInit, timeoutMs: number): Promise<Response> {
  return await fetch(COSMO_BASE_URL + path, { ...init, signal: AbortSignal.timeout(timeoutMs) });
}

async function accessToken(): Promise<string> {
  if (token && token.expiresAt > Date.now()) return token.value;

  const form = new URLSearchParams({
    client_id: Deno.env.get("COSMO_CLIENT_ID") ?? "",
    client_secret: Deno.env.get("COSMO_CLIENT_SECRET") ?? "",
    grant_type: "client_credentials",
  });
  const res = await cosmoFetch("/oauth2/token", {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: form,
  }, INTERACTIVE_TIMEOUT_MS);
  const body = await json(res);
  if (res.status !== 200 || !body.access_token) throw new Error(`Cosmo token request failed with HTTP ${res.status}`);

  const ttl = (Number(body.expires_in) || 600) - 60;
  token = { value: body.access_token, expiresAt: Date.now() + ttl * 1000 };
  return token.value;
}

async function cosmo(method: "GET" | "POST", path: string, body?: unknown, timeoutMs = TIMEOUT_MS): Promise<Response> {
  const send = async () =>
    await cosmoFetch(path, {
      method,
      headers: {
        Authorization: `Bearer ${await accessToken()}`,
        Accept: "application/json",
        ...(body ? { "Content-Type": "application/json" } : {}),
      },
      body: body ? JSON.stringify(body) : undefined,
    }, timeoutMs);

  const res = await send();
  if (res.status !== 401) return res;
  token = null;
  return await send();
}

async function json(res: Response): Promise<Record<string, any>> {
  try {
    const parsed = await res.json();
    return parsed && typeof parsed === "object" && !Array.isArray(parsed) ? parsed : {};
  } catch {
    return {};
  }
}

async function issuePoints(order: Order): Promise<Outcome> {
  try {
    const res = await cosmo("POST", "/v1/transactions", {
      programId: order.cosmo_program_id,
      basePoints: order.destination_points,
      destinationAccount: order.member_email   // the email on the partner account, when the customer gave one (some partners require it)
        ? { destinationUserId: order.member_id, destinationUserEmail: order.member_email }
        : { destinationUserId: order.member_id },
      referenceNumber: order.reference_number,
      partnerCode: PARTNER_CODE,
      description: `${order.bank_name} points redemption`,
    });
    const body = await json(res);
    const code = body.errorCode || `HTTP_${res.status}`;

    if (res.status === 200 || res.status === 201) {
      return { state: "completed", transactionId: body.id, totalPoints: toInt(body.totalPoints) };
    }
    if (RESEND_SAFE_STATUSES.includes(res.status) || (res.status === 409 && body.errorCode !== "TRANSACTION_FAILED")) {
      return { state: "unknown", errorCode: code, errorMessage: body.message || `Cosmo answered HTTP ${res.status}` };
    }
    return {
      state: "failed",
      errorCode: code,
      errorMessage: body.data?.partnerError || body.message || `Cosmo answered HTTP ${res.status}`,
    };
  } catch (e) {
    return unknownOutcome(e);
  }
}

async function lookup(referenceNumber: string): Promise<Outcome> {
  try {
    const res = await cosmo("GET", `/v1/transactions/${encodeURIComponent(referenceNumber)}`);
    if (res.status === 404) return { state: "not_found" };
    if (res.status !== 200) return { state: "unknown", errorCode: `HTTP_${res.status}`, errorMessage: `Cosmo answered HTTP ${res.status}` };

    const body = await json(res);
    if (body.status === "COMPLETED") {
      const total = (body.pointTransactions ?? []).reduce((t: number, pt: any) => t + (toInt(pt.destinationNumberOfPoints) ?? 0), 0);
      return { state: "completed", transactionId: body.id, totalPoints: total };
    }
    if (body.status === "FAILED") {
      return { state: "failed", transactionId: body.id, errorCode: "TRANSACTION_FAILED", errorMessage: "Cosmo recorded the transaction as failed" };
    }
    return { state: "unknown", transactionId: body.id, errorCode: "UNEXPECTED_STATUS", errorMessage: `Cosmo returned transaction status ${JSON.stringify(body.status)}` };
  } catch (e) {
    return unknownOutcome(e);
  }
}

function unknownOutcome(e: unknown): Outcome {
  const err = e as Error;
  console.warn("Cosmo request ended without a definitive answer", err?.name, err?.message);
  return { state: "unknown", errorCode: (err?.name || "ERROR").toUpperCase(), errorMessage: err?.message || String(e) };
}

const toInt = (v: unknown) => (v == null || v === "" ? undefined : Math.trunc(Number(v)));

// ---------- Orders ----------

async function update(order: Order, fields: Order): Promise<Order> {
  const { data, error } = await db.from("pulse_redemptions")
    .update({ ...fields, updated_at: new Date().toISOString() })
    .eq("id", order.id).select().single();
  if (error) throw error;
  return data;
}

const settled = (o: Order) => o.status === "completed" || o.status === "failed";

async function apply(order: Order, outcome: Outcome, notFound: "resend" | "fail"): Promise<Order> {
  console.info("Cosmo answered", order.reference_number, outcome.state, outcome.errorCode ?? "");
  const now = new Date().toISOString();
  switch (outcome.state) {
    case "completed":
      return await update(order, {
        status: "completed", cosmo_transaction_id: outcome.transactionId, cosmo_total_points: outcome.totalPoints,
        error_code: null, error_message: null, finished_at: now,
      });
    case "failed":
      return await update(order, { status: "failed", error_code: outcome.errorCode, error_message: outcome.errorMessage, finished_at: now });
    case "not_found":
      return notFound === "resend"
        ? await submit(order)
        : await update(order, { status: "failed", error_code: "NOT_RECEIVED", error_message: "Cosmo has no transaction with this reference, so no points were issued", finished_at: now });
    default:
      return await update(order, { status: "unknown", error_code: outcome.errorCode, error_message: outcome.errorMessage });
  }
}

// Sends the order to Cosmo. Safe to repeat: Cosmo de-duplicates on referenceNumber.
async function submit(order: Order): Promise<Order> {
  if (settled(order)) return order;
  if (order.attempts >= MAX_ATTEMPTS) return await reconcile(order, "fail");

  const sending = await update(order, {
    status: "submitting", attempts: order.attempts + 1, submitted_at: order.submitted_at ?? new Date().toISOString(),
  });
  return await apply(sending, await issuePoints(sending), "fail");
}

async function reconcile(order: Order, notFound: "resend" | "fail"): Promise<Order> {
  if (settled(order)) return order;
  return await apply(order, await lookup(order.reference_number), notFound);
}

// The background send may have been cut off, or Cosmo may not have answered. Check again once the order has sat for a while.
async function recheckIfStale(order: Order): Promise<Order> {
  if (settled(order) || Date.now() - Date.parse(order.updated_at) < RECHECK_AFTER_MS) return order;
  try {
    return order.status === "pending" ? await submit(order) : await reconcile(order, order.attempts >= MAX_ATTEMPTS ? "fail" : "resend");
  } catch (e) {
    console.error("Recheck failed", order.reference_number, (e as Error).message);
    return order;
  }
}

const EMAIL = /^[^@\s]+@[^@\s]+\.[^@\s]+$/;
function memberEmail(v: unknown): string | null {   // optional; when given it must look like an email
  const e = String(v ?? "").trim().toLowerCase();
  if (!e) return null;
  if (e.length > 254 || !EMAIL.test(e)) throw new HttpError(422, "member_email is not a valid email address");
  return e;
}
function maskEmail(v: unknown): string | null {   // d•••@example.com, like the member number shows only its end
  const e = String(v ?? "");
  const at = e.indexOf("@");
  return at > 0 ? e.charAt(0) + "•••" + e.slice(at) : null;
}

function serialize(o: Order): Order {
  const member = String(o.member_id ?? "");
  const shown = Math.min(4, Math.floor(member.length / 2));
  return {
    id: o.id, reference_number: o.reference_number, customer_ref: o.customer_ref, bank_name: o.bank_name,
    supplier: o.supplier, partner_key: o.partner_key, partner_name: PARTNERS[o.partner_key]?.name ?? null,
    cosmo_program_id: o.cosmo_program_id, destination_points: o.destination_points, debit_points: o.debit_points,
    debit_value_subunits: o.debit_value_subunits, currency_code: o.currency_code, status: o.status,
    cosmo_transaction_id: o.cosmo_transaction_id, cosmo_total_points: o.cosmo_total_points,
    error_code: o.error_code, error_message: o.error_message, attempts: o.attempts,
    member_id: "•".repeat(member.length - shown) + member.slice(member.length - shown),
    member_email: maskEmail(o.member_email),
    submitted_at: o.submitted_at, finished_at: o.finished_at, created_at: o.created_at,
  };
}

// 12,000 demo points + points from settled purchases and rewards - points held by orders that did not fail.
async function balanceFor(customerRef: string): Promise<number> {
  const [held, earned, bonus] = await Promise.all([
    db.from("pulse_redemptions").select("debit_points").eq("customer_ref", customerRef).neq("status", "failed"),
    db.from("pulse_earnings").select("points").eq("customer_ref", customerRef),
    db.from("pulse_rewards").select("points").eq("customer_ref", customerRef),   // missions, streaks and badges completed
  ]);
  if (held.error) throw held.error;
  if (earned.error) throw earned.error;
  if (bonus.error) throw bonus.error;
  return START_POINTS + earned.data.reduce((t, r) => t + r.points, 0) + bonus.data.reduce((t, r) => t + r.points, 0) -
    held.data.reduce((t, r) => t + r.debit_points, 0);
}

async function createEarning(input: Record<string, any>): Promise<[Order, number]> {
  const customerRef = String(input.customer_ref ?? "");
  if (!CUSTOMER_REF.test(customerRef)) throw new HttpError(422, "customer_ref must be a wallet id, WALLET- followed by 16 hex characters");
  const offerId = String(input.offer_id ?? "").trim();
  if (!offerId || offerId.length > 64) throw new HttpError(422, "offer_id is required");
  const bankName = String(input.bank_name ?? "").trim() || "Nova Bank";
  if (bankName.length > 64) throw new HttpError(422, "bank_name is too long");

  const { data, error } = await db.rpc("pulse_earning_create", {
    p: { customer_ref: customerRef, offer_id: offerId, bank_name: bankName },
  });
  if (error) throw new HttpError(error.code === "P0001" ? 422 : 500, error.message);
  if (!data.replayed) console.info("Purchase in progress after Shop now", data.earning.reference, data.earning.offer_id);
  return [data.earning, data.replayed ? 200 : 201];
}

// The bank's transaction upload (LuneHub, demo): settles the open purchase for the offer, or records a settled one.
async function settleEarning(input: Record<string, any>): Promise<[Order, boolean]> {
  const customerRef = String(input.customer_ref ?? "").trim().toUpperCase();
  if (!CUSTOMER_REF.test(customerRef)) throw new HttpError(422, "customer_ref must be a wallet id, WALLET- followed by 16 hex characters");
  const offerId = String(input.offer_id ?? "").trim();
  if (!offerId || offerId.length > 64) throw new HttpError(422, "offer_id is required");
  const spend = Number(input.spend_aed);
  if (!Number.isInteger(spend) || spend < 1 || spend > 100000) throw new HttpError(422, "spend_aed must be a whole number of AED between 1 and 100,000");
  const bankName = String(input.bank_name ?? "").trim();
  if (bankName.length > 64) throw new HttpError(422, "bank_name is too long");

  const { data, error } = await db.rpc("pulse_earning_settle", {
    p: { customer_ref: customerRef, offer_id: offerId, spend_aed: String(spend), bank_name: bankName },
  });
  if (error) throw new HttpError(error.code === "P0001" ? 422 : 500, error.message);
  console.info("Bank transaction settled", data.earning.reference, data.earning.offer_id, data.earning.spend_aed, data.clicked ? "after Shop now" : "no click");
  return [data.earning, data.clicked];
}

function customerRefParam(url: URL): string | null {
  const ref = url.searchParams.get("customer_ref");
  if (!ref) return null;
  if (!CUSTOMER_REF.test(ref)) throw new HttpError(422, "customer_ref must be a wallet id, WALLET- followed by 16 hex characters");
  return ref;
}

async function createOrder(input: Record<string, any>): Promise<[Order, number]> {
  const partner = PARTNERS[String(input.partner_key)];
  if (!partner) throw new HttpError(422, `Partner ${JSON.stringify(input.partner_key)} is not available for redemption`);

  const customerRef = String(input.customer_ref ?? "");
  const memberId = String(input.member_id ?? "").trim();
  const memberMail = memberEmail(input.member_email);
  const debit = Number(input.debit_points);
  const dest = Number(input.destination_points);
  if (!CUSTOMER_REF.test(customerRef)) throw new HttpError(422, "customer_ref must be a wallet id, WALLET- followed by 16 hex characters");
  if (!memberId || memberId.length > 64) throw new HttpError(422, "member_id must be 1 to 64 characters");
  if (!Number.isInteger(debit) || debit <= 0) throw new HttpError(422, "debit_points must be a whole number above 0");
  if (!Number.isInteger(dest) || dest < 1 || dest > 100000) throw new HttpError(422, `${partner.name} accepts between 1 and 100000 points per transfer`);
  const expected = Math.round(partner.rate * debit);
  if (Math.abs(dest - expected) > 1) throw new HttpError(422, `${debit} points convert to ${expected} ${partner.name} points, not ${dest}`);

  const bankName = String(input.bank_name ?? "").trim() || "Nova Bank";
  if (bankName.length > 64) throw new HttpError(422, "bank_name is too long");

  const idem = input.idempotency_key == null ? null : String(input.idempotency_key);
  if (idem && idem.length > 64) throw new HttpError(422, "idempotency_key is too long");

  const { data, error } = await db.rpc("pulse_redemption_create", {
    p: {
      customer_ref: customerRef, idempotency_key: idem, bank_name: bankName, partner_key: input.partner_key, cosmo_program_id: partner.program,
      member_id: memberId, member_email: memberMail, debit_points: debit, destination_points: dest,
    },
  });
  if (error) throw new HttpError(error.code === "P0001" ? 422 : 500, error.message);

  const order: Order = data.order;
  if (!data.replayed) {
    console.info("Redemption order created", order.reference_number, order.partner_key);
    // @ts-ignore EdgeRuntime is a Supabase global
    EdgeRuntime.waitUntil(submit(order).catch((e) => console.error("Submit failed", order.reference_number, e.message)));
  }
  return [order, data.replayed ? 200 : 201];
}

// Which destination fields a partner needs (Cosmo's Get Program Fields), for example the member's email. Cached for 10 minutes.
const fieldsCache = new Map<string, { at: number; data: Record<string, unknown> }>();
async function programFields(partnerKey: string): Promise<Record<string, unknown>> {
  const partner = PARTNERS[partnerKey];
  if (!partner) throw new HttpError(422, `Partner ${JSON.stringify(partnerKey)} is not available for redemption`);
  const hit = fieldsCache.get(partnerKey);
  if (hit && Date.now() - hit.at < 600_000) return hit.data;
  let res: Response;
  try {
    res = await cosmo("GET", `/v1/programs/${encodeURIComponent(partner.program)}/fields`, undefined, INTERACTIVE_TIMEOUT_MS);
  } catch (e) {
    throw new HttpError(502, `Cosmo did not answer: ${(e as Error).message}`);
  }
  const body = await json(res);
  if (res.status !== 200) throw new HttpError(502, `Cosmo answered HTTP ${res.status}`);
  const data = (body.data ?? body) as Record<string, unknown>;
  fieldsCache.set(partnerKey, { at: Date.now(), data });
  return data;
}

async function validateMember(input: Record<string, any>): Promise<boolean> {
  const partner = PARTNERS[String(input.partner_key)];
  if (!partner) throw new HttpError(422, `Partner ${JSON.stringify(input.partner_key)} is not available for redemption`);
  const memberId = String(input.member_id ?? "").trim();
  if (!memberId || memberId.length > 64) throw new HttpError(422, "member_id must be 1 to 64 characters");
  const memberMail = memberEmail(input.member_email);

  let res: Response;
  try {
    res = await cosmo("POST", `/v1/programs/${encodeURIComponent(partner.program)}/validate-member`,
      memberMail ? { destinationUserId: memberId, destinationUserEmail: memberMail } : { destinationUserId: memberId }, INTERACTIVE_TIMEOUT_MS);
  } catch (e) {
    throw new HttpError(502, `Cosmo did not answer: ${(e as Error).message}`);
  }
  const body = await json(res);
  // Cosmo answers a malformed number (for example with hyphens) with 400 and isValid: false.
  // That is a "no such member" for the wallet, not an outage.
  if (res.status === 400 && body.data?.isValid === false) return false;
  if (res.status !== 200) throw new HttpError(502, `Cosmo answered HTTP ${res.status}`);
  return body.data?.isValid === true;
}

// ---------- HTTP ----------

function corsHeaders(req: Request): Record<string, string> {
  const origin = req.headers.get("Origin") ?? "";
  const headers: Record<string, string> = {
    "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
    "Access-Control-Allow-Headers": "content-type, accept, x-demo-operator-key, apikey, authorization",
    "Access-Control-Max-Age": "600",
    Vary: "Origin",
  };
  if (ALLOWED_ORIGINS.some((re) => re.test(origin))) headers["Access-Control-Allow-Origin"] = origin;
  return headers;
}

async function route(req: Request): Promise<[unknown, number]> {
  const url = new URL(req.url);
  const path = url.pathname.replace(/^.*?\/api\/demo\/v1/, "");
  const body = req.method === "POST" ? await req.json().catch(() => ({})) : {};

  if (req.method === "POST" && path === "/redemption_orders") {
    const [order, status] = await createOrder(body.redemption_order ?? {});
    return [{ order: serialize(order), balance_points: await balanceFor(order.customer_ref) }, status];
  }
  if (req.method === "GET" && path === "/redemption_orders") {
    const ref = customerRefParam(url);
    let q = db.from("pulse_redemptions").select("*").order("created_at", { ascending: false }).order("id", { ascending: false }).limit(RECENT_LIMIT);
    if (ref) q = q.eq("customer_ref", ref);
    const { data, error } = await q;
    if (error) throw error;
    const orders = await Promise.all(data.map(recheckIfStale));
    return [{ orders: orders.map(serialize), balance_points: ref ? await balanceFor(ref) : null }, 200];
  }
  const one = path.match(/^\/redemption_orders\/(\d+)$/);
  if (req.method === "GET" && one) {
    const ref = customerRefParam(url);
    let q = db.from("pulse_redemptions").select("*").eq("id", Number(one[1]));
    if (ref) q = q.eq("customer_ref", ref);
    const { data, error } = await q.maybeSingle();
    if (error) throw error;
    if (!data) throw new HttpError(404, "Order not found");
    return [{ order: serialize(await recheckIfStale(data)) }, 200];
  }
  if (req.method === "POST" && path === "/earnings") {
    const [earning, status] = await createEarning(body.earning ?? {});
    return [{ earning, replayed: status === 200, balance_points: await balanceFor(earning.customer_ref) }, status];
  }
  if (req.method === "POST" && path === "/earnings/settle") {
    const [earning, clicked] = await settleEarning(body.earning ?? {});
    return [{ earning, clicked, balance_points: await balanceFor(earning.customer_ref) }, 200];
  }
  if (req.method === "GET" && path === "/earnings") {
    const ref = customerRefParam(url);
    let q = db.from("pulse_earnings").select("*").order("created_at", { ascending: false }).limit(200);
    if (ref) q = q.eq("customer_ref", ref);
    const { data, error } = await q;
    if (error) throw error;
    return [{ earnings: data, balance_points: ref ? await balanceFor(ref) : null }, 200];
  }
  if (req.method === "POST" && path === "/game/sync") {   // progress on the bank's selected missions, streaks and badges; credits completed ones
    const customerRef = String(body.customer_ref ?? "").trim().toUpperCase();
    if (!CUSTOMER_REF.test(customerRef)) throw new HttpError(422, "customer_ref must be a wallet id, WALLET- followed by 16 hex characters");
    const bankName = String(body.bank_name ?? "").trim().slice(0, 64);
    const { data, error } = await db.rpc("pulse_game_sync", { p: { customer_ref: customerRef, bank_name: bankName } });
    if (error) throw new HttpError(error.code === "P0001" ? 422 : 500, error.message);
    for (const c of data.credited ?? []) console.info("Reward credited", c.reference, c.rule_id, c.points);
    return [{ ...data, balance_points: await balanceFor(customerRef) }, 200];
  }
  if (req.method === "GET" && path === "/customers") {   // wallet customers for LuneHub's Transaction Simulation, newest activity first
    const [e, o, a] = await Promise.all([
      db.from("pulse_earnings").select("customer_ref, bank_name, created_at").order("created_at", { ascending: false }).limit(500),
      db.from("pulse_redemptions").select("customer_ref, bank_name, created_at").order("created_at", { ascending: false }).limit(500),
      db.from("pulse_activations").select("customer, at").like("customer", "WALLET-%").order("at", { ascending: false }).limit(500),   // a new customer (?new) has only the 2 card offers switched on for them
    ]);
    for (const r of [e, o, a]) if (r.error) throw r.error;
    const by = new Map<string, { customer_ref: string; bank_name: string | null; last_at: string }>();
    const add = (ref: string, bank: string | null, at: string) => {
      if (!CUSTOMER_REF.test(ref)) return;
      const cur = by.get(ref);
      if (!cur) by.set(ref, { customer_ref: ref, bank_name: bank, last_at: at });
      else { if (at > cur.last_at) cur.last_at = at; if (!cur.bank_name && bank) cur.bank_name = bank; }
    };
    e.data!.forEach((r) => add(r.customer_ref, r.bank_name, r.created_at));
    o.data!.forEach((r) => add(r.customer_ref, r.bank_name, r.created_at));
    a.data!.forEach((r) => add(r.customer, null, r.at));   // activations are saved under Nova Bank whatever bank the wallet shows, so no bank from them
    const customers = [...by.values()].sort((x, y) => (x.last_at < y.last_at ? 1 : -1)).slice(0, 200);
    return [{ customers }, 200];
  }
  if (req.method === "GET" && path === "/rewards") {
    const ref = customerRefParam(url);
    let q = db.from("pulse_rewards").select("*").order("created_at", { ascending: false }).limit(200);
    if (ref) q = q.eq("customer_ref", ref);
    const { data, error } = await q;
    if (error) throw error;
    return [{ rewards: data }, 200];
  }
  if (req.method === "GET" && path === "/admitad/report") {
    return [await admitadReport(url), 200];
  }
  if (req.method === "GET" && path === "/cosmo/programs/fields") {
    return [{ fields: await programFields(String(url.searchParams.get("partner_key") ?? "")) }, 200];
  }
  if (req.method === "POST" && path === "/cosmo/members/validate") {
    return [{ valid: await validateMember(body.member ?? {}) }, 200];
  }
  throw new HttpError(404, "Not found");
}

// ---------- Admitad publisher reports (LuneHub Affiliate Analytics, demo meeting 14 Dec 2026) ----------
// Read-only: the "statistics" scope of the publisher API. Credentials are the ad space owner's API client
// (Admitad account -> "Show credentials"), kept as function secrets ADMITAD_CLIENT_ID and ADMITAD_CLIENT_SECRET.
const ADMITAD = "https://api.admitad.com";
const ADMITAD_CACHE_MS = 60_000;
let admitadToken: { value: string; expiresAt: number } | null = null;
const admitadCache = new Map<string, { at: number; data: unknown }>();

async function admitadAccessToken(): Promise<string> {
  if (admitadToken && admitadToken.expiresAt > Date.now() + 60_000) return admitadToken.value;
  const id = Deno.env.get("ADMITAD_CLIENT_ID") ?? "", secret = Deno.env.get("ADMITAD_CLIENT_SECRET") ?? "";
  if (!id || !secret) throw new HttpError(503, "Admitad is not connected: set ADMITAD_CLIENT_ID and ADMITAD_CLIENT_SECRET");
  const res = await fetch(`${ADMITAD}/token/`, {
    method: "POST",
    headers: { Authorization: "Basic " + btoa(`${id}:${secret}`), "Content-Type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({ grant_type: "client_credentials", client_id: id, scope: "statistics" }),
    signal: AbortSignal.timeout(TIMEOUT_MS),
  });
  const body = await res.json().catch(() => ({}));
  if (!res.ok || !body.access_token) {
    console.error("Admitad token refused", res.status, body.error ?? "", body.error_description ?? "");
    throw new HttpError(502, `Admitad refused the API credentials (${res.status}${body.error ? ", " + body.error : ""})`);
  }
  admitadToken = { value: body.access_token, expiresAt: Date.now() + (Number(body.expires_in) || 3600) * 1000 };
  return admitadToken.value;
}

async function admitadGet(path: string, params: Record<string, string>): Promise<any> {
  const res = await fetch(`${ADMITAD}${path}?${new URLSearchParams(params)}`, {
    headers: { Authorization: `Bearer ${await admitadAccessToken()}`, Accept: "application/json" },
    signal: AbortSignal.timeout(TIMEOUT_MS),
  });
  const body = await res.json().catch(() => ({}));
  if (res.status === 401) admitadToken = null;
  if (!res.ok) throw new HttpError(502, `Admitad ${path} answered ${res.status}`);
  return body;
}

const ISO_DAY = /^\d{4}-\d{2}-\d{2}$/;
const admitadDay = (iso: string) => iso.split("-").reverse().join(".");   // 2026-12-14 -> 14.12.2026

async function admitadReport(url: URL): Promise<unknown> {
  const start = url.searchParams.get("date_start") ?? "", end = url.searchParams.get("date_end") ?? "";
  if (!ISO_DAY.test(start) || !ISO_DAY.test(end) || start > end) throw new HttpError(422, "date_start and date_end must be YYYY-MM-DD, start first");
  const key = `${start}|${end}`, hit = admitadCache.get(key);
  if (hit && Date.now() - hit.at < ADMITAD_CACHE_MS) return hit.data;

  const range = { date_start: admitadDay(start), date_end: admitadDay(end) };
  const camps = await admitadGet("/statistics/campaigns/", { ...range, limit: "500", order_by: "-clicks" });
  const actions: any[] = [];
  for (let offset = 0; offset < 2000; offset += 500) {   // up to 2,000 orders
    const page = await admitadGet("/statistics/actions/", { ...range, limit: "500", offset: String(offset), order_by: "-datetime" });
    actions.push(...(page.results ?? []));
    if (!page._meta || offset + 500 >= page._meta.count) break;
  }
  const num = (v: unknown) => Number(v) || 0;
  const data = {
    source: "admitad", date_start: start, date_end: end, fetched_at: new Date().toISOString(),
    campaigns: (camps.results ?? []).map((c: any) => ({
      id: c.advcampaign_id, name: c.advcampaign_name, currency: c.currency, views: num(c.views), clicks: num(c.clicks),
      leads: num(c.leads_sum), sales: num(c.sales_sum), on_hold: num(c.payment_sum_open), confirmed: num(c.payment_sum_approved), declined: num(c.payment_sum_declined),
    })),
    actions: actions.map((a: any) => ({
      id: a.action_id, campaign_id: a.advcampaign_id, campaign: a.advcampaign_name, order_id: a.order_id, type: a.action_type,
      status: a.status, action_date: a.action_date, click_date: a.click_date, cart: num(a.cart), payment: num(a.payment),
      currency: a.currency, promocode: a.promocode ?? null, subid: a.subid ?? null,
    })),
  };
  admitadCache.set(key, { at: Date.now(), data });
  return data;
}

Deno.serve(async (req) => {
  const cors = corsHeaders(req);
  if (req.method === "OPTIONS") return new Response(null, { status: 204, headers: cors });

  let payload: unknown, status: number;
  try {
    [payload, status] = await route(req);
  } catch (e) {
    status = e instanceof HttpError ? e.status : 500;
    if (status >= 500) console.error("Request failed", req.method, new URL(req.url).pathname, (e as Error).message);
    payload = { error: status >= 500 && !(e instanceof HttpError) ? "Something went wrong" : (e as Error).message };
  }
  return new Response(JSON.stringify(payload), {
    status,
    headers: { ...cors, "Content-Type": "application/json", "Cache-Control": "no-store" },
  });
});
