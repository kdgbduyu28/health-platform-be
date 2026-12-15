// Sends one queued text message (public.sms_outbox) through Semaphore.
//
// Called by the database (private.post_sms, over pg_net) with
// { "sms_id": "…" } and the shared secret in x-sms-secret. Deployed with
// --no-verify-jwt: the secret, not a user's JWT, authorises it. Reads and
// writes the outbox with the service role.
//
// Secrets (supabase secrets set …):
//   SMS_WEBHOOK_SECRET      the same value as the Vault secret sms_webhook_secret
//   SEMAPHORE_API_KEY       from semaphore.co → Account → API
//   SEMAPHORE_SENDER_NAME   optional: the account's approved sender name, used
//                           when the clinic has none of its own
//
// Booking codes go through Semaphore's priority route, which skips the
// queue (2 credits instead of 1); reminders through the normal one.
// Semaphore drops messages that start with "TEST", so none of ours do.
import { createClient } from "npm:@supabase/supabase-js@2";

const env = (name: string): string => {
  const value = Deno.env.get(name);
  if (!value) throw new Error(`missing secret ${name}`);
  return value;
};

const db = createClient(env("SUPABASE_URL"), env("SUPABASE_SERVICE_ROLE_KEY"), {
  auth: { persistSession: false },
});

/** Constant-time, so the secret cannot be guessed a byte at a time. */
function sameSecret(given: string | null, expected: string): boolean {
  if (given === null || given.length !== expected.length) return false;
  let diff = 0;
  for (let i = 0; i < given.length; i++) {
    diff |= given.charCodeAt(i) ^ expected.charCodeAt(i);
  }
  return diff === 0;
}

type Outcome = { status: "sent"; providerId: string } | { status: "failed"; error: string };

async function sendViaSemaphore(
  phone: string,
  message: string,
  priority: boolean,
  senderName: string | null,
): Promise<Outcome> {
  const apiKey = Deno.env.get("SEMAPHORE_API_KEY");
  if (!apiKey) return { status: "failed", error: "Text messages are not set up on this platform yet." };

  const form = new URLSearchParams({ apikey: apiKey, number: phone, message });
  if (senderName) form.set("sendername", senderName);

  const url = `https://api.semaphore.co/api/v4/${priority ? "priority" : "messages"}`;
  let res: Response;
  try {
    res = await fetch(url, { method: "POST", body: form });
  } catch (e) {
    return { status: "failed", error: `Could not reach Semaphore: ${(e as Error).message}` };
  }
  const text = await res.text();
  let body: unknown = null;
  try {
    body = JSON.parse(text);
  } catch {
    // Left as null: reported below with the raw text.
  }
  // Success is an array with one entry per recipient.
  if (res.ok && Array.isArray(body) && body.length > 0) {
    const first = body[0] as { message_id?: number | string; status?: string };
    if (first.status && /fail|refund/i.test(first.status)) {
      return { status: "failed", error: `Semaphore: ${first.status}` };
    }
    return { status: "sent", providerId: String(first.message_id ?? "") };
  }
  // Errors come back as { field: ["reason"] } or a message string.
  const reason = body && typeof body === "object"
    ? Object.values(body as Record<string, unknown>).flat().join(" ")
    : text.slice(0, 200);
  return { status: "failed", error: `Semaphore ${res.status}: ${reason || "no reason given"}` };
}

Deno.serve(async (req) => {
  if (req.method !== "POST") return new Response("method not allowed", { status: 405 });
  if (!sameSecret(req.headers.get("x-sms-secret"), env("SMS_WEBHOOK_SECRET"))) {
    return new Response("unauthorized", { status: 401 });
  }

  let id: unknown;
  try {
    ({ sms_id: id } = await req.json());
  } catch {
    return new Response("bad request", { status: 400 });
  }
  if (typeof id !== "string") return new Response("bad request", { status: 400 });

  // Claim it, so a retry running at the same time does not send it twice.
  const { data: claimed, error } = await db
    .from("sms_outbox")
    .update({ status: "sending" })
    .eq("id", id)
    .in("status", ["queued", "failed", "sending"])
    .select("id, clinic_id, kind, phone, body, attempts, clinic:clinics(sms_sender_name)")
    .maybeSingle();
  if (error) return new Response(error.message, { status: 500 });
  if (!claimed) return Response.json({ sent: false, reason: "already sent or gone" });

  // A many-to-one embed: one object at runtime, though untyped clients call it a list.
  const clinic = claimed.clinic as unknown as { sms_sender_name: string | null } | null;
  const sender = clinic?.sms_sender_name ?? Deno.env.get("SEMAPHORE_SENDER_NAME") ?? null;
  const outcome = await sendViaSemaphore(claimed.phone, claimed.body, claimed.kind === "booking_code", sender);

  const now = new Date().toISOString();
  const { error: saveError } = await db
    .from("sms_outbox")
    .update(
      outcome.status === "sent"
        ? { status: "sent", provider_id: outcome.providerId, sent_at: now, error: null, attempts: claimed.attempts + 1 }
        : { status: "failed", error: outcome.error, attempts: claimed.attempts + 1 },
    )
    .eq("id", claimed.id);
  if (saveError) console.error("could not record the outcome", saveError.message);
  if (outcome.status === "failed") console.error(`text ${claimed.id} failed: ${outcome.error}`);

  return Response.json({ sent: outcome.status === "sent" });
});
