#!/usr/bin/env bash
# ==============================================================================
# pool-drill.sh — đo **điểm gãy của connection pool** (Hikari) và tác dụng của pgbouncer (SL-4.5)
#
# Câu hỏi của ticket, trả lời bằng số:
#   P1  pool ∈ {10, 20, 50} khác nhau thế nào về p99 + throughput (read + write)?
#       "Điểm gãy của pool" = p99 phình **và** connection `active` chạm trần **trong khi CPU
#       Postgres chưa bão hoà** ⇒ hàng đợi xin connection, không phải query (Backlog §SL-4.5).
#   P2  pgbouncer (transaction mode) có cứu được không? Đo ở CÙNG tải với Hikari pool 20 nhưng
#       pooler chỉ giữ 5 connection/server ⇒ so p99 + số connection thật trên Postgres.
#
# Chạy (stack đã up, đã `bash tools/load/seed.sh`):
#   bash tools/pool-drill.sh                        # P1: 10,20,50 × 4 lượt (~15 phút)
#   bash tools/pool-drill.sh --with-pgbouncer       # + P2 (~5 phút nữa)
#   bash tools/pool-drill.sh --pool-sizes 10,50 --duration 30    # bản rút gọn
#
# Raw: /tmp/pool-drill-<ts>/... (mỗi lượt: summary.json · k6.log · pg.txt; bảng cuối ở result.tsv)
#
# Nguyên tắc đo (giống `load.sh`/`replica-drill.sh`):
#   - Mọi lượt dùng cùng seed, cùng client k6, cùng bậc VU; **so trong cùng buổi đo** — số tuyệt
#     đối phụ thuộc máy, đừng so với báo cáo cũ.
#   - Rate limit ở gateway PHẢI tắt: k6 đi từ 1 IP nên xô IP sẽ chặn chính phép đo (bài học SL-4.3).
#   - Cuối cùng LUÔN trả cấu hình về default (pool + rate limit), kể cả khi script chết giữa đường.
# ==============================================================================
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_FILE="${ENV_FILE:-$REPO_ROOT/.env}"
if [ -f "$ENV_FILE" ]; then set -a; . "$ENV_FILE"; set +a; fi

COMPOSE=(docker compose -f "$REPO_ROOT/infra/docker-compose.yml" --env-file "$ENV_FILE")
# Override thêm khi đo qua pooler (biến env chỉ vào container nếu được KHAI BÁO trong compose).
COMPOSE_PGB=(docker compose -f "$REPO_ROOT/infra/docker-compose.yml"
  -f "$REPO_ROOT/infra/docker-compose.pgbouncer.yml" --env-file "$ENV_FILE")
GATEWAY="${GATEWAY:-http://localhost:8080}"
CATALOG="${CATALOG:-http://localhost:8082}"
ORDER="${ORDER:-http://localhost:8087}"
PGUTIL_CONTAINER="${PGUTIL_CONTAINER:-shoplab-postgres}"
PG_USER="${POSTGRES_USER:-shoplab}"
PG_PASSWORD="${POSTGRES_PASSWORD:-}"
K6_IMAGE="${K6_IMAGE:-grafana/k6:latest}"
NETWORK="${NETWORK:-shoplab-net}"
SEED_DIR="${SEED_DIR:-/tmp/load-seed}"

POOL_SIZES="10,20,50"
PGBOUNCER_POOL="${PGBOUNCER_POOL:-20}"
PGBOUNCER_SERVER_POOL="${PGBOUNCER_SERVER_POOL:-5}"
DURATION=45
RAMP=5
WITH_PGBOUNCER=0
ONLY_PGBOUNCER=0
REPLICA_SWEEP=0
APPEND=0
TS="$(date +%s)"
OUT="${OUT_DIR:-/tmp/pool-drill-${TS}}"

while [ $# -gt 0 ]; do
  case "$1" in
    --pool-sizes)     POOL_SIZES="${2:-10,20,50}"; shift 2 ;;
    --duration)       DURATION="${2:-45}"; shift 2 ;;
    --with-pgbouncer) WITH_PGBOUNCER=1; shift ;;
    --only-pgbouncer) WITH_PGBOUNCER=1; ONLY_PGBOUNCER=1; shift ;;
    --replica-sweep)  REPLICA_SWEEP=1; shift ;;
    --replica-pools)  REPLICA_POOLS="${2:-5,20,50}"; shift 2 ;;
    --append)         APPEND=1; shift ;;
    -h|--help)        sed -n '2,28p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) echo "tham số lạ: $1"; exit 2 ;;
  esac
done

mkdir -p "$OUT"
RESULT_TSV="$OUT/result.tsv"
if [ "$APPEND" = "1" ] && [ -f "$RESULT_TSV" ]; then
  echo "-- append vào bảng có sẵn: $RESULT_TSV"
else
  printf 'pool\tscenario\tvu\trps\tp50_ms\tp95_ms\tp99_ms\terr_pct\tmax_conn\tmax_conn_db\tmax_active\tmax_idle_in_tx\tmax_lock_wait\tpg_cpu_max\n' > "$RESULT_TSV"
fi

# ------------------------------------------------------------------------------
# Helpers
# ------------------------------------------------------------------------------
pg() { docker exec -e PGPASSWORD="$PG_PASSWORD" "$PGUTIL_CONTAINER" psql -U "$PG_USER" -d postgres -tA -F'|' -c "$1" 2>/dev/null; }

wait_http() { # url timeout_s
  local i=0
  while [ "$i" -lt "$2" ]; do
    if [ "$(curl -s -o /dev/null -w '%{http_code}' -m 3 "$1" || true)" = "200" ]; then return 0; fi
    i=$((i + 1)); sleep 1
  done
  return 1
}

# Trả cấu hình về default: pool theo default trong application.yml, rate limit bật lại.
restore_defaults() {
  "${COMPOSE[@]}" up -d --no-deps catalog-service order-service api-gateway > /dev/null 2>&1 || true
  wait_http "$CATALOG/health" 180 || true
  wait_http "$ORDER/health" 180 || true
  wait_http "$GATEWAY/health" 120 || true
}
trap 'restore_defaults' EXIT

# Sample mỗi 2 s (psql) + CPU postgres mỗi ~6 s. Ghi `ts|total|catalog|order_db|active|idle_in_tx|lock_wait|pg_cpu`.
start_sampler() { # file
  local file="$1" stop="$1.stop"
  rm -f "$stop"; : > "$file"
  (
    n=0
    while [ ! -f "$stop" ]; do
      row="$(pg "select count(*), count(*) filter (where datname='catalog'), count(*) filter (where datname='order'), count(*) filter (where state='active'), count(*) filter (where state like 'idle in transaction%'), count(*) filter (where wait_event_type='Lock') from pg_stat_activity")"
      cpu=""
      if [ $((n % 3)) -eq 0 ]; then
        cpu="$(docker stats --no-stream --format '{{.CPUPerc}}' "$PGUTIL_CONTAINER" 2>/dev/null | tr -d '%')"
      fi
      printf '%s|%s|%s\n' "$(date +%s)" "${row:-0|0|0|0|0|0}" "${cpu:-}" >> "$file"
      n=$((n + 1))
      sleep 2
    done
  ) &
  SAMPLER_PID=$!
}
stop_sampler() { touch "$1.stop"; wait "$SAMPLER_PID" 2>/dev/null || true; }

# Cột (1-based) trong file sample: 2=total · 3=catalog · 4=order · 5=active · 6=idle-in-tx · 7=lock · 8=cpu
col_max() { awk -F'|' -v c="$2" 'BEGIN{m=0} {v=$c+0; if (v>m) m=v} END{print m}' "$1" 2>/dev/null || echo 0; }
col_max_dec() { awk -F'|' -v c="$2" 'BEGIN{m=0} {v=$c+0; if (v>m) m=v} END{printf "%.0f", m}' "$1" 2>/dev/null || echo 0; }

run_k6() { # dir script vus run_id_tag
  local dir="$1" script="$2" vus="$3" tag="$4"
  mkdir -p "$dir"; chmod 777 "$dir" 2>/dev/null
  local name="shoplab-k6-pool"
  docker rm -f "$name" > /dev/null 2>&1
  docker run -d --name "$name" --network "$NETWORK" \
    -v "$REPO_ROOT/tools/load:/scripts:ro" \
    -v "$SEED_DIR:/seed:ro" \
    -v "$dir:/out" \
    -e BASE_URL="http://api-gateway:8080" \
    -e SEED_FILE=/seed/seed.json \
    -e VUS="$vus" -e DURATION="${DURATION}s" -e RAMP="${RAMP}s" \
    -e RUN_ID="$tag" \
    "$K6_IMAGE" run /scripts/"$script" > "$dir/docker-run.log" 2>&1
  docker wait "$name" > "$dir/exit-code.txt" 2>/dev/null || true
  docker logs "$name" > "$dir/k6.log" 2>&1 || true
  docker rm -f "$name" > /dev/null 2>&1
}

# Đọc summary.json → "rps p50 p95 p99 err" (k6 v1/v2: số có thể nằm trong `values`).
parse_summary() { # summary.json metric count_metric err_kind window
  python3 - "$1" "$2" "$3" "$4" "$5" <<'PY'
import json, sys
path, metric, count_metric, err_kind, window = sys.argv[1:6]
try:
    metrics = json.load(open(path))["metrics"]
except Exception:
    print("0.0\t0.0\t0.0\t0.0\t100.00"); raise SystemExit
def vals(key):
    m = metrics.get(key, {})
    return m.get("values", m) if isinstance(m, dict) else {}
m = vals(metric)
p50, p95, p99 = m.get("med", 0.0), m.get("p(95)", 0.0), m.get("p(99)", 0.0)
count = vals(count_metric).get("count", 0) or 0
rps = count / float(window)
if err_kind == "http_req_failed":
    err = vals("http_req_failed").get("rate", 0.0) * 100
else:
    reqs = vals("checkout_requests").get("count", 0) or 1
    err = (vals(err_kind).get("count", 0) / reqs) * 100
print(f"{rps:.1f}\t{p50:.1f}\t{p95:.1f}\t{p99:.1f}\t{err:.2f}")
PY
}

# Một lượt đo: chạy k6 + sample song song → in 1 dòng bảng + ghi result.tsv
measure() { # pool_label scenario(script) vu
  local label="$1" script="$2" vu="$3"
  local dir="$OUT/${label}-$(basename "$script" .js)-${vu}vu"
  local summary="$dir/summary.json"
  local window=$(( DURATION + RAMP ))
  # Thư mục phải tồn tại TRƯỚC khi sampler ghi mẫu đầu tiên (bug đã gặp ở lần chạy đầu: mất mẫu
  # đầu + stderr "No such file or directory" vì dir được tạo trong run_k6).
  mkdir -p "$dir"; chmod 777 "$dir" 2>/dev/null
  # RUN_ID phải DUY NHẤT theo từng lượt: `Idempotency-Key` của checkout là `<RUN_ID>-<vu>-<iter>`
  # ⇒ trùng RUN_ID thì lượt sau replay 200 thay vì tạo đơn mới ⇒ "error" 88 % là **artifact của
  # phép đo**, không phải hệ hỏng (bug đã gặp ở lần chạy đầu).
  local run_id="pool-$TS-${label}-${script%.js}-${vu}"
  echo "   · $label / ${script%.js} @ ${vu} VU (${DURATION}s)"
  start_sampler "$dir/pg.txt"
  run_k6 "$dir" "$script" "$vu" "$run_id"
  stop_sampler "$dir/pg.txt"
  if [ ! -f "$summary" ]; then
    echo "   ! không có summary.json cho $dir — bỏ qua"
    return 1
  fi
  if [ "${script%.js}" = "checkout" ]; then
    read -r rps p50 p95 p99 err < <(parse_summary "$summary" checkout_ms checkout_requests checkout_fail "$window")
  else
    read -r rps p50 p95 p99 err < <(parse_summary "$summary" http_req_duration http_reqs http_req_failed "$window")
  fi
  local max_conn max_db max_active max_idletx max_lock pg_cpu
  max_conn="$(col_max "$dir/pg.txt" 2)"
  max_db="$(col_max "$dir/pg.txt" 4)"
  max_active="$(col_max "$dir/pg.txt" 5)"
  max_idletx="$(col_max "$dir/pg.txt" 6)"
  max_lock="$(col_max "$dir/pg.txt" 7)"
  pg_cpu="$(col_max_dec "$dir/pg.txt" 8)"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$label" "${script%.js}" "$vu" "$rps" "$p50" "$p95" "$p99" "$err" \
    "$max_conn" "$max_db" "$max_active" "$max_idletx" "$max_lock" "$pg_cpu" >> "$RESULT_TSV"
  printf '   → rps=%s p50=%s p95=%s p99=%s err=%s%% · conn max=%s (db order=%s) active=%s idle-in-tx=%s lock-wait=%s · pg CPU=%s%%\n' \
    "$rps" "$p50" "$p95" "$p99" "$err" "$max_conn" "$max_db" "$max_active" "$max_idletx" "$max_lock" "$pg_cpu"
}

# Áp 1 cấu hình pool rồi chờ service healthy (JVM restart ~40 s).
# Tham số: primary_pool replica_pool [KEY=VAL ...] — env bổ sung được truyền cho compose (substitution).
# `USE_PGB_OVERRIDE=1` ⇒ dựng service với file override trỏ JDBC qua pgbouncer.
apply_pool() { # primary_pool replica_pool [KEY=VAL ...]
  local pool="$1" replica_pool="$2"
  shift 2
  local extra=("$@")
  local -a files=("${COMPOSE[@]}")
  [ "${USE_PGB_OVERRIDE:-0}" = "1" ] && files=("${COMPOSE_PGB[@]}")
  echo "-- dựng lại catalog/order: pool=$pool · replica pool=$replica_pool ${extra[*]:-}"
  env DB_POOL_MAX_SIZE="$pool" DB_REPLICA_POOL_MAX_SIZE="$replica_pool" "${extra[@]}" \
    "${files[@]}" up -d --no-deps catalog-service order-service > /dev/null 2>&1
  wait_http "$CATALOG/health" 180 || echo "   ! catalog không healthy"
  wait_http "$ORDER/health" 180 || echo "   ! order không healthy"
}

# Reset fixture tồn kho cho ĐÚNG các SKU mà k6 dùng (buyer × 2 SKU trong seed.json).
#
# Vì sao BẮT BUỘC: mỗi checkout trừ tồn kho thật. 40 VU × 45 s ≈ 12k đơn ⇒ một lượt đã dùng hết
# 1.000/SKU nếu chỉ có ~40 SKU được dùng đi dùng lại.
#
# Vì sao phải chạm DB thay vì `PUT /v1/stock/{sku}` (đường API của seed): `reserved` chỉ giảm khi
# order **commit** hoặc **sweeper expire** (payment window 15 phút). Trong 3 phút đo, `reserved`
# chạm trần 1.000/SKU **trước khi** sweeper kịp chạy ⇒ available = on_hand − reserved = 0 ⇒ mọi
# checkout trả 409 "không đủ hàng" (đã gặp thật: err 98 % là **artifact của phép đo**, không phải
# hệ hỏng). API không có đường reset `reserved`, nên đây là thao tác **chuẩn bị dữ liệu đo**,
# không phải đường nghiệp vụ.
restock() {
  python3 -c "import json;d=json.load(open('$SEED_DIR/seed.json'));print(','.join(sorted({s for b in d['buyers'] for s in b['skuIds']})))" \
    > "$OUT/restock-skus.csv"
  local ids list
  ids="$(cat "$OUT/restock-skus.csv")"
  if [ -z "$ids" ]; then
    echo "   ! restock: không đọc được SKU từ seed.json ⇒ bỏ qua"
    return 1
  fi
  # 'a','b','c' — quote từng UUID cho mệnh đề IN.
  list="$(printf "%s" "$ids" | sed "s/,/','/g; s/^/'/; s/\$/'/")"
  docker exec -e PGPASSWORD="$PG_PASSWORD" "$PGUTIL_CONTAINER" \
    psql -U "$PG_USER" -d inventory -tAc \
    "update stock set on_hand = 100000, reserved = 0 where sku_id in ($list)" > /dev/null 2>&1 || true
  local n
  n="$(docker exec -e PGPASSWORD="$PG_PASSWORD" "$PGUTIL_CONTAINER" psql -U "$PG_USER" -d inventory -tAc \
    "select count(*) from stock where sku_id in ($list) and on_hand - reserved > 0")"
  echo "   restock: $n SKU → on_hand=100000, reserved=0"
}

echo "== pool drill (SL-4.5) · out=$OUT · pool sizes=$POOL_SIZES · ${DURATION}s/bậc"
if [ ! -f "$SEED_DIR/seed.json" ]; then
  echo "LỖI: thiếu $SEED_DIR/seed.json — chạy: bash tools/load/seed.sh"
  exit 1
fi
echo "-- trạng thái trước khi đo"
pg "select 'max_connections=' || setting from pg_settings where name='max_connections'"
pg "select 'connection hiện tại: ' || count(*) || ' (active ' || count(*) filter (where state='active') || ')' from pg_stat_activity"

# Rate limit phải TẮT cho cả phép đo (k6 đi từ 1 IP). Restore ở trap.
echo "-- tắt rate limit ở gateway (đo tải thật, không đo limiter)"
RATE_LIMIT_ENABLED=false "${COMPOSE[@]}" up -d --no-deps api-gateway > /dev/null 2>&1
wait_http "$GATEWAY/health" 120 || echo "   ! gateway không healthy"

# ------------------------------------------------------------------------------
# P1 — ma trận Hikari: pool × {read-catalog 100/200 VU, checkout 20/40 VU}
# ------------------------------------------------------------------------------
IFS=',' read -r -a POOLS <<< "$POOL_SIZES"
if [ "$ONLY_PGBOUNCER" = "0" ] && [ "$REPLICA_SWEEP" = "0" ]; then
  for pool in "${POOLS[@]}"; do
    apply_pool "$pool" "$pool"
    measure "h$pool" read-catalog.js 100
    measure "h$pool" read-catalog.js 200
    restock
    measure "h$pool" checkout.js 20
    restock
    measure "h$pool" checkout.js 40
  done
fi

# ------------------------------------------------------------------------------
# P1b — quét RIÊNG pool replica (đường đọc đi replica từ SL-4.4) ở pool GHI cố định 5.
# Câu hỏi: 5 connection cho replica (default hiện tại) có đủ? Đây là con số quyết định
# `DB_REPLICA_POOL_MAX_SIZE` trong `.env.example`.
# ------------------------------------------------------------------------------
if [ "$REPLICA_SWEEP" = "1" ]; then
  IFS=',' read -r -a RPOOLS <<< "${REPLICA_POOLS:-5,20,50}"
  for rpool in "${RPOOLS[@]}"; do
    apply_pool 5 "$rpool"
    measure "r$rpool" read-catalog.js 100
    measure "r$rpool" read-catalog.js 200
  done
fi

# ------------------------------------------------------------------------------
# P2 — pgbouncer (transaction mode), opt-in
# ------------------------------------------------------------------------------
if [ "$WITH_PGBOUNCER" = "1" ]; then
  echo "-- P2 pgbouncer: profile 'pgbouncer' · server pool=$PGBOUNCER_SERVER_POOL · service pool=$PGBOUNCER_POOL"
  PGBOUNCER_DEFAULT_POOL_SIZE="$PGBOUNCER_SERVER_POOL" \
    "${COMPOSE[@]}" --profile pgbouncer up -d pgbouncer pgbouncer-replica > /dev/null 2>&1
  for i in $(seq 1 40); do
    st="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{end}}' shoplab-pgbouncer 2>/dev/null || true)"
    [ "$st" = "healthy" ] && break
    sleep 1
  done
  echo "   pgbouncer: $(docker inspect -f '{{.State.Health.Status}}' shoplab-pgbouncer 2>/dev/null) · replica: $(docker inspect -f '{{.State.Health.Status}}' shoplab-pgbouncer-replica 2>/dev/null)"
  echo "   pgbouncer config: $(docker exec shoplab-pgbouncer sh -c "grep -E '^(pool_mode|default_pool_size|max_client_conn)' /etc/pgbouncer/pgbouncer.ini" | tr '\n' ' ')"

  USE_PGB_OVERRIDE=1
  # BẪY (chứng minh bằng lỗi thật TRƯỚC khi đo): transaction pooling + JDBC prepared statement mặc
  # định (`prepareThreshold=5`) ⇒ backend đổi giữa các lần dùng ⇒ "prepared statement S_1 already
  # exists". Đây là lý do URL qua pooler PHẢI có `prepareThreshold=0`.
  echo "-- P2a bẫy prepared statement (cố ý KHÔNG đặt prepareThreshold=0)"
  apply_pool "$PGBOUNCER_POOL" "$PGBOUNCER_POOL" \
    CATALOG_JDBC_URL="jdbc:postgresql://pgbouncer:6432/catalog" \
    CATALOG_READ_JDBC_URL="jdbc:postgresql://pgbouncer-replica:6432/catalog"
  trap_codes=""
  for i in $(seq 1 12); do
    code="$(curl -s -o /dev/null -w '%{http_code}' "$GATEWAY/v1/products?page=0&size=5&q=pgbouncer-trap-$i")"
    trap_codes="$trap_codes $code"
  done
  trap_log="$(docker logs --since 3m shoplab-catalog-service 2>&1 | grep -c 'already exists' || true)"
  echo "   HTTP:${trap_codes} · log 'already exists': ${trap_log} dòng"
  echo "prepared_trap_codes:$trap_codes prepared_trap_log_lines=$trap_log" > "$OUT/p2a-prepared-trap.txt"

  # Đo thật: cùng tải, service pool 20 nhưng pgbouncer chỉ giữ 5 connection/server.
  echo "-- P2b đo qua pgbouncer (prepareThreshold=0)"
  apply_pool "$PGBOUNCER_POOL" "$PGBOUNCER_POOL"
  measure "pgb$PGBOUNCER_POOL" read-catalog.js 100
  measure "pgb$PGBOUNCER_POOL" read-catalog.js 200
  restock
  measure "pgb$PGBOUNCER_POOL" checkout.js 20
  restock
  measure "pgb$PGBOUNCER_POOL" checkout.js 40

  echo "-- tắt profile pgbouncer (trả stack về 15 container)"
  "${COMPOSE[@]}" --profile pgbouncer stop pgbouncer pgbouncer-replica > /dev/null 2>&1 || true
  USE_PGB_OVERRIDE=0
fi

# ------------------------------------------------------------------------------
# Bảng kết quả (markdown) — dùng trực tiếp cho "Kết quả verify" của ticket
# ------------------------------------------------------------------------------
{
  echo "| pool | scenario | VU | RPS | p50 | p95 | p99 | err % | conn max | active max | idle-in-tx | pg CPU max |"
  echo "|---|---|---|---|---|---|---|---|---|---|---|---|"
  tail -n +2 "$RESULT_TSV" | while IFS=$'\t' read -r pool scene vu rps p50 p95 p99 err mconn mdb mact midtx mlock mcpu; do
    echo "| $pool | $scene | $vu | $rps | $p50 | $p95 | $p99 | $err | $mconn | $mact | $midtx | ${mcpu}% |"
  done
} | tee "$OUT/summary.md"

echo
echo "== xong · bảng: $OUT/summary.md · raw: $OUT"
