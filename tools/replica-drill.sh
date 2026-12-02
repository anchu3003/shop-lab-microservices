#!/usr/bin/env bash
# ==============================================================================
# replica-drill.sh — kiểm 6 tính chất của read replica bằng lệnh thật (SL-4.4)
#
# Vì sao là script riêng (cùng lý do `cache-drill.sh`):
#   `e2e-*` trả lời "hệ còn đúng không"; script này trả lời "**replica và routing có ĐÚNG TÍNH
#   CHẤT không**" — replica thật là standby, read-only thật, đọc đi replica, ghi đi primary, lag đo
#   được, và **tắt được** khi replica sự cố. Một script phá hoại (đổi log_statement, restart
#   service) không được nằm trong đường chạy thường.
#
# 6 phép:
#   R0  Replica là standby thật: `pg_is_in_recovery()=t`, `/debug/replication` trả `enabled=true`
#   R1  Insert ở primary → thấy ở replica trong ≤ 1000 ms (lúc idle)
#   R2  Routing THẬT (bằng chứng từ phía Postgres, không phải từ code):
#       `log_statement=all` → SELECT product ở **replica** và **0** ở primary;
#       INSERT product + SELECT sku ở **primary**, **0** INSERT ở replica
#   R3  Read-your-write: update giá rồi GET 20 lần ⇒ đếm số lần còn giá cũ + thời điểm hết cũ;
#       checkout dùng giá MỚI ngay request đầu (0 lệch)
#   R4  Lag dưới tải: k6 `read-catalog` + `checkout` đồng thời 60 s ⇒ p50/p95/max của lag
#   R5  Công tắc sự cố: `SHOPLAB_READ_REPLICA_ENABLED=false` + restart catalog/order ⇒ đường đọc
#       vẫn 200 + `e2e-smoke.sh` xanh  (opt-in: --with-toggle)
#
# Chạy (stack đã up bằng compose, đã seed cho R4 nếu chạy tải):
#   bash tools/load/seed.sh                       # 1 lần, cho scenario k6
#   bash tools/replica-drill.sh                   # R0–R3 (không phá hoại)
#   bash tools/replica-drill.sh --with-load       # + R4 (bật tải 60 s)
#   bash tools/replica-drill.sh --with-toggle     # + R5 (restart 2 service)
#   bash tools/replica-drill.sh --with-load --with-toggle   # đủ AC
#
# Raw: /tmp/replica-drill-<ts>/ (log, số đo lag, log_statement của 2 node)
# Chỉ dùng curl + python3 + docker (máy dev không có jq).
# ==============================================================================
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_FILE="${ENV_FILE:-$REPO_ROOT/.env}"
if [ -f "$ENV_FILE" ]; then set -a; . "$ENV_FILE"; set +a; fi

GATEWAY="${GATEWAY:-http://localhost:8080}"
CATALOG="${CATALOG:-http://localhost:8082}"
ORDER="${ORDER:-http://localhost:8087}"
PRIMARY_CONTAINER="${PRIMARY_CONTAINER:-shoplab-postgres}"
REPLICA_CONTAINER="${REPLICA_CONTAINER:-shoplab-postgres-replica}"
PG_USER="${POSTGRES_USER:-shoplab}"
PG_PASSWORD="${POSTGRES_PASSWORD:-}"
K6_IMAGE="${K6_IMAGE:-grafana/k6:latest}"
NETWORK="${NETWORK:-shoplab-net}"
SEED_DIR="${SEED_DIR:-/tmp/load-seed}"
ADMIN_EMAIL="${ADMIN_EMAIL:-admin@shoplab.local}"
SELLER_EMAIL="${SELLER_EMAIL:-seller@shoplab.local}"
DEV_PASSWORD="${DEV_PASSWORD:-matkhau123}"

TS="$(date +%s)"
OUT="${OUT_DIR:-/tmp/replica-drill-${TS}}"
mkdir -p "$OUT"

WITH_LOAD=0
WITH_TOGGLE=0
LOAD_SECONDS="${LOAD_SECONDS:-60}"
READ_VUS="${READ_VUS:-100}"
CHECKOUT_VUS="${CHECKOUT_VUS:-10}"

while [ $# -gt 0 ]; do
  case "$1" in
    --with-load)   WITH_LOAD=1; shift ;;
    --with-toggle) WITH_TOGGLE=1; shift ;;
    --seconds)     LOAD_SECONDS="${2:-60}"; shift 2 ;;
    -h|--help)     sed -n '2,35p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) echo "tham số lạ: $1"; exit 2 ;;
  esac
done

PASS=0
FAIL=0
TMP_BODY="$(mktemp)"
trap 'rm -f "$TMP_BODY"' EXIT

ok()  { PASS=$((PASS + 1)); echo "  PASS [$PASS] $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL [x] $1 — $2"; }

http_do() { # method url [curl args...]
  local method="$1" url="$2"
  shift 2
  : > "$TMP_BODY"
  STATUS="$(curl -s -o "$TMP_BODY" -w '%{http_code}' -X "$method" "$url" "$@" || true)"
  BODY="$(cat "$TMP_BODY")"
}

json_field() { # path (vd 'total', 'lag.lagBytesP95')
  printf '%s' "$BODY" | python3 -c "
import sys, json
node = json.load(sys.stdin, parse_float=str, parse_int=str)
for key in '$1'.split('.'):
    node = node.get(key) if isinstance(node, dict) else None
print('' if node is None else node)
" 2>/dev/null || true
}

now_ms() { echo $(( $(date +%s%N) / 1000000 )); }

login() {
  http_do POST "$GATEWAY/v1/auth/login" -H 'Content-Type: application/json' \
    -d "{\"email\":\"$1\",\"password\":\"$DEV_PASSWORD\"}"
  json_field accessToken
}

# Truy vấn 1 node. `-tA` để giá trị sạch (không padding) — dễ so sánh trong bash.
pg()      { docker exec -e PGPASSWORD="$PG_PASSWORD" "$PRIMARY_CONTAINER" psql -U "$PG_USER" -d "${1:-postgres}" -tAc "$2" 2>/dev/null; }
replica() { docker exec -e PGPASSWORD="$PG_PASSWORD" "$REPLICA_CONTAINER" psql -U "$PG_USER" -d "${1:-postgres}" -tAc "$2" 2>/dev/null; }

echo "== replica drill (SL-4.4) · out=$OUT"

# Tiền điều kiện: replica phải sống, endpoint debug phải bật.
http_do GET "$CATALOG/debug/replication"
if [ "$STATUS" != "200" ]; then
  echo "LỖI: $CATALOG/debug/replication → $STATUS (cần SHOPLAB_DEBUG_ENDPOINTS=true + catalog đã lên)"
  exit 1
fi
printf '%s\n' "$BODY" > "$OUT/r0-debug-json-before.json"
if [ "$(json_field enabled)" != "True" ] && [ "$(json_field enabled)" != "true" ]; then
  echo "LỖI: catalog đang TẮT replica (enabled=false) — đặt SHOPLAB_READ_REPLICA_ENABLED=true rồi up lại"
  exit 1
fi

# ------------------------------------------------------------------------------
# R0 — replica là standby THẬT (không phải một primary thứ hai)
# ------------------------------------------------------------------------------
echo "-- R0 kiểm replica là standby"
IN_RECOVERY="$(replica postgres 'select pg_is_in_recovery()')"
READ_ONLY_HBA="$(replica postgres 'show default_transaction_read_only')"
LAG_ENABLED="$(json_field enabled)"
LAG_IN_RECOVERY="$(json_field lag.inRecovery)"
echo "   pg_is_in_recovery=$IN_RECOVERY · default_transaction_read_only=$READ_ONLY_HBA · debug.lag.inRecovery=$LAG_IN_RECOVERY"
{
  echo "in_recovery=$IN_RECOVERY"
  echo "default_transaction_read_only=$READ_ONLY_HBA"
  echo "debug_enabled=$LAG_ENABLED debug_lag_in_recovery=$LAG_IN_RECOVERY"
} > "$OUT/r0-replica-state.txt"
if [ "$IN_RECOVERY" = "t" ] && [ "$READ_ONLY_HBA" = "on" ]; then
  ok "R0 replica là standby + read-only (default_transaction_read_only=on)"
else
  bad "R0 replica state" "in_recovery=$IN_RECOVERY (cần t), read_only=$READ_ONLY_HBA (cần on)"
fi

# Ghi vào replica phải FAIL — read-only là ràng buộc thật, không phải lời hứa.
WRITE_ON_REPLICA="$(docker exec -e PGPASSWORD="$PG_PASSWORD" "$REPLICA_CONTAINER" \
  psql -U "$PG_USER" -d postgres -tAc "create table if not exists must_fail(id int)" 2>&1 | tr '\n' ' ')"
echo "   thử ghi replica → ${WRITE_ON_REPLICA:0:120}"
case "$WRITE_ON_REPLICA" in
  *"read-only transaction"*|*"cannot execute"*) ok "R0b ghi vào replica bị TỪ CHỐI (read-only)" ;;
  *) bad "R0b ghi vào replica" "mong đợi 'read-only transaction', nhận: ${WRITE_ON_REPLICA:0:120}" ;;
esac

# ------------------------------------------------------------------------------
# R1 — insert ở primary → thấy ở replica trong ≤ 1000 ms
# ------------------------------------------------------------------------------
# Bảng probe đặt ở DB mặc định (`shoplab`) — KHÔNG tạo bảng trong DB của service nào, nên không
# nhiễu Flyway/schema validate. `IF NOT EXISTS` để chạy drill nhiều lần.
echo "-- R1 insert primary → replica (ngưỡng 1000 ms)"
pg postgres "create table if not exists replication_probe(id bigserial primary key, note text, created_at timestamptz default now())" > /dev/null
NOTE="probe-$TS-$RANDOM"
T0="$(now_ms)"
pg postgres "insert into replication_probe(note) values ('$NOTE')" > /dev/null
VISIBLE_MS=-1
while [ $(( $(now_ms) - T0 )) -lt 5000 ]; do
  FOUND="$(replica postgres "select count(*) from replication_probe where note = '$NOTE'")"
  if [ "$FOUND" = "1" ]; then VISIBLE_MS=$(( $(now_ms) - T0 )); break; fi
  sleep 0.05
done
echo "   insert $NOTE → thấy ở replica sau ${VISIBLE_MS} ms"
echo "visible_ms=$VISIBLE_MS" > "$OUT/r1-visibility.txt"
if [ "$VISIBLE_MS" -ge 0 ] && [ "$VISIBLE_MS" -le 1000 ]; then
  ok "R1 replica thấy row mới sau ${VISIBLE_MS} ms (≤ 1000)"
else
  bad "R1 visibility" "visible_ms=$VISIBLE_MS (cần 0..1000)"
fi

# ------------------------------------------------------------------------------
# R2 — ROUTING THẬT, chứng minh từ phía Postgres (không phải từ code của ta)
# ------------------------------------------------------------------------------
# Vì sao dùng `log_statement=all` thay vì đọc bộ đếm của service: bộ đếm do chính code quyết định
# nên nó không thể chứng minh connection đi đâu. Log của Postgres là bằng chứng **độc lập**: nếu
# replica có `from product` trong log thì connection đó thật sự đã tới replica.
echo "-- R2 routing (log_statement=all trên cả 2 node)"
set_log_statement() { # container value
  docker exec -e PGPASSWORD="$PG_PASSWORD" "$1" psql -U "$PG_USER" -d postgres -tAc "alter system set log_statement='$2'" > /dev/null 2>&1 || true
  docker exec -e PGPASSWORD="$PG_PASSWORD" "$1" psql -U "$PG_USER" -d postgres -tAc "select pg_reload_conf()" > /dev/null 2>&1 || true
}
# Trap: LUÔN trả log_statement về `none` — bật all ở 1.000 request/s là tự làm ngập log.
trap 'set_log_statement "$PRIMARY_CONTAINER" none; set_log_statement "$REPLICA_CONTAINER" none; rm -f "$TMP_BODY"' EXIT

set_log_statement "$PRIMARY_CONTAINER" all
set_log_statement "$REPLICA_CONTAINER" all
MARKER="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
sleep 1

SELLER_TOKEN="$(login "$SELLER_EMAIL")"
if [ -z "$SELLER_TOKEN" ]; then
  echo "LỖI: không login được seller — LocalDevUserSeeder chỉ chạy khi APP_ENV=local"
  exit 1
fi
http_do POST "$GATEWAY/v1/categories" -H "Authorization: Bearer $SELLER_TOKEN" \
  -H 'Content-Type: application/json' -d "{\"name\":\"Replica drill $TS\"}"
CATEGORY_ID="$(json_field id)"

# Đọc: `q` KHÁC NHAU mỗi lần ⇒ cache-aside (SL-4.2) luôn MISS ⇒ chắc chắn có query xuống DB.
for i in $(seq 1 30); do
  curl -s -o /dev/null "$GATEWAY/v1/products?page=0&size=20&q=route${TS}x${i}"
done
# Ghi: 10 product → INSERT phải ở primary.
for i in $(seq 1 10); do
  curl -s -o /dev/null -X POST "$GATEWAY/v1/products" -H "Authorization: Bearer $SELLER_TOKEN" \
    -H 'Content-Type: application/json' \
    -d "{\"categoryId\":\"$CATEGORY_ID\",\"name\":\"Route probe $TS-$i\",\"price\":10000.00}"
done
# `GET /v1/skus?ids=` là GET nhưng dùng để CHỐT GIÁ ⇒ phải đọc primary. Id random ⇒ cache luôn miss.
RANDOM_IDS="$(python3 -c "import uuid;print(','.join(str(uuid.uuid4()) for _ in range(10)))")"
for i in $(seq 1 10); do
  curl -s -o /dev/null "$GATEWAY/v1/skus?ids=$RANDOM_IDS"
done
sleep 1 # cho log flush

docker logs --since "$MARKER" "$PRIMARY_CONTAINER" > "$OUT/r2-primary.log" 2>&1 || true
docker logs --since "$MARKER" "$REPLICA_CONTAINER" > "$OUT/r2-replica.log" 2>&1 || true
# Query LIST (`search`) — đây mới là "đường đọc" cần chứng minh đi replica. Tách khỏi query theo id
# vì đường GHI cũng có SELECT theo id: `JpaRepository.save()` với entity có id gán sẵn gọi `merge()`
# ⇒ Hibernate SELECT trước khi INSERT (10 INSERT ⇒ 10 SELECT by-id). Đó là chi phí của đường ghi,
# không phải đọc — gộp chung sẽ ra kết luận sai.
LIST_SQL_PATTERN='from product p1_0 where p1_0.deleted_at is null'
R2_PRIMARY_SELECT_PRODUCT="$(grep -c "$LIST_SQL_PATTERN" "$OUT/r2-primary.log" || true)"
R2_REPLICA_SELECT_PRODUCT="$(grep -c "$LIST_SQL_PATTERN" "$OUT/r2-replica.log" || true)"
R2_PRIMARY_SELECT_PRODUCT_BY_ID="$(grep -c 'from product p1_0 where p1_0.id=' "$OUT/r2-primary.log" || true)"
R2_PRIMARY_INSERT_PRODUCT="$(grep -c 'insert into product' "$OUT/r2-primary.log" || true)"
R2_REPLICA_INSERT="$(grep -c 'insert into ' "$OUT/r2-replica.log" || true)"
R2_PRIMARY_SELECT_SKU="$(grep -c 'from sku' "$OUT/r2-primary.log" || true)"
R2_REPLICA_SELECT_SKU="$(grep -c 'from sku' "$OUT/r2-replica.log" || true)"
echo "   primary: select.list=$R2_PRIMARY_SELECT_PRODUCT · select.by-id=$R2_PRIMARY_SELECT_PRODUCT_BY_ID · insert.product=$R2_PRIMARY_INSERT_PRODUCT · select.sku=$R2_PRIMARY_SELECT_SKU"
echo "   replica: select.list=$R2_REPLICA_SELECT_PRODUCT · select.sku=$R2_REPLICA_SELECT_SKU · insert(any)=$R2_REPLICA_INSERT"
{
  echo "primary_select_list=$R2_PRIMARY_SELECT_PRODUCT"
  echo "primary_select_by_id=$R2_PRIMARY_SELECT_PRODUCT_BY_ID"
  echo "replica_select_list=$R2_REPLICA_SELECT_PRODUCT"
  echo "primary_insert_product=$R2_PRIMARY_INSERT_PRODUCT"
  echo "replica_insert_any=$R2_REPLICA_INSERT"
  echo "primary_select_sku=$R2_PRIMARY_SELECT_SKU"
  echo "replica_select_sku=$R2_REPLICA_SELECT_SKU"
} > "$OUT/r2-routing.txt"

if [ "$R2_REPLICA_SELECT_PRODUCT" -ge 1 ]; then
  ok "R2a GET /v1/products (list) → SELECT ở REPLICA ($R2_REPLICA_SELECT_PRODUCT query)"
else
  bad "R2a đọc list sản phẩm ở replica" "0 query list trong log replica — routing sai"
fi
if [ "$R2_PRIMARY_SELECT_PRODUCT" -eq 0 ]; then
  ok "R2b KHÔNG có query LIST nào ở primary (đường đọc list không đi primary)"
else
  bad "R2b query list ở primary" "$R2_PRIMARY_SELECT_PRODUCT query (mong đợi 0): $(grep -m1 "$LIST_SQL_PATTERN" "$OUT/r2-primary.log" | cut -c1-160)"
fi
if [ "$R2_PRIMARY_INSERT_PRODUCT" -ge 1 ] && [ "$R2_REPLICA_INSERT" -eq 0 ]; then
  ok "R2c POST /v1/products → INSERT ở PRIMARY ($R2_PRIMARY_INSERT_PRODUCT), 0 insert ở replica"
else
  bad "R2c ghi ở primary" "primary insert=$R2_PRIMARY_INSERT_PRODUCT (cần ≥1), replica insert=$R2_REPLICA_INSERT (cần 0)"
fi
if [ "$R2_PRIMARY_SELECT_SKU" -ge 1 ] && [ "$R2_REPLICA_SELECT_SKU" -eq 0 ]; then
  ok "R2d GET /v1/skus (chốt giá) → PRIMARY ($R2_PRIMARY_SELECT_SKU query), 0 ở replica"
else
  bad "R2d 'GET = read ⇒ replica' trap" "primary sku select=$R2_PRIMARY_SELECT_SKU (cần ≥1), replica=$R2_REPLICA_SELECT_SKU (cần 0)"
fi

set_log_statement "$PRIMARY_CONTAINER" none
set_log_statement "$REPLICA_CONTAINER" none
echo "   (đã trả log_statement=none)"

# ------------------------------------------------------------------------------
# R3 — READ-YOUR-WRITE: đọc list/detail chấp nhận cũ, checkout thì KHÔNG
# ------------------------------------------------------------------------------
echo "-- R3 read-your-write (update giá → 20 GET ngay + 1 checkout)"
PRICE_OLD="150000.00"
PRICE_NEW="175000.00"
QTY=2

http_do POST "$GATEWAY/v1/products" -H "Authorization: Bearer $SELLER_TOKEN" \
  -H 'Content-Type: application/json' \
  -d "{\"categoryId\":\"$CATEGORY_ID\",\"name\":\"RYW product $TS\",\"price\":$PRICE_OLD}"
RYW_PRODUCT_ID="$(json_field id)"
http_do POST "$GATEWAY/v1/products/$RYW_PRODUCT_ID/skus" -H "Authorization: Bearer $SELLER_TOKEN" \
  -H 'Content-Type: application/json' -d "{\"code\":\"RYW-$TS\"}"
RYW_SKU_ID="$(json_field id)"
ADMIN_TOKEN="$(login "$ADMIN_EMAIL")"
curl -s -o /dev/null -X PUT "$GATEWAY/v1/stock/$RYW_SKU_ID" -H "Authorization: Bearer $ADMIN_TOKEN" \
  -H 'Content-Type: application/json' -d '{"onHand":100}'

if [ -z "$RYW_PRODUCT_ID" ] || [ -z "$RYW_SKU_ID" ]; then
  echo "LỖI: không tạo được product/SKU cho R3"
  exit 1
fi

# Làm nóng cả 2 phía: cache detail + connection pool replica (request đầu tiên phải bắt tay TCP).
curl -s -o /dev/null "$GATEWAY/v1/products/$RYW_PRODUCT_ID"
sleep 0.2

http_do PUT "$GATEWAY/v1/products/$RYW_PRODUCT_ID" -H "Authorization: Bearer $SELLER_TOKEN" \
  -H 'Content-Type: application/json' \
  -d "{\"name\":\"RYW product $TS\",\"price\":$PRICE_NEW}"
WRITE_STATUS="$STATUS"
WRITE_AT="$(now_ms)"

STALE=0
FRESH_AT=-1
for _ in $(seq 1 20); do
  BODY_GET="$(curl -s "$GATEWAY/v1/products/$RYW_PRODUCT_ID")"
  case "$BODY_GET" in
    *"$PRICE_OLD"*) STALE=$((STALE + 1)) ;;
    *"$PRICE_NEW"*) [ "$FRESH_AT" -lt 0 ] && FRESH_AT=$(( $(now_ms) - WRITE_AT )) ;;
  esac
done
# Sau 20 lần đọc ngay: chờ tới khi detail trả giá mới ổn định (đo "sau bao lâu luôn thấy mới").
CONVERGED_MS=$FRESH_AT
while [ $(( $(now_ms) - WRITE_AT )) -lt 5000 ]; do
  if [ "$CONVERGED_MS" -ge 0 ]; then break; fi
  BODY_GET="$(curl -s "$GATEWAY/v1/products/$RYW_PRODUCT_ID")"
  case "$BODY_GET" in
    *"$PRICE_NEW"*) CONVERGED_MS=$(( $(now_ms) - WRITE_AT )) ;;
  esac
  sleep 0.1
done
echo "   update=$WRITE_STATUS · 20 GET ngay: $STALE lần còn giá CŨ · giá mới thấy lần đầu sau ${FRESH_AT} ms"
{
  echo "write_status=$WRITE_STATUS"
  echo "stale_reads_of_20=$STALE"
  echo "first_fresh_visible_ms=$FRESH_AT"
  echo "converged_ms=$CONVERGED_MS"
} > "$OUT/r3-read-your-write.txt"

# Checkout phải dùng giá MỚI ngay request đầu (đọc primary qua saga, không qua replica/cache).
BUYER_EMAIL="ryw-${TS}-${RANDOM}@shoplab.local"
http_do POST "$GATEWAY/v1/auth/register" -H 'Content-Type: application/json' \
  -d "{\"email\":\"$BUYER_EMAIL\",\"password\":\"$DEV_PASSWORD\",\"displayName\":\"RYW $TS\"}"
BUYER_TOKEN="$(login "$BUYER_EMAIL")"
curl -s -o /dev/null -X PUT "$GATEWAY/v1/carts/items/$RYW_SKU_ID" -H "Authorization: Bearer $BUYER_TOKEN" \
  -H 'Content-Type: application/json' -d "{\"qty\":$QTY}"
http_do POST "$GATEWAY/v1/checkout" -H "Authorization: Bearer $BUYER_TOKEN" \
  -H 'Content-Type: application/json' -H "Idempotency-Key: ryw-$TS" -d '{}'
CHECKOUT_STATUS="$STATUS"
CHECKOUT_SUBTOTAL="$(json_field subtotal)"
CHECKOUT_ORDER="$(json_field orderId)"
EXPECTED="$(awk -v q="$QTY" -v p="$PRICE_NEW" 'BEGIN{printf "%.2f", q*p}')"
echo "   checkout=$CHECKOUT_STATUS · subtotal=$CHECKOUT_SUBTOTAL (mong đợi $QTY × $PRICE_NEW = $EXPECTED)"
echo "checkout_status=$CHECKOUT_STATUS subtotal=$CHECKOUT_SUBTOTAL expected=$EXPECTED order=$CHECKOUT_ORDER" >> "$OUT/r3-read-your-write.txt"

# Cũ ở màn list/detail là ĐÁNH ĐỔI ĐÃ CHẤP NHẬN (ADR-0011) ⇒ không fail, chỉ ghi số.
ok "R3a đọc list/detail sau update: $STALE/20 lần còn giá cũ (chấp nhận được — bounded by replica lag)"
if [ "$CHECKOUT_STATUS" = "201" ] && [ "$CHECKOUT_SUBTOTAL" = "$EXPECTED" ]; then
  ok "R3b checkout dùng giá MỚI ngay (subtotal=$EXPECTED, 0 lệch)"
else
  bad "R3b checkout dùng giá mới" "status=$CHECKOUT_STATUS subtotal=$CHECKOUT_SUBTOTAL (mong đợi $EXPECTED)"
fi

# ------------------------------------------------------------------------------
# R4 — LAG DƯỚI TẢI: read-catalog + checkout đồng thời (opt-in --with-load)
# ------------------------------------------------------------------------------
if [ "$WITH_LOAD" = "1" ]; then
  echo "-- R4 lag dưới tải: read-catalog ${READ_VUS} VU + checkout ${CHECKOUT_VUS} VU trong ${LOAD_SECONDS}s"
  if [ ! -f "$SEED_DIR/seed.json" ]; then
    bad "R4 tiền điều kiện" "thiếu $SEED_DIR/seed.json — chạy: bash tools/load/seed.sh"
  else
    run_k6() { # name script vus
      local name="shoplab-k6-r4-$1" dir="$OUT/k6-$1"
      mkdir -p "$dir"; chmod 777 "$dir" 2>/dev/null
      docker rm -f "$name" > /dev/null 2>&1
      docker run -d --name "$name" --network "$NETWORK" \
        -v "$REPO_ROOT/tools/load:/scripts:ro" \
        -v "$SEED_DIR:/seed:ro" \
        -v "$dir:/out" \
        -e BASE_URL="http://api-gateway:8080" \
        -e SEED_FILE=/seed/seed.json \
        -e VUS="$2" -e DURATION="${LOAD_SECONDS}s" -e RAMP="5s" \
        -e RUN_ID="r4-$1" \
        "$K6_IMAGE" run /scripts/"$3" > "$dir/docker-run.log" 2>&1
    }
    # Mẫu lag trong lúc tải: 1 điểm/2 s ⇒ thấy được đỉnh, không chỉ số trung bình cuối.
    CAT_SAMPLES="$OUT/r4-catalog-samples.jsonl"
    ORDER_SAMPLES="$OUT/r4-order-samples.jsonl"
    : > "$CAT_SAMPLES"; : > "$ORDER_SAMPLES"
    STOPFILE="$OUT/r4-stop"
    rm -f "$STOPFILE"
    ( while [ ! -f "$STOPFILE" ]; do
        printf '%s %s\n' "$(date +%s)" "$(curl -s -m 2 "$CATALOG/debug/replication" || echo '{}')" >> "$CAT_SAMPLES"
        printf '%s %s\n' "$(date +%s)" "$(curl -s -m 2 "$ORDER/debug/replication" || echo '{}')" >> "$ORDER_SAMPLES"
        sleep 2
      done ) &
    SAMPLER_PID=$!

    COMMIT_BEFORE="$(pg catalog "select xact_commit from pg_stat_database where datname='catalog'")"
    ORDER_COMMIT_BEFORE="$(pg order "select xact_commit from pg_stat_database where datname='order'")"
    run_k6 read "$READ_VUS" read-catalog.js
    run_k6 checkout "$CHECKOUT_VUS" checkout.js
    echo "   k6 đang chạy: read-catalog (${READ_VUS} VU) + checkout (${CHECKOUT_VUS} VU)..."
    docker wait shoplab-k6-r4-read > /dev/null 2>&1 || true
    docker wait shoplab-k6-r4-checkout > /dev/null 2>&1 || true
    COMMIT_AFTER="$(pg catalog "select xact_commit from pg_stat_database where datname='catalog'")"
    ORDER_COMMIT_AFTER="$(pg order "select xact_commit from pg_stat_database where datname='order'")"
    touch "$STOPFILE"; wait "$SAMPLER_PID" 2>/dev/null || true
    docker rm -f shoplab-k6-r4-read shoplab-k6-r4-checkout > /dev/null 2>&1 || true

    fetch_lag_json() { curl -s -m 5 "$1/debug/replication" -o "$2" || true; }
    print_lag() { # label file
      python3 - "$2" "$1" <<'PY'
import json, sys
path, label = sys.argv[1], sys.argv[2]
try:
    lag = json.load(open(path)).get("lag") or {}
except Exception:
    lag = {}
print(f'{label}: samples={lag.get("samples")} inRecovery={lag.get("inRecovery")} '
      f'lagBytes p50/p95/max={lag.get("lagBytesP50")}/{lag.get("lagBytesP95")}/{lag.get("lagBytesMax")} '
      f'replayDelayMs p50/p95/max={lag.get("replayDelayMsP50")}/{lag.get("replayDelayMsP95")}/{lag.get("replayDelayMsMax")}')
PY
    }
    fetch_lag_json "$CATALOG" "$OUT/r4-final-catalog.json"
    fetch_lag_json "$ORDER" "$OUT/r4-final-order.json"
    {
      print_lag catalog "$OUT/r4-final-catalog.json"
      print_lag order "$OUT/r4-final-order.json"
    } | tee "$OUT/r4-summary.txt" | sed 's/^/   /'

    CAT_WRITES=$(( COMMIT_AFTER - COMMIT_BEFORE ))
    ORDER_WRITES=$(( ORDER_COMMIT_AFTER - ORDER_COMMIT_BEFORE ))
    echo "   write load: catalog xact_commit +$CAT_WRITES · order xact_commit +$ORDER_WRITES (cửa sổ ~${LOAD_SECONDS}s)"
    echo "catalog_writes=$CAT_WRITES order_writes=$ORDER_WRITES window_s=$LOAD_SECONDS" >> "$OUT/r4-summary.txt"

    CAT_P95="$(python3 -c "
import json
d = json.load(open('$OUT/r4-final-catalog.json'))
print((d.get('lag') or {}).get('replayDelayMsP95', -1))" 2>/dev/null || echo -1)"
    CAT_SAMPLES_N="$(python3 -c "
import json
d = json.load(open('$OUT/r4-final-catalog.json'))
print((d.get('lag') or {}).get('samples', 0))" 2>/dev/null || echo 0)"
    if [ "$CAT_SAMPLES_N" -ge 30 ] && [ "$CAT_P95" -ge 0 ] && [ "$CAT_P95" -le 1000 ]; then
      ok "R4 lag dưới tải: $CAT_SAMPLES_N mẫu, p95 replay delay ${CAT_P95} ms (≤ 1000)"
    else
      bad "R4 lag dưới tải" "samples=$CAT_SAMPLES_N (cần ≥30), p95=${CAT_P95}ms (cần 0..1000) — xem $OUT/r4-summary.txt"
    fi
  fi
fi

# ------------------------------------------------------------------------------
# R5 — CÔNG TẮC SỰ CỐ: tắt replica bằng env ⇒ chạy như trước SL-4.4 (opt-in --with-toggle)
# ------------------------------------------------------------------------------
if [ "$WITH_TOGGLE" = "1" ]; then
  echo "-- R5 công tắc: recreate catalog/order với SHOPLAB_READ_REPLICA_ENABLED=false"
  compose() { docker compose -f "$REPO_ROOT/infra/docker-compose.yml" --env-file "$ENV_FILE" "$@"; }
  wait_http() { # url timeout_s
    local i=0
    while [ "$i" -lt "$2" ]; do
      if [ "$(curl -s -o /dev/null -w '%{http_code}' -m 3 "$1" || true)" = "200" ]; then return 0; fi
      i=$((i + 1)); sleep 1
    done
    return 1
  }
  restore_replica() {
    SHOPLAB_READ_REPLICA_ENABLED=true compose up -d --no-deps catalog-service order-service > /dev/null 2>&1 || true
    wait_http "$CATALOG/health" 180 || true
    wait_http "$ORDER/health" 180 || true
  }
  # Trap: LUÔN bật lại replica + trả log_statement, kể cả khi script chết giữa đường. Không có bước
  # này thì một lần drill hỏng để lại stack ở trạng thái "đã tắt replica" — rất dễ hiểu sai lần sau.
  trap 'set_log_statement "$PRIMARY_CONTAINER" none; set_log_statement "$REPLICA_CONTAINER" none; restore_replica; rm -f "$TMP_BODY"' EXIT

  SHOPLAB_READ_REPLICA_ENABLED=false compose up -d --no-deps catalog-service order-service > /dev/null 2>&1 || true
  if wait_http "$CATALOG/health" 180 && wait_http "$ORDER/health" 180; then
    ok "R5a catalog + order khởi động lại với replica TẮT (vẫn boot bình thường)"
  else
    bad "R5a boot với replica tắt" "service không /health 200 sau 180s"
  fi

  http_do GET "$CATALOG/debug/replication"
  R5_ENABLED="$(json_field enabled)"
  R5_LAG="$(json_field lag)"
  printf '%s\n' "$BODY" > "$OUT/r5-debug-disabled.json"
  echo "   /debug/replication → enabled=$R5_ENABLED lag=$R5_LAG"
  if [ "$R5_ENABLED" = "False" ] || [ "$R5_ENABLED" = "false" ] || [ "$R5_ENABLED" = "" ]; then
    ok "R5b /debug/replication báo enabled=false (không có sampler lag khi tắt)"
  else
    bad "R5b cờ enabled" "enabled=$R5_ENABLED (cần false)"
  fi

  R5_DETAIL="$(curl -s -o /dev/null -w '%{http_code}' "$GATEWAY/v1/products?page=0&size=5")"
  R5_LIST="$(curl -s -o /dev/null -w '%{http_code}' "$GATEWAY/v1/products?page=0&size=5&q=ryw")"
  R5_SKU="$(curl -s -o /dev/null -w '%{http_code}' "$GATEWAY/v1/skus?ids=$RANDOM_IDS")"
  echo "   đường đọc khi tắt replica: list=$R5_LIST skus=$R5_SKU detail=$R5_DETAIL"
  echo "list=$R5_LIST skus=$R5_SKU detail=$R5_DETAIL" > "$OUT/r5-endpoints.txt"
  if [ "$R5_LIST" = "200" ] && [ "$R5_SKU" = "200" ]; then
    ok "R5c đường đọc vẫn 200 khi replica tắt (đi primary)"
  else
    bad "R5c đường đọc khi tắt replica" "list=$R5_LIST skus=$R5_SKU (cần 200)"
  fi

  echo "   chạy e2e-smoke.sh (log: $OUT/r5-e2e-smoke.log)"
  if bash "$REPO_ROOT/tools/e2e-smoke.sh" > "$OUT/r5-e2e-smoke.log" 2>&1; then
    ok "R5d e2e-smoke xanh khi replica tắt ($(grep -c 'PASS' "$OUT/r5-e2e-smoke.log") PASS)"
  else
    bad "R5d e2e-smoke" "đỏ khi tắt replica — xem $OUT/r5-e2e-smoke.log"
  fi

  restore_replica
  http_do GET "$CATALOG/debug/replication"
  R5_BACK="$(json_field enabled)"
  echo "   bật lại replica → /debug/replication enabled=$R5_BACK"
  if [ "$R5_BACK" = "True" ] || [ "$R5_BACK" = "true" ]; then
    ok "R5e đã bật lại replica (enabled=true), lag sampler chạy lại"
  else
    bad "R5e bật lại replica" "enabled=$R5_BACK (cần true)"
  fi
  trap 'set_log_statement "$PRIMARY_CONTAINER" none; set_log_statement "$REPLICA_CONTAINER" none; rm -f "$TMP_BODY"' EXIT
fi

echo
echo "== Kết quả: $PASS PASS / $FAIL FAIL · raw=$OUT"
exit $(( FAIL > 0 ? 1 : 0 ))
