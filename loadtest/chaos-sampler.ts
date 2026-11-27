// ─── Chaos sampler: what the database looks like, once per second ───────────
//
// Runs next to the chaos load test and writes one JSON line per second:
//   outboxPending   events committed but not yet published to RabbitMQ
//   processing      this run's orders waiting for the worker (PAYMENT_PROCESSING)
//   confirmed       this run's orders the worker has finished
//   dbUp            false while Postgres itself is unreachable
//
// Uses a fresh pg connection per sample (not Prisma) so a Postgres restart
// can't leave the sampler holding a dead pool.
//
//   npx tsx loadtest/chaos-sampler.ts --run <RUN_ID> --out samples.ndjson --stop <file>

import { appendFileSync, existsSync, writeFileSync } from "node:fs";
import "dotenv/config";
import pg from "pg";

function arg(name: string): string {
  const i = process.argv.indexOf(`--${name}`);
  if (i === -1) throw new Error(`--${name} is required`);
  return process.argv[i + 1]!;
}

const runId = arg("run");
const out = arg("out");
const stopFile = arg("stop");
writeFileSync(out, "");

async function sample() {
  const client = new pg.Client({ connectionString: process.env.DATABASE_URL, connectionTimeoutMillis: 800 });
  client.on("error", () => {});
  try {
    await client.connect();
    const outbox = await client.query(`SELECT COUNT(*)::int AS n FROM "OutboxEvent" WHERE "publishedAt" IS NULL`);
    const orders = await client.query(
      `SELECT o."status"::text AS status, COUNT(DISTINCT o."id")::int AS n
         FROM "Order" o
         JOIN "OrderItem" oi ON oi."orderId" = o."id"
         JOIN "Product" p ON p."id" = oi."productId"
        WHERE p."name" = $1
        GROUP BY o."status"`,
      [`Chaos ${runId}`],
    );
    const by = (s: string) => orders.rows.find((r) => r.status === s)?.n ?? 0;
    return {
      dbUp: true,
      outboxPending: outbox.rows[0].n,
      reserved: by("INVENTORY_RESERVED"),
      processing: by("PAYMENT_PROCESSING"),
      confirmed: by("CONFIRMED"),
      cancelled: by("CANCELLED"),
    };
  } catch {
    return { dbUp: false };
  } finally {
    client.end().catch(() => {});
  }
}

while (!existsSync(stopFile)) {
  const started = Date.now();
  appendFileSync(out, JSON.stringify({ t: started, ...(await sample()) }) + "\n");
  await new Promise((r) => setTimeout(r, Math.max(0, 1000 - (Date.now() - started))));
}
