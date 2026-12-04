// ==============================================================================
// read-orders.js — list đơn hàng ở ĐỘ SÂU lớn (SL-4.6)
//
// Câu hỏi của ticket: partition `orders` theo tháng có làm list nhanh hơn không? Đo bằng cách:
//   - `page` lớn (offset sâu) ⇒ Postgres phải bỏ qua càng nhiều row càng tốt trước khi trả 20 row;
//     đây là chỗ index + pruning khác biệt rõ nhất so với LIMIT 20 ở trang đầu (trang đầu nhanh với
//     mọi schema, đo chỉ tốn thời gian mà không nói gì).
//   - `ORDER_FROM`/`ORDER_TO` có/không: đây là biến DUY NHẤT quyết định Postgres có **prune** partition
//     hay mở toàn bộ. Cùng script, cùng VU, chỉ khác khoảng thời gian ⇒ so được.
//
// Một người dùng duy nhất (`SEED.buyers[0]`) để mọi iteration đo cùng một đường truy vấn; drill
// `tools/partition-drill.sh --seed-orders` seed 12k đơn cho chính buyer này (12 tháng × 1.000).
//
// Chạy qua `tools/partition-drill.sh` (script này không tự quyết bậc VU).
// ==============================================================================
import http from 'k6/http';
import { check } from 'k6';
import { Counter, Trend } from 'k6/metrics';
import { BASE, SEED, stages, SUMMARY_STATS, track429 } from './common.js';

const listMs = new Trend('orders_list_ms', true);
const listFail = new Counter('orders_list_fail');

const PAGE = Number(__ENV.PAGE || 0);
const SIZE = Number(__ENV.SIZE || 20);
const FROM = __ENV.ORDER_FROM || '';
const TO = __ENV.ORDER_TO || '';

export const options = {
  scenarios: {
    orders: {
      executor: 'ramping-vus',
      startVUs: 0,
      stages: stages(),
      gracefulRampDown: '5s',
    },
  },
  summaryTrendStats: SUMMARY_STATS,
  // NFR read 150 ms — ghi thành code, cùng lý do với read-catalog/read-search.
  thresholds: {
    orders_list_ms: ['p(99)<150'],
  },
};

function query() {
  let q = `/v1/orders?page=${PAGE}&size=${SIZE}`;
  if (FROM) {
    q += `&from=${encodeURIComponent(FROM)}`;
  }
  if (TO) {
    q += `&to=${encodeURIComponent(TO)}`;
  }
  return q;
}

// Login 1 lần, dùng token cho cả bài đo (token KHÔNG lưu trong seed.json — xem `seed.sh`).
export function setup() {
  const buyer = SEED.buyers[0];
  const res = http.post(
    `${BASE}/v1/auth/login`,
    JSON.stringify({ email: buyer.email, password: buyer.password }),
    { headers: { 'Content-Type': 'application/json' } },
  );
  if (res.status !== 200) {
    throw new Error(`login buyer thất bại: ${res.status} ${res.body}`);
  }
  return { token: res.json('accessToken') };
}

export default function (data) {
  const res = http.get(`${BASE}${query()}`, {
    headers: { Authorization: `Bearer ${data.token}` },
    tags: { name: 'orders_list' },
  });
  track429(res);
  listMs.add(res.timings.duration);
  check(res, {
    'list 200': (r) => r.status === 200,
  });
  if (res.status !== 200) {
    listFail.add(1);
  }
}
