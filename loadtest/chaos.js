// ─── Chaos load: steady traffic while loadtest/chaos.ps1 breaks things ──────
//
// Every VU loops: create an order → pay for it → read the catalog.
// Requests are tagged (name=create|pay|read) and have a short timeout, so the
// per-second CSV output (k6 --out csv=...) shows exactly which requests failed
// while a dependency was down, and for how long.
//
//   k6 run -e RUN_ID=abc -e DURATION=60s --out csv=run.csv loadtest/chaos.js

import http from "k6/http";
import { check, sleep } from "k6";

const BASE = __ENV.BASE_URL || "http://localhost:3000";
const RUN_ID = __ENV.RUN_ID || `${Date.now()}`;
const DURATION = __ENV.DURATION || "60s";
const VUS = Number(__ENV.VUS || 10);
const JSON_HEADERS = { "Content-Type": "application/json" };

export const options = {
  scenarios: {
    chaos: { executor: "constant-vus", vus: VUS, duration: DURATION },
  },
  // No thresholds: failures during the outage are the thing being measured.
};

export function setup() {
  const res = http.post(
    `${BASE}/products`,
    JSON.stringify({ name: `Chaos ${RUN_ID}`, pricePaise: 10000, quantity: 100000 }),
    { headers: JSON_HEADERS, tags: { name: "setup" } },
  );
  if (res.status !== 201) throw new Error(`setup failed: ${res.status} ${res.body}`);
  return { productId: JSON.parse(res.body).id };
}

const params = (name) => ({ headers: JSON_HEADERS, timeout: "5s", tags: { name } });

export default function (data) {
  const created = http.post(
    `${BASE}/orders`,
    JSON.stringify({ userId: 1, items: [{ productId: data.productId, quantity: 1 }] }),
    params("create"),
  );
  check(created, { "create 201": (r) => r.status === 201 });

  if (created.status === 201) {
    const order = JSON.parse(created.body);
    const paid = http.post(`${BASE}/orders/${order.id}/pay`, JSON.stringify({ userId: 1 }), params("pay"));
    check(paid, { "pay 202": (r) => r.status === 202 });
  }

  const read = http.get(`${BASE}/products`, params("read"));
  check(read, { "read 200": (r) => r.status === 200 });

  sleep(0.5);
}
