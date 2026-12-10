# Business Doctor AI — Generic External POS API Contract

Status: integration contract / implementation target. This document does not claim that provider adapters or live sync are deployed.

## Design

Every POS provider adapter maps its payload into one provider-neutral event. The backend must authenticate the provider connection, validate the tenant/outlet mapping, normalize the sale, and write it to `external_pos_sales_inbox`. Imported records remain unverified until reconciliation; never count them as canonical revenue merely because a webhook was received.

## Endpoint target

`POST /api/integrations/external-pos/v1/sales`

Headers:
- `X-BD-Connection-Id`: opaque connection identifier
- `X-BD-Timestamp`: Unix timestamp in seconds
- `X-BD-Event-Id`: provider-unique event identifier
- `X-BD-Signature`: `sha256=<hex HMAC-SHA256(timestamp + "." + raw_request_body, connection_secret)>`
- `Content-Type: application/json`

The connection secret must be generated server-side, shown once, stored hashed/encrypted as appropriate, and never returned by list/read APIs. Reject unsigned requests, stale timestamps (5-minute default), replayed event IDs, unknown/disabled connections, and payloads that exceed configured limits. Verify HMAC using constant-time comparison against the exact raw request bytes.

## Canonical event envelope

```json
{
  "schema_version": "1.0",
  "event_type": "sale.created",
  "event_id": "provider-event-unique-id",
  "occurred_at": "2026-12-10T12:00:00.000Z",
  "provider": "generic",
  "provider_account_id": "store-123",
  "outlet_external_id": "branch-01",
  "sale": {
    "external_sale_id": "INV-1001",
    "currency": "INR",
    "subtotal": 1000,
    "discount": 50,
    "tax": 0,
    "total": 950,
    "payment_method": "UPI",
    "payment_status": "paid",
    "customer": {
      "name": "Optional",
      "phone": "919876543210",
      "marketing_opt_in": false,
      "marketing_consent_at": null,
      "marketing_consent_source": null
    },
    "items": [
      {
        "external_item_id": "SKU-1",
        "name": "Item",
        "quantity": 1,
        "unit_price": 1000,
        "discount": 50,
        "tax_rate": null,
        "tax_amount": 0
      }
    ]
  }
}
```

## Validation and safety

- Tenant identity comes only from the server-side connection record, never from caller-supplied business IDs.
- Resolve outlet using the connection's authorized outlet mapping; reject unknown or cross-business outlets.
- Require stable provider sale IDs. Enforce idempotency on (connection_id, external_sale_id); event IDs are also replay-protected.
- Validate finite non-negative monetary values, currency, ISO-8601 timestamps, item totals, quantities and phone normalization. Preserve source payload and validation errors for audit.
- Do not silently manufacture GST rates, tax IDs, customer identities, or payment status.
- Imported customer records default to `whatsapp_bill_opt_in=false` and `marketing_opt_in=false`. Consent can be enabled only from an explicit, timestamped, auditable source record.
- A webhook receipt is not a reconciled sale. Keep states distinct: received, needs_review, matched, ignored, failed.
- Retry transient database failures safely with idempotency. Return a stable event receipt ID.
- Never create a Native POS order from an external sale unless an authorized reconciliation action explicitly requests it.

## Response shape

Accepted: HTTP 202 with `{ "accepted": true, "event_id": "...", "inbox_id": "...", "status": "received" }`.
Duplicate: HTTP 200 with `{ "accepted": true, "duplicate": true, "event_id": "...", "status": "already_received" }`.
Validation/auth errors: 4xx with a stable machine-readable `code`; transient server errors: 5xx.

## Provider adapters

Each adapter implements:
1. Provider authentication / webhook signature verification.
2. Provider payload -> canonical envelope mapping.
3. Outlet and item mapping.
4. Pagination/backfill cursor for pull APIs, where available.
5. Retry/backoff and provider rate-limit handling.
6. Health state and last successful sync timestamp.

CSV/XLSX import remains a supported fallback, not proof of live API connectivity.
