#!/usr/bin/env bash
# ==============================================================================
# partition-drill.sh — đo tác dụng của partition `orders` theo tháng (SL-4.6)
#
# Câu hỏi của ticket:
#   P1  Partition có làm list sâu nhanh hơn không? Đo `GET /v1/orders` ở offset lớn, trước và sau
#       migrate, cùng dataset + cùng client.
#   P2  Query **không** có `created_at` thì sao? Đây là bài học chính: bảng RANGE theo tháng mà WHERE
#       không có cột partition ⇒ Postgres mở **mọi** partition, tệ hơn trước (thêm overhead Append).
#       Script đo cả 2 kiểu: `plain` (không from/to) và `range` (có from/to).
#   P3  Partition tháng sau có được tạo không? Insert 1 đơn vào tháng kế tiếp — thiếu partition thì
#       Postgres trả `no partition of relation "orders" found for row`.
#
# Chạy (stack đã up, đã `bash tools/load/seed.sh`):
#   bash tools/partition-drill.sh --seed-orders     # 12 tháng × 1.000 đơn cho buyers[0] (~30 s)
#   bash tools/partition-drill.sh --phase before    # đo trên schema CHƯA partition + chụp EXPLAIN
#   #  → rebuild + restart order-service (Flyway chạy V6) rồi:
#   bash tools/partition-drill.sh --phase after     # cùng phép đo trên schema đã partition
#   bash tools/partition-drill.sh --check-next-month
#   bash tools/partition-drill.sh --explain-only    # chỉ chụp EXPLAIN (không chạy k6)
#
# Raw: /tmp/partition-drill-<ts>/<phase>/...  · bảng cuối: <out>/result.tsv
#
# Nguyên tắc đo (giống `pool-drill.sh`):
#   - Rate limit ở gateway PHẢI tắt (k6 đi từ 1 IP), restore ở trap — kể cả khi script chết giữa đường.
#   - Không so số tuyệt đối với báo cáo khác: chỉ so **trong cùng buổi đo**.
#   - Seed đơn bằng SQL (không qua API): cần KHỐI LƯỢNG row để offset sâu có nghĩa; 12k checkout thật
#     mất hàng chục phút và còn phụ thuộc tồn kho — đổi lại phép đo vẫn trung thực vì đường đọc là
#     `GET /v1/orders`, không phải đường ghi.
# ==============================================================================
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_FILE="${ENV_FILE:-$REPO_ROOT/.env}"
if [ -f "$ENV_FILE" ]; then set -a; . "$ENV_FILE"; set +a; fi

COMPOSE=(docker compose -f "$REPO_ROOT/infra/docker-compose.yml" --env-file "$ENV_FILE")
GATEWAY="${GATEWAY:-http://localhost:8080}"
ORDER="${ORDER:-http://localhost:8087}"
PGUTIL_CONTAINER="${PGUTIL_CONTAINER:-shoplab-postgres}"
PG_USER="${POSTGRES_USER:-shoplab}"
PG_PASSWORD="${POSTGRES_PASSWORD:-}"
K6_IMAGE="${K6_IMAGE:-grafana/k6:latest}"
NETWORK="${NETWORK:-shoplab-net}"
SEED_DIR="${SEED_DIR:-/tmp/load-seed}"

MONTHS="${MONTHS:-12}"
PER_MONTH="${PER_MONTH:-1000}"
VUS="${VUS:-20}"
DURATION="${DURATION:-45}"
RAMP="${RAMP:-5}"
PAGE_PLAIN="${PAGE_PLAIN:-500}"   # offset 10.000 với size 20 — sâu hơn 1 tháng dữ liệu
PAGE_RANGE="${PAGE_RANGE:-40}"    # offset 800 trong 1 tháng
PHASE=""
DO_SEED=0
DO_CHECK_NEXT=0
EXPLAIN_ONLY=0
TS="$(date +%s)"
OUT="${OUT_DIR:-/tmp/partition-drill-${TS}}"

while [ $# -gt 0 ]; do
  case "$1" in
    --seed-orders)      DO_SEED=1; shift ;;
    --phase)            PHASE="${2:-}"; shift 2 ;;
    --check-next-month) DO_CHECK_NEXT=1; shift ;;
    --explain-only)     EXPLAIN_ONLY=1; shift ;;
    --vus)              VUS="${2:-20}"; shift 2 ;;
    --duration)         DURATION="${2:-45}"; shift 2 ;;
    --months)           MONTHS="${2:-12}"; shift 2 ;;
    --out)              OUT="${2:-}"; shift 2 ;;
    -h|--help)          sed -n '2,30p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) echo "tham số lạ: $1"; exit 2 ;;
  esac
done

if [ "$DO_SEED" = "0" ] && [ -z "$PHASE" ] && [ "$DO_CHECK_NEXT" = "0" ]; then
  echo "cần --seed-orders, --phase before|after, hoặc --check-next-month (xem --help)"; exit 2
fi

mkdir -p "$OUT"
RESULT_TSV="$OUT/result.tsv"
printf 'phase\tvariant\tvu\trps\tp50_ms\tp95_ms\tp99_ms\terr_pct\n' > "$RESULT_TSV"
echo "== partition-drill.sh (SL-4.6) · out=$OUT"


# ------------------------------------------------------------------------------
# Helpers
# ------------------------------------------------------------------------------
pg() { docker exec -e PGPASSWORD="$PG_PASSWORD" "$PGUTIL_CONTAINER" psql -U "$PG_USER" -d order -tA -c "$1" 2>&1; }

wait_http() { # url timeout_s
  local i=0
  while [ "$i" -lt "$2" ]; do
    if [ "$(curl -s -o /dev/null -w '%{http_code}' -m 3 "$1" || true)" = "200" ]; then return 0; fi
    i=$((i + 1)); sleep 1
  done
  return 1
}

restore_defaults() {
  RATE_LIMIT_ENABLED=true "${COMPOSE[@]}" up -d --no-deps api-gateway > /dev/null 2>&1 || true
  wait_http "$GATEWAY/health" 120 || true
}
trap 'restore_defaults' EXIT

# `sub` của buyer đầu tiên trong seed — chính là `user_id` mà drill seed đơn vào và k6 đăng nhập.
# Không lấy từ seed.json vì file đó cố ý KHÔNG lưu token/user id (seed.sh chỉ giữ email+password).
buyer_user_id() {
  local email password token sub
  email="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["buyers"][0]["email"])' "$SEED_DIR/seed.json")"
  password="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["buyers"][0]["password"])' "$SEED_DIR/seed.json")"
  token="$(curl -s -m 10 -X POST "$GATEWAY/v1/auth/login" -H 'Content-Type: application/json' \
      -d "{\"email\":\"$email\",\"password\":\"$password\"}" \
    | python3 -c 'import json,sys;print(json.load(sys.stdin).get("accessToken",""))')"
  if [ -z "$token" ]; then echo "   ! không login được buyer $email" >&2; return 1; fi
  sub="$(python3 - "$token" <<'PY'
import base64, json, sys
payload = sys.argv[1].split('.')[1]
payload += '=' * (-len(payload) % 4)
print(json.loads(base64.urlsafe_b64decode(payload))['sub'])
PY
)"
  echo "$sub"
}

# ------------------------------------------------------------------------------
# Seed: 12 tháng × N đơn cho buyer "nặng" (offset sâu mới có nghĩa)
# ------------------------------------------------------------------------------
seed_orders() {
  local buyer="${1:?buyer id}"
  local existing
  existing="$(pg "select count(*) from orders where idempotency_key like 'partition-drill-%'")"
  if [ "${existing:-0}" -gt 0 ]; then
    echo "-- seed: đã có $existing row từ drill cũ ⇒ bỏ qua (idempotent)"
    return 0
  fi
  echo "-- seed: $MONTHS tháng × $PER_MONTH đơn cho buyer $buyer"
  local has_order_created_at
  has_order_created_at="$(pg "select count(*) from information_schema.columns
    where table_name='order_items' and column_name='order_created_at'")"
  pg "
    insert into orders (id, user_id, status, subtotal, discount, total, currency,
                        idempotency_key, created_at, updated_at)
    select gen_random_uuid(), '$buyer'::uuid, 'CONFIRMED', 1000.00, 0, 1000.00, 'VND',
           'partition-drill-' || g,
           ((date_trunc('month', now() at time zone 'UTC') - interval '$((MONTHS - 1)) months'
             + ((g - 1) / $PER_MONTH) * interval '1 month'
             + ((g - 1) % $PER_MONTH) * interval '2 minutes') at time zone 'UTC'),
           ((date_trunc('month', now() at time zone 'UTC') - interval '$((MONTHS - 1)) months'
             + ((g - 1) / $PER_MONTH) * interval '1 month'
             + ((g - 1) % $PER_MONTH) * interval '2 minutes') at time zone 'UTC')
      from generate_series(1, $((MONTHS * PER_MONTH))) g;" > /dev/null
  if [ "${has_order_created_at:-0}" -gt 0 ]; then
    pg "
      insert into order_items (id, order_id, order_created_at, sku_id, sku_code, title,
                               unit_price, currency, qty, line_total)
      select gen_random_uuid(), o.id, o.created_at, gen_random_uuid(), 'DRLL-1',
             'Partition drill item', 1000.00, 'VND', 1, 1000.00
        from orders o where o.idempotency_key like 'partition-drill-%';" > /dev/null
  else
    pg "
      insert into order_items (id, order_id, sku_id, sku_code, title, unit_price, currency,
                               qty, line_total)
      select gen_random_uuid(), o.id, gen_random_uuid(), 'DRLL-1', 'Partition drill item',
             1000.00, 'VND', 1, 1000.00
        from orders o where o.idempotency_key like 'partition-drill-%';" > /dev/null
  fi
  echo "-- seed xong: $(pg "select count(*) || ' đơn · ' || count(distinct date_trunc('month', created_at)) || ' tháng' from orders where idempotency_key like 'partition-drill-%'")"
}


# ------------------------------------------------------------------------------
# EXPLAIN — chứng minh pruning (hoặc chứng minh KHÔNG có pruning)
# ------------------------------------------------------------------------------
SELECT_ORDER="select id, user_id, status, subtotal, discount, total, currency, idempotency_key,
                     payment_intent_id, created_at, updated_at from orders"

explain_one() { # dir name sql
  local dir="$1" name="$2" sql="$3"
  pg "explain (analyze, buffers) $sql" > "$dir/$name.txt"
  local parts exec_ms
  parts="$(grep -oE 'orders_[0-9]{4}_[0-9]{2}' "$dir/$name.txt" | sort -u | wc -l)"
  exec_ms="$(grep -o 'Execution Time: [0-9.]*' "$dir/$name.txt" | head -1 | awk '{print $3}')"
  echo "   · $name: partition bị chạm=$parts · execution=${exec_ms:-?} ms"
}

explain_set() { # dir buyer range_lo range_hi
  local dir="$1" buyer="$2" lo="$3" hi="$4"
  mkdir -p "$dir"
  explain_one "$dir" "buyer-plain" "$SELECT_ORDER where 1 = 1 and user_id = '$buyer'
    order by created_at desc, id limit 20 offset $((PAGE_PLAIN * 20))"
  explain_one "$dir" "buyer-range" "$SELECT_ORDER where 1 = 1 and user_id = '$buyer'
    and created_at >= '$lo' and created_at < '$hi'
    order by created_at desc, id limit 20 offset $((PAGE_RANGE * 20))"
  explain_one "$dir" "admin-plain" "$SELECT_ORDER where 1 = 1
    order by created_at desc, id limit 20 offset 20000"
  explain_one "$dir" "admin-range" "$SELECT_ORDER where 1 = 1
    and created_at >= '$(date -u +%Y-%m-01)T00:00:00Z'
    and created_at < '$(date -u -d "$(date -u +%Y-%m-01) +1 month" +%Y-%m-%d)T00:00:00Z'
    order by created_at desc, id limit 20 offset $((PAGE_PLAIN * 20))"
}

# ------------------------------------------------------------------------------
# k6
# ------------------------------------------------------------------------------
run_k6() { # dir page size from to
  local dir="$1" page="$2" size="$3" from="$4" to="$5"
  mkdir -p "$dir"; chmod 777 "$dir" 2>/dev/null
  local name="shoplab-k6-partition"
  docker rm -f "$name" > /dev/null 2>&1
  docker run -d --name "$name" --network "$NETWORK" \
    -v "$REPO_ROOT/tools/load:/scripts:ro" \
    -v "$SEED_DIR:/seed:ro" \
    -v "$dir:/out" \
    -e BASE_URL="http://api-gateway:8080" \
    -e SEED_FILE=/seed/seed.json \
    -e VUS="$VUS" -e DURATION="${DURATION}s" -e RAMP="${RAMP}s" \
    -e PAGE="$page" -e SIZE="$size" -e ORDER_FROM="$from" -e ORDER_TO="$to" \
    "$K6_IMAGE" run --summary-export /out/summary.json /scripts/read-orders.js \
    > "$dir/docker-run.log" 2>&1
  docker wait "$name" > "$dir/exit-code.txt" 2>/dev/null || true
  docker logs "$name" > "$dir/k6.log" 2>&1 || true
  docker rm -f "$name" > /dev/null 2>&1
}

parse_summary() { # summary.json window
  python3 - "$1" "$2" <<'PY'
import json, sys
path, window = sys.argv[1], float(sys.argv[2])
try:
    metrics = json.load(open(path))["metrics"]
except Exception:
    print("0.0\t0.0\t0.0\t0.0\t100.00"); raise SystemExit
def vals(key):
    m = metrics.get(key, {})
    return m.get("values", m) if isinstance(m, dict) else {}
def pick(d, *keys):
    for k in keys:
        if k in d:
            return d[k]
    return 0.0
m = vals("orders_list_ms")
p50 = pick(m, "med", "p(50)")
p95 = pick(m, "p(95)")
p99 = pick(m, "p(99)")
count = pick(vals("http_reqs"), "count") or 0
rps = count / window
err = pick(vals("http_req_failed"), "rate") * 100
print(f"{rps:.1f}\t{p50:.1f}\t{p95:.1f}\t{p99:.1f}\t{err:.2f}")
PY
}

measure() { # phase label page from to
  local phase="$1" label="$2" page="$3" from="$4" to="$5"
  local dir="$OUT/$phase/$label"
  local window=$((DURATION + RAMP))
  echo "-- [$phase] $label: page=$page from=${from:-∅} to=${to:-∅} @ ${VUS} VU (${DURATION}s)"
  run_k6 "$dir" "$page" 20 "$from" "$to"
  if [ ! -f "$dir/summary.json" ]; then echo "   ! thiếu summary.json — bỏ qua"; return 1; fi
  local rps p50 p95 p99 err
  read -r rps p50 p95 p99 err < <(parse_summary "$dir/summary.json" "$window")
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$phase" "$label" "$VUS" "$rps" "$p50" "$p95" "$p99" "$err" >> "$RESULT_TSV"
  printf '   → rps=%s p50=%s p95=%s p99=%s err=%s%%\n' "$rps" "$p50" "$p95" "$p99" "$err"
}


# ------------------------------------------------------------------------------
# Main
# ------------------------------------------------------------------------------
BUYER_ID=""
if [ "$DO_SEED" = "1" ] || [ -n "$PHASE" ] || [ "$DO_CHECK_NEXT" = "1" ]; then
  if [ ! -f "$SEED_DIR/seed.json" ]; then
    echo "! thiếu $SEED_DIR/seed.json — chạy 'bash tools/load/seed.sh' trước"; exit 2
  fi
  BUYER_ID="$(buyer_user_id)" || exit 2
  echo "-- buyer (buyers[0]) = $BUYER_ID"
fi

if [ "$DO_SEED" = "1" ]; then
  seed_orders "$BUYER_ID"
fi

if [ -n "$PHASE" ]; then
  DIR="$OUT/$PHASE"
  mkdir -p "$DIR"
  # Ghi lại trạng thái schema để báo cáo không phải suy đoán.
  pg "select 'orders relkind=' || relkind::text from pg_class where relname = 'orders'" > "$DIR/schema.txt"
  pg "select count(*) || ' partition: ' || coalesce(string_agg(c.relname, ', ' order by c.relname), '∅')
        from pg_class c join pg_inherits i on i.inhrelid = c.oid
       where i.inhparent = 'orders'::regclass" >> "$DIR/schema.txt"
  pg "select count(*) || ' row · ' || count(distinct date_trunc('month', created_at)) || ' tháng · sum(total)='
             || sum(total) from orders" > "$DIR/data.txt"
  cat "$DIR/schema.txt" "$DIR/data.txt"

  # Tháng đích để đo pruning: tháng TRƯỚC (mỗi tháng đều có 1.000 đơn của buyer) — cố định để
  # before/after so được dù chạy cách nhau bao lâu.
  RANGE_HI="$(date -u +%Y-%m-01)T00:00:00Z"
  RANGE_LO="$(date -u -d "$(date -u +%Y-%m-01) -1 month" +%Y-%m-01)T00:00:00Z"

  echo "-- tắt rate limit ở gateway (đo tải thật, không đo limiter)"
  RATE_LIMIT_ENABLED=false "${COMPOSE[@]}" up -d --no-deps api-gateway > /dev/null 2>&1
  wait_http "$GATEWAY/health" 120 || echo "   ! gateway không healthy"
  wait_http "$ORDER/health" 180 || echo "   ! order không healthy"

  explain_set "$DIR/explain" "$BUYER_ID" "$RANGE_LO" "$RANGE_HI"

  if [ "$EXPLAIN_ONLY" = "0" ]; then
    measure "$PHASE" "buyer-plain" "$PAGE_PLAIN" "" ""
    measure "$PHASE" "buyer-range" "$PAGE_RANGE" "$RANGE_LO" "$RANGE_HI"
  fi
fi

if [ "$DO_CHECK_NEXT" = "1" ]; then
  DIR="$OUT/next-month"; mkdir -p "$DIR"
  NEXT_LO="$(date -u -d "$(date -u +%Y-%m-01) +1 month" +%Y-%m-%dT00:00:00Z)"
  KEY="partition-drill-next-$(date +%s)"
  echo "-- check: insert 1 đơn vào tháng kế tiếp (created_at=$NEXT_LO)"
  out="$(pg "insert into orders (id, user_id, status, subtotal, discount, total, currency,
                               idempotency_key, created_at, updated_at)
             values (gen_random_uuid(), '$BUYER_ID'::uuid, 'CONFIRMED', 1.00, 0, 1.00, 'VND',
                     '$KEY', '$NEXT_LO'::timestamptz, '$NEXT_LO'::timestamptz)
             returning id || ' @ ' || created_at")"
  echo "$out" | tee "$DIR/insert-next-month.txt"
  if grep -qi 'no partition of relation' <<< "$out"; then
    echo "   FAIL: thiếu partition cho tháng $NEXT_LO — job tạo partition KHÔNG chạy"
  else
    echo "   OK: insert vào tháng kế tiếp thành công (partition đã được tạo trước)"
    pg "delete from orders where idempotency_key = '$KEY'" > /dev/null
    echo "   (đã xoá row thử nghiệm để không bẩn dữ liệu đo)"
  fi
  echo "-- partition hiện có: $(pg "select count(*) from pg_class c join pg_inherits i
        on i.inhrelid = c.oid where i.inhparent = 'orders'::regclass")"
fi

echo
echo "== bảng kết quả (TSV): $RESULT_TSV"
if [ -s "$RESULT_TSV" ] && [ "$(wc -l < "$RESULT_TSV")" -gt 1 ]; then
  column -t -s"$(printf '\t')" "$RESULT_TSV"
fi
echo "== raw: $OUT"
