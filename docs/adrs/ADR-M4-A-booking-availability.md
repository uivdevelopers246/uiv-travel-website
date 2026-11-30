# ADR-M4-A: Booking & Availability Module

**Status:** Accepted  
**Milestone:** M4 — Booking & Availability  
**Date:** 2026-03-28 (updated 2026-04-08)  
**Deciders:** UIV Travel development team  

**Related ADRs**

- **[ADR-M4-B: Shopping Cart & Checkout](./ADR-M4-B-shopping-cart-and-checkout.md)** — authenticated cart, `orders`, Stripe Checkout Session, **creation of `activity_bookings` after payment** (webhook), **`cancel_activity_bookings_for_order`** (service-role rollback when fulfillment fails after charge), order-level Stripe IDs, merge rules, refund-on-full-failure.
- **[ADR-M4-C: Pending-approval checkout & payment on confirmation](./ADR-M4-C-pending-approval-checkout-and-payment.md)** — **pending approval before charge**, SetupIntent, SLA, **strict capacity** (`pending_approval` + `confirmed`); **amends** booking-creation and capacity rules here when implemented.
- **[ADR-M4-D: Accommodation Bookings](./ADR-M4-D-accommodation-bookings.md)** — Phase 2 date-range stays, `accommodation_bookings`, flat nightly pricing, M4-C parity, settlement across both booking tables.

---

## Context

UIV Travel requires a booking system that allows public users to reserve spots on vendor-listed activities. The system must support:

- Multiple users booking into the same time slot (e.g. a catamaran cruise with 20 spots)
- Vendor-managed availability windows derived from activity duration
- Overbooking prevention under concurrent booking attempts
- **Checkout and payment at the order level** (Stripe Checkout Session for one or more cart lines); **`activity_bookings` rows are created only after successful payment** via webhook — see ADR-M4-B
- Commission retention (10% to platform, 90% to operator) managed externally via bank accounts for MVP

The payment document specifies two flows: a **Full Payment (MVP)** option where users pay **100% upfront** via Stripe, and a **Deposit option (post-MVP)** where users pay 25% upfront and the remaining 75% is auto-charged two weeks before the activity date.

---

## Decision

Implement a native slot-based availability system using two new tables: `availability_slots` and `activity_bookings`. The table is named `activity_bookings` (not `bookings`) to make clear that accommodation bookings — a distinct booking model planned for M4 Phase 2 — will live in a separate `accommodation_bookings` table rather than sharing this one.

Capacity enforcement uses **Option B: computed capacity** — `booked_count` is derived at query time from the `activity_bookings` table rather than maintained as a stored column on the slot.

Overbooking is prevented via a `FOR UPDATE` row lock on the slot inside **`create_activity_booking_after_payment`**, which performs capacity check and **`INSERT` in one transaction**, plus `CHECK` constraints on `activity_bookings`.

The deposit payment option is explicitly out of scope for MVP and deferred to a post-launch milestone.

**Cart vs capacity:** Items in the **shopping cart do not reserve capacity** (ADR-M4-B). Only rows in `activity_bookings` with qualifying statuses count toward slot capacity — in MVP, effectively **`confirmed`** bookings created after payment.

**DB rule for booking creation:** **`authenticated` has SELECT-only table access** on `activity_bookings`, including admin sessions. New rows are inserted only by the **Stripe webhook** or other authorized server paths using the **service role** client, which bypasses RLS. The legacy admin `FOR ALL` policy does not grant table write privileges. This matches “paid checkout only” at the database boundary; ordinary users cannot mint bookings without going through payment fulfillment.

---

## System Design

### Tables

#### `availability_slots`

Vendor-created time windows for a specific activity. Each slot has a fixed start time, an end time derived from `activity.duration_hours`, and a maximum capacity.

```sql
create table public.availability_slots (
  id            uuid primary key default gen_random_uuid(),
  activity_id   uuid not null references public.activities(id) on delete cascade,
  vendor_id     uuid not null references public.vendors(id) on delete cascade,
  starts_at     timestamptz not null,
  ends_at       timestamptz not null,  -- computed server-side: starts_at + duration_hours
  max_capacity  integer not null check (max_capacity > 0),
  is_cancelled  boolean not null default false,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now(),

  constraint ends_after_starts check (ends_at > starts_at)
);

create index idx_slots_activity_starts
  on availability_slots(activity_id, starts_at)
  where is_cancelled = false;
```

`vendor_id` is denormalized from the activity for simpler RLS policies and vendor dashboard queries.  
`ends_at` is stored (not computed at query time) to make availability display and overlap queries straightforward.  
`booked_count` is intentionally absent — this is the core of the Option B decision (see Alternatives Considered).

#### `activity_bookings`

A single confirmed or in-progress reservation by a user for a specific activity slot. Named `activity_bookings` to distinguish it from the future `accommodation_bookings` table, which will use a different availability model (date-range based rather than slot-based).

```sql
create table public.activity_bookings (
  id                        uuid primary key default gen_random_uuid(),
  slot_id                   uuid not null references public.availability_slots(id) on delete restrict,
  activity_id               uuid not null references public.activities(id) on delete restrict,
  user_id                   uuid not null references auth.users(id) on delete restrict,
  vendor_id                 uuid not null references public.vendors(id) on delete restrict,

  -- Checkout aggregate; set when booking is created from a paid order (ADR-M4-B)
  order_id                  uuid references public.orders(id) on delete restrict,

  status                    text not null default 'confirmed'
                            check (status in (
                              'confirmed',
                              'cancelled',
                              'completed'
                            )),

  participants              integer not null check (participants >= 1),

  -- Immutable snapshot at row creation (never re-read from activity); see ADR-M4-B for cart snapshot vs ledger
  unit_price_cents          integer not null,
  subtotal_cents            integer not null,
  discount_cents            integer not null default 0,  -- MVP: always 0; reserved for future promotions/coupons
  total_cents               integer not null,

  created_at                timestamptz not null default now(),
  updated_at                timestamptz not null default now()
);

create index idx_activity_bookings_slot_status
  on activity_bookings(slot_id, status)
  where status = 'confirmed';

create index idx_activity_bookings_order_id on activity_bookings(order_id);

create index idx_activity_bookings_user_id on activity_bookings(user_id);
create index idx_activity_bookings_vendor_id on activity_bookings(vendor_id);
```

`activity_id` and `vendor_id` are denormalized from the slot for query simplicity and RLS.  
`order_id` links the booking to the paid checkout (ADR-M4-B). **Stripe identifiers live on `orders`**, not on each booking row for MVP.

Prices are snapshotted at **booking row creation** (webhook time). The vendor can change their activity price without affecting existing bookings. **Cart lines** also store a snapshot at add-to-cart (ADR-M4-B).

### Status Machine

MVP inserts bookings as **`confirmed`** immediately after successful payment (single transactional path from webhook). There is no long-lived `pending_payment` row for the happy path.

```
confirmed       → cancelled   (user or vendor cancels; admin handles edge cases)
confirmed       → completed   (admin marks after activity executes; triggers payout eligibility)
```

Status transitions happen only in the service layer. No direct client writes to `status`.

### Capacity enforcement RPC (`create_activity_booking_after_payment`)

Canonical SQL lives in `supabase/migrations/20260403120300_reserve_slot_capacity_rpc.sql`. **`create_activity_booking_after_payment`** is `SECURITY DEFINER`, returns the inserted `activity_bookings` row, and **`grant execute` is limited to `service_role`** (it inserts rows; it must not be callable by ordinary `authenticated` clients).

In one transaction it: locks the slot (`FOR UPDATE`), computes the sum of **`confirmed`** participants for that slot, verifies `p_activity_id` / `p_vendor_id` match the slot (defense in depth), rejects if over capacity or slot missing/cancelled, then **`INSERT`s** the booking. That removes the race between a separate “check capacity” RPC and a later `INSERT` that could each commit independently.

`v_current_booked` reads the live sum at the moment the function runs, while the slot row stays locked until the insert commits — concurrent payers serialize on the same slot. No `booked_count` column exists (Option B).

### Promotional discounts (MVP)

**No discount or coupon logic in MVP** — `discount_cents` on `activity_bookings` (and order/cart line discount fields in ADR-M4-B) remains **0**. The columns are retained so future promotions do not require a breaking schema change.

### Slot Cancellation Rule (MVP)

Cancelling a slot where `booked_count > 0` (computed) is blocked at the API layer for MVP. Vendors must contact the admin to handle the edge case manually. This avoids building a cancellation notification and refund flow in M4.

---

## RLS Policies

### `availability_slots`

```sql
-- Public can view open slots for published activities
create policy "public_view_slots" on availability_slots
  for select using (is_cancelled = false);

-- Vendors manage their own slots
create policy "vendors_manage_own_slots" on availability_slots
  for all to authenticated
  using (vendor_id = (select id from vendors where owner_user_id = auth.uid()))
  with check (vendor_id = (select id from vendors where owner_user_id = auth.uid()));

-- Admins manage all
create policy "admins_all_slots" on availability_slots
  for all to authenticated
  using (is_site_admin())
  with check (is_site_admin());
```

### `activity_bookings`

```sql
-- Users see their own bookings
create policy "users_select_own" on activity_bookings
  for select to authenticated using (user_id = auth.uid());

-- Authenticated has SELECT-only table grants. Inserts are performed by:
--   - Stripe webhook (service role; bypasses RLS) after successful payment — see ADR-M4-B
--   - Authorized administrative server paths using the service role
-- Cart and checkout APIs must not insert into activity_bookings as the end user.

-- Vendors see bookings on their activities
create policy "vendors_select_own_activity_bookings" on activity_bookings
  for select to authenticated
  using (vendor_id = (select id from vendors where owner_user_id = auth.uid()));

-- Legacy admin row filter; table grants still prevent authenticated writes
create policy "admins_all_bookings" on activity_bookings
  for all to authenticated
  using (is_site_admin()) with check (is_site_admin());
```

**User cancel:** Authenticated clients cannot update booking rows directly. They cancel via the **`cancel_activity_booking`** `SECURITY DEFINER` RPC (sets `status` to `cancelled` for their own `confirmed` row only). Other status transitions use authorized service-role server paths as documented in ADR-M4-B. Admin completion verifies the caller’s admin role before updating with the service-role client.

**Fulfillment rollback (ADR-M4-B):** When the Stripe webhook partially inserts bookings and must **fail the whole order**, **`cancel_activity_booking`** is insufficient (it is scoped to the **caller's** row). **`cancel_activity_bookings_for_order(p_order_id)`** — `SECURITY DEFINER`, **`service_role` execute only** — cancels **`confirmed`** rows for that **`order_id`**. Canonical definition and usage are in [ADR-M4-B](./ADR-M4-shopping-cart-and-checkout.md).

---

## API Routes

### Availability Slots

| Method | Route | Auth | Description |
|--------|-------|------|-------------|
| `GET` | `/api/activities/[id]/slots` | Public | List upcoming, open slots for a published activity. Returns only slots where `starts_at > now()` and computed remaining capacity > 0. |
| `POST` | `/api/activities/[id]/slots` | Vendor | Create a slot. Body: `{ starts_at, max_capacity }`. `ends_at` computed server-side from `activity.duration_hours`. |
| `GET` | `/api/activities/[id]/slots/manage` | Vendor | Full slot list for the vendor's own activity — all statuses, all dates. Used in the vendor management UI. |
| `PATCH` | `/api/activities/[id]/slots/[slotId]` | Vendor | Update a slot. Blocked if any active bookings exist on the slot. |
| `DELETE` | `/api/activities/[id]/slots/[slotId]` | Vendor | Cancel a slot (`is_cancelled = true`). Blocked if computed `booked_count > 0`. Hard deletes are never used. |

**Public list capacity (RLS):** `listPublicSlotsForActivity` in `lib/slots/service.ts` sums confirmed `participants` on `activity_bookings`. **Anonymous** roles have no `SELECT` policy on that table today, so unauthenticated callers may see **remaining capacity overstated** until an anon-safe aggregate (policy/RPC/view) exists. Authenticated users get accurate sums where RLS permits.

### Activity Bookings

| Method | Route | Auth | Description |
|--------|-------|------|-------------|
| `GET` | `/api/activity-bookings` | Authenticated (not guest) | Lists **only the current user’s bookings as a customer** (`user_id` = session), including when the caller is also vendor or admin. Query: optional `status` (`confirmed` \| `cancelled` \| `completed`), `limit` (default 20, max 100), `offset`. Response: JSON array of **`activity_bookings` rows** (no embedded slot/activity/order joins in MVP). |
| `GET` | `/api/activity-bookings/[id]` | Authenticated (not guest) | Single booking. **RLS** allows the booking owner, the activity’s vendor owner, or site admin. Response: one **`activity_bookings` row**. |
| `POST` | `/api/activity-bookings/[id]/cancel` | Authenticated (not guest) | Cancels via `cancel_activity_booking` RPC (`confirmed` → `cancelled` for caller’s own row). Success: `{ ok: true }`. Bundled DB error (not found / not owned / not cancellable) → **400**. |

**Creation path:** New bookings are **not** created via a public `POST /api/activity-bookings` in the MVP flow. They are created from the **Stripe webhook** after payment (ADR-M4-B), optionally preceded by a **“Book now”** UX that adds a line to the cart or starts checkout. **Table grants enforce this:** `authenticated` has **no** `INSERT` on `activity_bookings`; the webhook uses the **service role**. **Admin/support** creation (if ever needed) must verify the caller’s authority and use a service-role server client.

### Stripe Webhook

| Method | Route | Auth | Description |
|--------|-------|------|-------------|
| `POST` | `/api/webhooks/stripe` | None (signature verified) | See **ADR-M4-B**. Verifies `stripe-signature`. On **`checkout.session.completed`** with paid status, **idempotently** creates `activity_bookings` via **`create_activity_booking_after_payment`** per line (sequential; atomic capacity + insert per line). On fulfillment failure after charge: **`cancel_activity_bookings_for_order`**, **refund full order** (MVP policy). |

### Shopping cart & checkout

Cart, `orders`, and Checkout Session creation are defined in **[ADR-M4-B](./ADR-M4-shopping-cart-and-checkout.md)** (`/api/cart`, `/api/checkout`, etc.).

### Vendor Dashboard

| Method | Route | Auth | Description |
|--------|-------|------|-------------|
| `GET` | `/api/vendor/activity-bookings` | **`vendor` role only** (`getUserRole`); 403 if not linked to a vendor | Bookings for the caller’s vendor (`vendor_id`). Query: optional `status`, `activityId`, `orderId`, `limit`, `offset` (same pagination rules as consumer list). Response: JSON array of **`activity_bookings` rows**. **Date range** filtering (ADR aspirational) is **not** implemented yet. |
| `GET` | `/api/vendor/activity-bookings/[id]` | **`vendor` role only** | Same **`activity_bookings` row** shape as the consumer detail route; RLS ensures the booking belongs to the vendor. Admins use the admin routes below. |

### Admin

| Method | Route | Auth | Description |
|--------|-------|------|-------------|
| `GET` | `/api/admin/activity-bookings` | Admin | Lists bookings with optional filters: `userId`, `vendorId`, `activityId`, `slotId`, `orderId`, `status`, plus `limit` / `offset`. Response: JSON array of **`activity_bookings` rows**. |
| `PATCH` | `/api/admin/activity-bookings/[id]` | Admin | **MVP body must be exactly** `{ "status": "completed" }` (marks payout-eligible / completed). Other transitions can be documented when added. |

**MVP vs richer UI:** The ADR originally mentioned joins (slot, activity, order) and extra vendor display fields. The implemented API returns **table rows only**; the UI can fetch related entities separately. Optional **date range** filters for vendor list can be added later (e.g. filter by slot `starts_at` or booking `created_at`).

---

## Files to Add

### Migrations

```
supabase/migrations/
  YYYYMMDD_create_orders.sql              -- ADR-M4-B: may precede activity_bookings if FK from bookings → orders
  YYYYMMDD_create_cart_lines.sql          -- ADR-M4-B
  YYYYMMDD_create_availability_slots.sql
  YYYYMMDD_create_activity_bookings.sql   -- includes order_id FK to orders
  YYYYMMDD_rls_availability_slots.sql
  YYYYMMDD_rls_activity_bookings.sql
  YYYYMMDD_rls_orders.sql
  YYYYMMDD_rls_cart_lines.sql
  YYYYMMDD_reserve_slot_capacity_rpc.sql   -- `create_activity_booking_after_payment` (atomic booking RPC)
  YYYYMMDD_cancel_activity_bookings_for_order.sql  -- ADR-M4-B: webhook rollback; service_role only
```

Order migrations before `activity_bookings` if the booking table references `orders`. One migration per concern for clean rollback. **`cancel_activity_bookings_for_order`** is specified in ADR-M4-B (Stripe fulfillment rollback).

### Service Layer

```
lib/activity-bookings/
  service.ts         — listActivityBookings, getActivityBookingById, cancelActivityBooking, setActivityBookingCompleted, createActivityBookingAfterPayment (webhook / service role)
  constants.ts       — ACTIVITY_BOOKING_STATUSES, ActivityBookingStatus
  route-utils.ts     — shared parsing for booking API routes (UUID, limit/offset, status query param)
  service.test.ts    — Vitest

lib/slots/
  service.ts         — sumConfirmedParticipantsBySlotIds, computeEndsAtIso, listPublicSlotsForActivity, listManageSlotsForActivity, createAvailabilitySlot, updateAvailabilitySlot, cancelAvailabilitySlot
  types.ts           — AvailabilitySlot, CreateSlotInput, UpdateSlotInput, PublicSlotWithCapacity, ManageSlotRow
  service.test.ts    — Vitest

lib/cart/            — ADR-M4-B
lib/orders/          — ADR-M4-B
```

### API Routes

```
src/app/api/
  activities/[id]/slots/
    route.ts                              — GET (public), POST (vendor)
    manage/route.ts                       — GET (vendor manage view)
    [slotId]/route.ts                     — PATCH, DELETE (vendor)

  cart/                                   — ADR-M4-B (lines CRUD)
  checkout/route.ts                       — ADR-M4-B

  activity-bookings/
    route.ts                              — GET (user list)
    [id]/
      route.ts                            — GET (detail)
      cancel/route.ts                     — POST (cancel)

  vendor/activity-bookings/
    route.ts                              — GET (vendor booking list)
    [id]/route.ts                         — GET (vendor booking detail)

  admin/activity-bookings/
    route.ts                              — GET (admin list)
    [id]/route.ts                         — PATCH (admin status transition)

  webhooks/
    stripe/route.ts                       — POST (ADR-M4-B: payment + create bookings)
```

### Environment Variables to Add

```
STRIPE_SECRET_KEY          — server-only, never NEXT_PUBLIC_
STRIPE_WEBHOOK_SECRET      — server-only, never NEXT_PUBLIC_
```

Document both in `docs/architecture.md` under the environment variables table.

---

## Alternatives Considered

### Option A — Stored `booked_count` Column

Maintains a `booked_count` integer directly on `availability_slots`, incremented on booking creation and decremented on cancellation. Reads are fast (single column lookup). Rejected for MVP because:

- Requires two writes to stay consistent (booking insert + slot update), creating drift risk if one fails or a code path forgets to decrement
- Cancellation logic must always remember to release capacity — a bug here silently undersells slots
- At MVP volumes the query performance difference is undetectable

Recommended migration path to Option A if scale demands it: add `booked_count` as a backfilled column, then add a Postgres trigger (`AFTER INSERT OR UPDATE OR DELETE ON activity_bookings`) that recalculates and syncs the value automatically. The trigger makes drift impossible by removing application code from the update path entirely. The RPC then reads `booked_count` directly for fast lookups. This migration is non-breaking and can be applied without touching the booking service.

### Option B — Computed Capacity (Selected)

Capacity is always derived fresh from the `activity_bookings` table. No stored count. **`create_activity_booking_after_payment`** uses `FOR UPDATE` on the slot row and keeps the lock until the booking insert commits, serializing concurrent attempts on that slot. Selected because:

- Single source of truth — the `activity_bookings` table is never out of sync with itself
- Simpler cancellation — no counter to decrement
- Drift is structurally impossible
- Query cost is negligible at MVP scale with the `idx_bookings_slot_status` partial index

### Option C — Recurring Slot Rules (Deferred)

A `slot_rules` table defines a schedule (e.g. "every Saturday at 9am and 2pm") and generates `availability_slots` rows either eagerly (via a background job) or lazily. Deferred because:

- Adds meaningful schema and generation logic complexity for M4
- The `availability_slots` table is designed to be populated by either manual creation or a rule generator — the booking logic is agnostic to how slot rows were created
- Can be added in a later milestone without any changes to `activity_bookings` or the booking service

### Option D — Calendly Integration

Rejected. Calendly is designed for one-on-one scheduling and has no native concept of group capacity across multiple bookings to the same event. Enforcing `max_capacity` would require reconciling UIV booking records against Calendly state, which is fragile. Also introduces a hard external dependency on a core transactional flow.

### Option E — External Booking Engine (Fareharbor, Bokun, Rezdy)

Rejected for MVP. Would surrender control of the payment and commission relationship, introduce per-booking fees on top of the platform commission, and require significant integration effort. Worth revisiting if vendor onboarding data shows the majority of operators are already on one of these platforms.

---

## Consequences

**Positive**
- Overbooking is prevented at the database level, not just in application code
- Capacity computation is always accurate with no synchronization required
- The slot table design is compatible with future recurring rule generation (Option C) without migration changes
- Price snapshotting on the booking row means financial records are immutable after creation
- Order-level Stripe integration (ADR-M4-B) supports multi-item checkout without per-booking payment IDs

**Negative / Accepted tradeoffs**
- Capacity queries join `bookings` on every request; acceptable at MVP scale, addressable with the Option A migration path if needed
- Vendors must create slots manually for MVP; the recurring rule engine (Option C) is the long-term solution
- Slot cancellation with active bookings requires admin intervention; refund and notification automation is deferred
- Cart does not hold inventory (ADR-M4-B): users may lose a slot between add-to-cart and payment; MVP mitigates with fail-whole-order + refund

**Out of scope for M4 Phase 1 (this ADR)**
- Deposit payment option (25% upfront, 75% auto-charged two weeks before activity)
- Automated payout remittance to operators (manual banking process for MVP)
- Recurring slot rule generation
- Cancellation notification emails (covered in M6 — Notifications)
- **Accommodation bookings** (M4 Phase 2 — designed and backend-implemented in [ADR-M4-D](./ADR-M4-D-accommodation-bookings.md); listing UI remains frontend follow-on)

---

## M4 Phase 2 — Accommodation Bookings

Accommodation bookings are a distinct booking model and are **out of scope for implementation in this ADR**. Design and backend commerce live in **[ADR-M4-D: Accommodation Bookings](./ADR-M4-D-accommodation-bookings.md)** (ledger, cart/checkout, setup fulfillment, approval/expiry, mixed settlement). Buyer/vendor stay listing UIs remain a frontend handoff.

**Why a separate table and ADR:** Accommodation bookings are date-range based — a guest selects a check-in date and a check-out date, and the resource being reserved is the property itself. This is fundamentally different from the slot-based, headcount model used for activities. Forcing accommodation bookings into `activity_bookings` would require nullable columns for incompatible fields and make the availability enforcement logic ambiguous. A separate `accommodation_bookings` table keeps both models clean and independently evolvable.

**ADR-M4-D decisions (summary):** open calendar (no blocked-ranges table in MVP); half-open overlap for `pending_approval` + `confirmed` (RPC lock + soft-hold check; no GiST exclusion in shipped migrations); flat nightly price `nights × price_min_usd`; guests validated against `max_guest_capacity` when set (honor system when null); M4-C SetupIntent → approve → one settlement charge; settlement sums confirmed lines from **both** booking tables; listing `check_in_time` / `check_out_time` are informational for MVP.
