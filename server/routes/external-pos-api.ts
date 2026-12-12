import { Router, Request, Response } from "express";
import { createCipheriv, createDecipheriv, createHmac, randomBytes, timingSafeEqual } from "node:crypto";
import { getServerSupabaseClient, requireAuth } from "../auth";

export const externalPosApiRouter = Router();
const MAX_SKEW_SECONDS = 300;
const MAX_BODY_BYTES = 1024 * 1024;
const MAX_ITEMS = 500;

function encryptionKey(): Buffer {
  const key = Buffer.from(process.env.OAUTH_TOKEN_ENCRYPTION_KEY || "", "base64");
  if (key.length !== 32) throw new Error("OAUTH_TOKEN_ENCRYPTION_KEY must be a base64-encoded 32-byte key.");
  return key;
}
function encryptSecret(secret: string) {
  const nonce = randomBytes(12);
  const cipher = createCipheriv("aes-256-gcm", encryptionKey(), nonce);
  const ciphertext = Buffer.concat([cipher.update(secret, "utf8"), cipher.final()]);
  return { secret_ciphertext: ciphertext.toString("base64"), secret_nonce: nonce.toString("base64"), secret_tag: cipher.getAuthTag().toString("base64") };
}
function decryptSecret(record: any): string {
  const decipher = createDecipheriv("aes-256-gcm", encryptionKey(), Buffer.from(record.secret_nonce, "base64"));
  decipher.setAuthTag(Buffer.from(record.secret_tag, "base64"));
  return Buffer.concat([decipher.update(Buffer.from(record.secret_ciphertext, "base64")), decipher.final()]).toString("utf8");
}
function safeEqualHex(left: string, right: string): boolean {
  if (!/^[a-f0-9]{64}$/i.test(left) || !/^[a-f0-9]{64}$/i.test(right)) return false;
  return timingSafeEqual(Buffer.from(left, "hex"), Buffer.from(right, "hex"));
}
function validMoney(value: unknown): value is number {
  return typeof value === "number" && Number.isFinite(value) && value >= 0 && value <= 1_000_000_000;
}
function validPositive(value: unknown): value is number {
  return typeof value === "number" && Number.isFinite(value) && value > 0 && value <= 1_000_000;
}

/** Owner/admin rotates a connection secret. Plaintext is returned once; only AES-GCM ciphertext is stored. */
externalPosApiRouter.post(
  "/connections/:connectionId/rotate-secret",
  requireAuth({ allowedRoles: ["owner", "admin"] }),
  async (req: Request, res: Response) => {
    const db = getServerSupabaseClient();
    const businessId = req.auth?.businessId;
    const connectionId = req.params.connectionId;
    if (!db || !businessId) return res.status(503).json({ code: "DATABASE_UNAVAILABLE" });

    const { data: connection, error: lookupError } = await db
      .from("external_pos_connections").select("id,status")
      .eq("id", connectionId).eq("business_id", businessId).maybeSingle();
    if (lookupError) return res.status(500).json({ code: "CONNECTION_LOOKUP_FAILED" });
    if (!connection) return res.status(404).json({ code: "CONNECTION_NOT_FOUND" });
    if (["revoked", "error"].includes(String(connection.status).toLowerCase())) {
      return res.status(409).json({ code: "CONNECTION_DISABLED" });
    }

    let encrypted: ReturnType<typeof encryptSecret>;
    try { encrypted = encryptSecret(randomBytes(32).toString("hex")); }
    catch { return res.status(503).json({ code: "SECRET_ENCRYPTION_UNAVAILABLE" }); }
    const secret = decryptSecret(encrypted);
    const { error } = await db.from("external_pos_api_secrets").upsert({
      connection_id: connectionId, ...encrypted, rotated_at: new Date().toISOString(),
    }, { onConflict: "connection_id" });
    if (error) return res.status(500).json({ code: "SECRET_ROTATION_FAILED" });

    return res.status(201).json({
      success: true, connectionId, secret,
      warning: "Copy this secret now. It will not be shown again.",
      signature: 'HMAC-SHA256(timestamp + "." + raw JSON body), header format sha256=<hex>',
    });
  }
);

/** Provider-neutral signed webhook receiver. Tenant and outlet are resolved from server-side mappings. */
externalPosApiRouter.post("/v1/sales", async (req: Request, res: Response) => {
  const db = getServerSupabaseClient();
  if (!db) return res.status(503).json({ code: "DATABASE_UNAVAILABLE" });

  const connectionId = String(req.header("X-BD-Connection-Id") || "");
  const timestamp = String(req.header("X-BD-Timestamp") || "");
  const eventId = String(req.header("X-BD-Event-Id") || "");
  const signature = String(req.header("X-BD-Signature") || "");
  const rawBody: Buffer | undefined = (req as any).rawBody;

  if (!connectionId || !eventId || eventId.length > 200 || !/^\d{10}$/.test(timestamp) || !/^sha256=[a-f0-9]{64}$/i.test(signature)) {
    return res.status(401).json({ code: "SIGNATURE_HEADERS_REQUIRED" });
  }
  if (!rawBody || rawBody.length === 0 || rawBody.length > MAX_BODY_BYTES) return res.status(413).json({ code: "INVALID_BODY_SIZE" });
  if (Math.abs(Math.floor(Date.now() / 1000) - Number(timestamp)) > MAX_SKEW_SECONDS) return res.status(401).json({ code: "STALE_TIMESTAMP" });

  const { data: connection, error: connectionError } = await db.from("external_pos_connections")
    .select("id,business_id,status,provider_key,external_account_id")
    .eq("id", connectionId).maybeSingle();
  if (connectionError || !connection) return res.status(401).json({ code: "UNKNOWN_CONNECTION" });
  if (["revoked", "error"].includes(String(connection.status).toLowerCase())) return res.status(403).json({ code: "CONNECTION_DISABLED" });

  const { data: secretRecord, error: secretError } = await db.from("external_pos_api_secrets")
    .select("secret_ciphertext,secret_nonce,secret_tag").eq("connection_id", connectionId).maybeSingle();
  if (secretError || !secretRecord) return res.status(401).json({ code: "CONNECTION_SECRET_NOT_CONFIGURED" });

  let connectionSecret: string;
  try { connectionSecret = decryptSecret(secretRecord); }
  catch { return res.status(503).json({ code: "CONNECTION_SECRET_UNAVAILABLE" }); }
  const expected = createHmac("sha256", connectionSecret).update(timestamp + ".").update(rawBody).digest("hex");
  if (!safeEqualHex(expected, signature.slice(7))) return res.status(401).json({ code: "INVALID_SIGNATURE" });

  let payload: any;
  try { payload = JSON.parse(rawBody.toString("utf8")); }
  catch { return res.status(400).json({ code: "INVALID_JSON" }); }

  const sale = payload?.sale;
  const externalSaleId = String(sale?.external_sale_id || "").trim();
  const occurredAt = payload?.occurred_at;
  if (payload?.schema_version !== "1.0" || payload?.event_type !== "sale.created" ||
      payload?.event_id !== eventId || !externalSaleId || externalSaleId.length > 200 ||
      !occurredAt || Number.isNaN(Date.parse(occurredAt)) || !validMoney(sale?.total)) {
    return res.status(422).json({ code: "INVALID_SALE_ENVELOPE" });
  }
  if (connection.external_account_id && payload.provider_account_id &&
      String(connection.external_account_id) !== String(payload.provider_account_id)) {
    return res.status(403).json({ code: "PROVIDER_ACCOUNT_MISMATCH" });
  }

  const currency = String(sale.currency || "INR").toUpperCase();
  if (!/^[A-Z]{3}$/.test(currency)) return res.status(422).json({ code: "INVALID_CURRENCY" });
  const subtotal = sale.subtotal === undefined ? sale.total : sale.subtotal;
  const discount = sale.discount === undefined ? 0 : sale.discount;
  const tax = sale.tax === undefined ? 0 : sale.tax;
  if (![subtotal, discount, tax].every(validMoney)) return res.status(422).json({ code: "INVALID_MONEY_FIELDS" });

  const items = sale.items;
  if (!Array.isArray(items) || items.length < 1 || items.length > MAX_ITEMS) return res.status(422).json({ code: "INVALID_ITEMS" });
  let itemTotal = 0;
  for (const item of items) {
    const quantity = item?.quantity;
    const unitPrice = item?.unit_price;
    const itemDiscount = item?.discount === undefined ? 0 : item.discount;
    const taxAmount = item?.tax_amount === undefined ? 0 : item.tax_amount;
    if (typeof item?.name !== "string" || !item.name.trim() || item.name.length > 200 ||
        !validPositive(quantity) || !validMoney(unitPrice) || !validMoney(itemDiscount) || !validMoney(taxAmount) ||
        itemDiscount > quantity * unitPrice) return res.status(422).json({ code: "INVALID_ITEM_LINE" });
    itemTotal += quantity * unitPrice - itemDiscount + taxAmount;
  }
  if (Math.abs(itemTotal - sale.total) > 0.02) return res.status(422).json({ code: "ITEM_TOTAL_MISMATCH" });

  const externalOutletId = String(payload.outlet_external_id || "").trim();
  if (!externalOutletId || externalOutletId.length > 200) return res.status(422).json({ code: "OUTLET_MAPPING_REQUIRED" });
  const { data: outletMapping, error: outletError } = await db.from("external_pos_outlet_mappings")
    .select("outlet_id,mapping_status").eq("business_id", connection.business_id)
    .eq("connection_id", connection.id).eq("external_location_id", externalOutletId).maybeSingle();
  if (outletError) return res.status(500).json({ code: "OUTLET_MAPPING_LOOKUP_FAILED" });
  if (!outletMapping || outletMapping.mapping_status !== "verified") return res.status(422).json({ code: "OUTLET_NOT_VERIFIED" });

  const eventReceipt = await db.from("external_pos_webhook_events").insert({
    connection_id: connection.id, event_id: eventId,
  }).select("id").single();
  if (eventReceipt.error?.code === "23505") return res.status(200).json({ accepted: true, duplicate: true, event_id: eventId, status: "already_received" });
  if (eventReceipt.error || !eventReceipt.data) return res.status(500).json({ code: "EVENT_RECEIPT_FAILED" });

  const batch = await db.from("external_pos_import_batches").insert({
    business_id: connection.business_id, connection_id: connection.id,
    source_type: "webhook", status: "received", received_count: 1,
  }).select("id").single();
  if (batch.error || !batch.data) {
    await db.from("external_pos_webhook_events").delete().eq("id", eventReceipt.data.id);
    return res.status(500).json({ code: "BATCH_CREATE_FAILED" });
  }

  const customer = sale.customer || {};
  const phone = typeof customer.phone === "string" ? customer.phone.replace(/[^\d+]/g, "").slice(0, 20) : null;
  const inbox = await db.from("external_pos_sales_inbox").insert({
    business_id: connection.business_id, connection_id: connection.id, batch_id: batch.data.id,
    external_sale_id: externalSaleId, external_outlet_id: externalOutletId,
    external_ordered_at: new Date(occurredAt).toISOString(), currency,
    subtotal, discount, tax, total: sale.total,
    payment_method: typeof sale.payment_method === "string" ? sale.payment_method.slice(0, 80) : null,
    payment_status: typeof sale.payment_status === "string" ? sale.payment_status.slice(0, 40) : null,
    raw_payload: payload, reconciliation_status: "unreviewed",
    customer_name: typeof customer.name === "string" ? customer.name.slice(0, 160) : null,
    customer_phone: phone,
  }).select("id").single();

  if (inbox.error) {
    await db.from("external_pos_import_batches").update({
      status: "failed", rejected_count: 1,
      error_summary: [{ code: inbox.error.code || "INBOX_INSERT_FAILED" }],
      completed_at: new Date().toISOString(),
    }).eq("id", batch.data.id);
    if (inbox.error.code === "23505") return res.status(200).json({ accepted: true, duplicate: true, event_id: eventId, status: "already_received" });
    await db.from("external_pos_webhook_events").delete().eq("id", eventReceipt.data.id);
    return res.status(500).json({ code: "INBOX_INSERT_FAILED" });
  }

  await db.from("external_pos_import_batches").update({
    status: "completed", inserted_count: 1, completed_at: new Date().toISOString(),
  }).eq("id", batch.data.id);

  return res.status(202).json({
    accepted: true, event_id: eventId, inbox_id: inbox.data.id, status: "received",
    note: "Awaiting review; not yet counted as verified revenue.",
  });
});
