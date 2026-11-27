# FlashForge Live Fault-Injection Testing (Mid-Load Chaos)

Static benchmarks ([docs/BENCHMARKS.md](BENCHMARKS.md)) measure steady-state capacity or components disabled before startup. Real outages sever open TCP sockets **mid-request**, leave un-acknowledged messages stranded on dead channels, and test whether pools and workers recover without manual intervention.

This suite runs continuous load ([loadtest/chaos.js](../loadtest/chaos.js): 10 VUs looping `POST /orders` → `POST /orders/:id/pay` → `GET /products` every 500 ms) while [loadtest/chaos.ps1](../loadtest/chaos.ps1) hard-kills each infrastructure dependency with `docker kill` / `taskkill /F` and restarts it later. Every run is sampled once per second in PostgreSQL ([loadtest/chaos-sampler.ts](../loadtest/chaos-sampler.ts)) and verified afterwards in a `REPEATABLE READ` transaction ([loadtest/verify-db.ts](../loadtest/verify-db.ts)). Raw summaries are committed in [docs/failure-data/](failure-data/).

---

## Headline Summary

| Fault Injected Mid-Load | Outage Window | HTTP Requests & Errors | Peak Backlog / Behaviour | Recovery & Postgres Invariants |
|---|---|---|---|---|
| **RabbitMQ `docker kill`** | ~20 s (`15.7s → 35.4s`, +14 s Erlang cold-boot) | **3,852 reqs, 0 failed (0.00%)** | Outbox absorbed **1,291** unpublished events (649 orders waiting); `POST /pay` p95 stayed **25.3 ms** | Outbox drained `1,291 → 16` in **8 s** once broker finished booting; **1,284/1,284** orders confirmed, 0 DLQ, ✅ all 5 invariants pass |
| **Redis `docker kill`** | ~20 s (`15.6s → 35.4s`) | **3,309 reqs, 0 failed (0.00%)** | `enableOfflineQueue: false` failed open immediately; `GET /products` p95 shifted **6.4 ms → 7.8 ms → 4.7 ms** | `ioredis` auto-reconnected with **0 process restarts**; **1,103/1,103** orders confirmed, ✅ all 5 invariants pass |
| **Worker `taskkill /F` mid-payment** *(2,000 ms gateway, 10 charges in flight)* | ~9 s (`21.1s → 30.3s`) | **3,294 reqs, 0 failed (0.00%)** | 10 un-acked in-flight charges stranded on dead TCP channel; outbox peaked at **528** rows | Broker redelivered all un-acked messages; outbox drained in **3 s**; **1,098/1,098** orders & 1:1 `Payment` rows, 0 duplicates, 0 DLQ, ✅ all 5 invariants pass |
| **PostgreSQL `docker kill`** | ~10 s (`~14.3s → 25.6s`) | **3,024 reqs, 207 write 500s (6.85%)**; **`GET /products`: 189/189 succeeded (0 failed)** | Writes failed fast with HTTP 500 while cached catalog reads kept serving from Redis at **3.1 ms p50** | `pg.Pool` replaced dead sockets automatically (**0 process restarts**, **0 errors** from the first second Postgres returned); **870/870** accepted orders confirmed, 0 partial writes, ✅ all 5 invariants pass |

---

## 1. RabbitMQ Killed Mid-Load (`docker kill` for 20 s)

**What we did:** Under steady 10-VU traffic (70 s run), `docker kill flashforge-rabbitmq` killed the broker container at `15.7s`, and `docker start flashforge-rabbitmq` started it again at `35.4s`.

| Endpoint | Before Fault (`0–15.7s`) | During Outage (`15.7–35.4s`) | After Start (`35.4–70s`) |
|---|---|---|---|
| `POST /orders` | 300 (0 err, p95 132.2 ms) | **355 (0 err, p95 27.3 ms)** | 629 (0 err, p95 54.9 ms) |
| `POST /orders/:id/pay` | 300 (0 err, p95 35.3 ms) | **353 (0 err, p95 25.3 ms)** | 631 (0 err, p95 35.8 ms) |
| `GET /products` | 299 (0 err, p95 6.0 ms) | **354 (0 err, p95 3.5 ms)** | 631 (0 err, p95 5.1 ms) |

### Per-Second Database & Request Timeline

| Time | HTTP OK/s | HTTP Err/s | `OutboxEvent` Pending | Orders `PAYMENT_PROCESSING` | Orders `CONFIRMED` |
|---|---:|---:|---:|---:|---:|
| `t = 10s` | 51 | 0 | 0 | 8 | 182 |
| `t = 15s` | 59 | 0 | 18 | 12 | 270 |
| `t = 20s` | 57 | 0 | 208 | 107 | 270 |
| `t = 30s` | 57 | 0 | 581 | 294 | 270 |
| `t = 35s` | 59 | 0 | 777 | 392 | 270 |
| `t = 45s` | 58 | 0 | 1148 | 577 | 270 |
| `t = 49s` | 56 | 0 | 1291 | 649 | 270 |
| `t = 53s` | 51 | 0 | 505 | 555 | 437 |
| `t = 57s` | 47 | 0 | 16 | 485 | 561 |
| `t = 65s` | 52 | 0 | 21 | 281 | 911 |
| `t = 74s` | 0 | 0 | 0 | 0 | 1284 |

### What Happened & Why
1. **API error rate was 0.00% (3,852 requests, 0 failures).** Neither `POST /orders` nor `POST /orders/:id/pay` touches RabbitMQ; both commit an `OutboxEvent` row inside the same PostgreSQL transaction as the order mutation. Checkout latency actually stayed flat (**25.3 ms p95** during the outage).
2. **Fail-fast worker + supervisor recovery.** At `15.7s`, the worker's AMQP connection fired `close`, logged `Lost connection to RabbitMQ — exiting so the worker can be restarted`, and exited with code 1 (matching `restart: unless-stopped` in [docker-compose.yml](../docker-compose.yml)). The supervisor restarted it 4 times while RabbitMQ was down or mid-boot (`15.7s`, `23.1s`, `30.7s`, `38.6s`).
3. **Why the backlog kept growing for ~14 s after `docker start`.** Starting the container at `35.4s` does not mean the broker is ready: RabbitMQ's Erlang/Mnesia node took ~14 s (`35.4s → 49s`) to open port 5672. During those 33 total seconds without a broker, `confirmed` stayed frozen at `270` while `OutboxEvent` buffered **1,291 unpublished events**.
4. **8-second backlog drain.** Once the worker connected at `49s`, `SELECT … FOR UPDATE SKIP LOCKED` relayed **1,291 → 16 events in 8 seconds** (~160 events/s while live traffic was still arriving), and every single order (**1,284 / 1,284**) finished `CONFIRMED` with **0 DLQ messages**.

---

## 2. Redis Killed Mid-Load (`docker kill` for 20 s)

**What we did:** Unlike the static benchmark in `BENCHMARKS.md` (where `REDIS_URL` pointed at a dead port from boot), here Redis was hot — actively serving cached `GET /products` responses, `Idempotency-Key` fast-path lookups, and Lua sliding-window rate-limit checks — when `docker kill flashforge-redis` severed the live TCP connection at `15.6s`. Redis was started again at `35.4s`.

| Endpoint | Before Fault (`0–15.6s`) | During Outage (`15.6–35.4s`) | After Reconnect (`35.4–60s`) |
|---|---|---|---|
| `POST /orders` | 273 (0 err, p95 95.9 ms) | **347 (0 err, p95 46.7 ms)** | 483 (0 err, p95 32.1 ms) |
| `POST /orders/:id/pay` | 272 (0 err, p95 51.6 ms) | **348 (0 err, p95 34.7 ms)** | 483 (0 err, p95 28.5 ms) |
| `GET /products` | 272 (0 err, p95 6.4 ms) | **348 (0 err, p95 7.8 ms)** | 483 (0 err, p95 4.7 ms) |

### What Happened & Why
1. **Zero failed requests across both the disconnect and the reconnect (3,309 requests, 0 failures).** Because [src/lib/redis.ts](../src/lib/redis.ts) configures `enableOfflineQueue: false`, `maxRetriesPerRequest: 1`, and a `200 ms` command timeout, commands in flight when the socket died rejected immediately instead of queuing in memory until HTTP timeouts fired.
2. **Graceful degradation on reads & writes.** During the 20 s outage, rate limiting failed open, `GET /products` fell back to PostgreSQL behind in-process **single-flight coalescing** (p95 rose modestly from **6.4 ms** to **7.8 ms**), and order creation + payments continued uninterrupted in PostgreSQL.
3. **Automatic cache recovery with 0 restarts.** `ioredis`'s background `retryStrategy` reconnected as soon as the container came back at `35.4s`, dropping `GET /products` p95 back to **4.7 ms** without restarting the API process.

---

## 3. Worker Hard-Killed Mid-Payment (`taskkill /F` with 10 Payments In Flight)

**What we did:** We set `PAYMENT_DELAY_MS=2000` (2 s payment gateway) with `PAYMENT_WORKER_PREFETCH=10`, guaranteeing **10 payments are continuously suspended inside `chargePayment()`** at any moment. At `21.1s`, `taskkill /F` (`SIGKILL` equivalent — no `SIGTERM` handler, no graceful drain) killed the worker process, leaving it dead until `30.3s`.

| Endpoint | Before Kill (`0–21.1s`) | Worker Dead (`21.1–30.3s`) | After Restart (`30.3–60s`) |
|---|---|---|---|
| `POST /orders` | 372 (0 err, p95 88.4 ms) | **185 (0 err, p95 51.1 ms)** | 541 (0 err, p95 28.7 ms) |
| `POST /orders/:id/pay` | 372 (0 err, p95 36.0 ms) | **185 (0 err, p95 42.9 ms)** | 541 (0 err, p95 27.1 ms) |
| `GET /products` | 372 (0 err, p95 5.1 ms) | **185 (0 err, p95 5.7 ms)** | 541 (0 err, p95 3.9 ms) |

### Per-Second Database & Request Timeline

| Time | HTTP OK/s | HTTP Err/s | `OutboxEvent` Pending | Orders `PAYMENT_PROCESSING` | Orders `CONFIRMED` |
|---|---:|---:|---:|---:|---:|
| `t = 10s` | 56 | 0 | 9 | 136 | 40 |
| `t = 20s` | 32 | 0 | 1 | 270 | 90 |
| `t = 22s` | 57 | 0 | 42 | 302 | 90 |
| `t = 26s` | 59 | 0 | 193 | 377 | 90 |
| `t = 30s` | 57 | 0 | 342 | 452 | 90 |
| `t = 35s` | 52 | 0 | 528 | 545 | 90 |
| `t = 38s` | 57 | 0 | 9 | 590 | 100 |
| `t = 50s` | 56 | 0 | 7 | 756 | 160 |
| `t = 120s` | 0 | 0 | 0 | 598 | 500 |
| `t = 180s` | 0 | 0 | 0 | 298 | 800 |
| `t = 241s` | 0 | 0 | 0 | 0 | 1098 |

### What Happened & Why
1. **Broker redelivery of un-acked work.** When `taskkill /F` severed the worker's TCP socket, RabbitMQ reclaimed all 10 un-acknowledged `payment.requested` messages on that channel and re-queued them with `redelivered: true`. No message was lost.
2. **Idempotent state transitions prevented double confirmation.** Any payment whose DB transaction had *already* committed before `taskkill /F` (before the AMQP `ack` reached RabbitMQ) was skipped on redelivery by the `order.status !== "PAYMENT_PROCESSING"` guard and the conditional `UPDATE "Order" SET status = 'CONFIRMED' WHERE id = $1 AND status = 'PAYMENT_PROCESSING'` in [src/services/payment.service.ts](../src/services/payment.service.ts). Any payment killed *before* its DB transaction committed rolled back cleanly in Postgres and ran to completion on redelivery.
3. **1:1 `Order` to `Payment` integrity.** After the 2 s/charge backlog finished draining (`prefetch = 10` → ~5 confirmations/s), PostgreSQL held **1,098 orders, 1,098 `CONFIRMED` orders, and 1,098 `SUCCESS` `Payment` rows** (0 open, 0 cancelled, 0 DLQ messages, all 5 conservation invariants passing).
4. **Explicit scope boundary (what this test does *not* prove):** The simulated gateway ([src/services/payment-gateway.ts](../src/services/payment-gateway.ts)) stores its idempotency-key map in worker memory. If `SIGKILL` hits in the narrow window *after* an external gateway charges the card but *before* PostgreSQL commits `CONFIRMED`, our worker sends the same deterministic key (`payment-<paymentId>`) on redelivery — a real provider (Stripe/Razorpay) persists that key server-side and replays the original charge without charging twice, whereas our in-memory fake forgets keys across process restarts.

---

## 4. PostgreSQL Killed Mid-Load (`docker kill` for 10 s)

**What we did:** At `~14.3s` (`docker kill` completed at `15.7s`), we killed the primary database container under active read + write load, then started it again at `25.6s`.

| Endpoint | Before Kill | Postgres Down (`~14.3–25.6s`) | After Start (`25.6–60s`) |
|---|---|---|---|
| `POST /orders` | 279 (19 err, p95 156.9 ms) | **188 (188 err, p95 —)** | 610 (0 err, p95 72.3 ms) |
| `POST /orders/:id/pay` | 260 (0 err, p95 51.2 ms) | **0 (0 err, p95 —)** | 610 (0 err, p95 43.3 ms) |
| `GET /products` | 278 (0 err, p95 9.0 ms) | **189 (0 err, p95 9.9 ms)** | 610 (0 err, p95 6.4 ms) |

### Per-Second Database & Request Timeline

| Time | HTTP OK/s | HTTP Err/s | `OutboxEvent` Pending | Orders `PAYMENT_PROCESSING` | Orders `CONFIRMED` |
|---|---:|---:|---:|---:|---:|
| `t = 12s` | 50 | 0 | 16 | 5 | 205 |
| `t = 14s` | 45 | 2 | 2 | 6 | 240 |
| `t = 15s` | 17 | 17 | down | down | down |
| `t = 18s` | 20 | 20 | down | down | down |
| `t = 22s` | 20 | 20 | down | down | down |
| `t = 25s` | 14 | 14 | down | down | down |
| `t = 26s` | 60 | 0 | 31 | 10 | 256 |
| `t = 28s` | 46 | 0 | 1 | 5 | 295 |
| `t = 40s` | 57 | 0 | 14 | 7 | 507 |
| `t = 61s` | 0 | 0 | 0 | 0 | 870 |

### What Happened & Why
1. **Writes failed fast; cached reads survived a total database outage.** While PostgreSQL was dead, all `POST /orders` requests failed with HTTP `500` (207 total failed requests: 19 in-flight when `docker kill` hit + 188 during the outage). At the exact same time, **189 / 189 `GET /products` requests succeeded (0 failures, 3.1 ms median)** because Redis served the 30 s read-through cache without touching PostgreSQL.
2. **Zero partial orders or leaked stock.** PostgreSQL's WAL recovery rolled back every uncommitted transaction interrupted by `docker kill`. Every single order that returned `201` (**870 orders**) was paid and confirmed (**870 / 870**, 0 stuck in `INVENTORY_RESERVED` or `PAYMENT_PROCESSING`, all 5 conservation laws passing). *(Even if a client disconnected between `201` and `/pay`, the `reservation-expiry` job releases abandoned reservations after `RESERVATION_TTL_MS`.)*
3. **Sub-second automatic recovery with 0 restarts.** Neither the API nor the worker crashed when Postgres vanished; `pg.Pool` evicted the broken sockets and opened fresh connections as soon as Postgres accepted connections at `25.6s`. By `t = 26s`, traffic was back to **60 OK/s and 0 errors**.
4. **Honest rough edge exposed by this test:** Database connectivity errors currently surface as generic `500 Internal Server Error` via Fastify's fallback error handler rather than `503 Service Unavailable` with `Retry-After`. Mapping `ECONNREFUSED` / Prisma pool-timeout errors to `503` is the clear production improvement.

---

## Single-Instance Scope & Production Scaling Path

FlashForge runs one container per service by design so the entire stack + load generator reproduces on one laptop. If asked in an interview how each layer scales to multi-node high availability:

- **API & Worker:** Already stateless and horizontally scalable (`docker compose --profile app up -d --scale worker=3`); `FOR UPDATE SKIP LOCKED` prevents duplicate outbox relays across workers, and Redis shares rate-limit/cache state across API instances.
- **PostgreSQL:** Add **PgBouncer** in transaction-pooling mode in front of primary writes (our retry-storm benchmark showed Prisma's 10-connection pool queuing at 100 VUs), a synchronous standby with automatic failover for `RPO = 0` on orders, and read replicas for uncached catalog queries.
- **RabbitMQ:** Switch `payments.process` and `notifications.send` from classic durable queues to **quorum queues** across a 3-node cluster so broker node failure requires zero downtime instead of a 14 s cold-boot window.
- **Redis:** Redis Sentinel / Cluster for cache availability — though as Experiment 2 proved, losing Redis altogether causes **0% HTTP errors** because Redis never holds authoritative state.

---

## Reproduce

```powershell
docker compose up -d          # postgres, redis, rabbitmq
npm run db:seed
npm run chaos                 # runs all 4 fault-injection scenarios (~8 min) and regenerates this report
```
