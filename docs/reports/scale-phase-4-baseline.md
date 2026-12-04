# Baseline Phase 4 — điểm vỡ của hệ **trước khi** tối ưu (`SL-4.1`)

> Mọi số dưới đây lấy từ `bash tools/load.sh --scenario …` trên stack `docker compose` tại commit
> **`3a05d7f`** (chưa có cache / rate limit / read replica — đúng nghĩa baseline).
> Raw: `/tmp/load-<scenario>-<ts>/` (mỗi bậc 1 thư mục: `summary.json` · `k6.log` · `cpu.txt` ·
> `pg.txt` · `exit-code.txt`). Chạy lại: xem §8.

## TL;DR

| Câu hỏi | Trả lời bằng số |
|---|---|
| Điểm vỡ đầu tiên ở đâu? | **Đọc: 200 VU** (catalog p99 **190 ms** > 150 · search p99 **177 ms**) · **Ghi: 100 VU** (checkout p99 **762 ms** > 500) |
| RPS ngay **trước** điểm vỡ | catalog **3.796** · search **4.758** · checkout **225** req/s |
| Quy đổi NFR 50.000 RPS | **1/13** (catalog) · **1/11** (search) · **1/222** (checkout) |
| Nghẽn ở đâu? | Đọc: CPU `catalog-service` + `api-gateway` (hàng đợi chung — p50 của **3 endpoint giống hệt nhau**) · Ghi: chuỗi saga đồng bộ (`order-service` + Postgres + RabbitMQ) |
| DB có phải nghẽn? | **Không**: `lock-wait = 0`, buffer hit ratio **99,9–100%**, `conn` 18–34 (pool chưa cạn), `active` đỉnh 8 |
| k6 có phải điểm vỡ (client)? | **Không**: CPU k6 14–168% (0,14–1,7 core / 12 core), ngưỡng cảnh báo 800% |
| Có lỗi 5xx/409/422 không? | **Không**: error **0,00%** ở **mọi** bậc của cả 3 scenario ⇒ vỡ là do **latency**, không phải do lỗi |

**Điều đáng nhớ nhất**: checkout bão hoà ở **225 req/s** — chỉ **1/222** mục tiêu NFR. Đây là con số
định lượng cho câu "saga đồng bộ đắt": 3 scenario đọc đạt 1/11–1/13, ghi đạt 1/222 ⇒ **chênh ~18×**.
Mọi tối ưu Phase 4 (`SL-4.2` cache, `SL-4.3` rate limit, `SL-4.7/4.8` flash sale) phải so với bảng này.

## 1. Điều kiện đo

| Thông số | Giá trị |
|---|---|
| commit | `3a05d7f` (Phase 4 chưa sửa code service nào) |
| thời điểm | 2026-11-12, 14:36–15:10 UTC |
| máy | WSL2 · Intel i5-12600K · **12 thread** · 19,5 GB · Docker Engine 29.9.3 |
| stack | `docker compose` 13 container: Postgres 16 · Redis 7 · RabbitMQ 4 · 10 service Java (JVM mặc định) |
| client | `grafana/k6:latest` chạy **trong** network `shoplab-net` (gọi `http://api-gateway:8080`), không cài vào máy |
| dataset | seed `tools/load/seed.sh`: 20 category · **1.000 product** · **2.000 SKU** · **400 buyer** (200 theo chuẩn + 200 đệm) · tồn kho 1.000/SKU · index search 1.029 row |
| seed fingerprint | `d1412cc7427a84a8` (chạy seed lần 2 ra **đúng** số này ⇒ không tạo row mới) |
| bậc VU | `50 → 100 → 200 → 400`, mỗi bậc **hold 60 s** sau ramp 5 s |
| cửa sổ đo | **65 s** /bậc ⇒ RPS = `số request ÷ 65`. Ramp 5 s làm pha loãng ≤ **8%** (nêu rõ, không giấu) |
| ngưỡng vỡ | `error > 1%` **hoặc** p99 > NFR (read **150 ms**, checkout **500 ms**) |
| warm-up | 10 VU × 20 s trước bậc 50 (JVM/connection pool nóng) — **không** tính vào bảng |
| p99 | percentile do k6 tính (`summaryTrendStats` khai `p(95)`, `p(99)`) |

## 2. `read-catalog` — 60% list · 20% detail · 20% batch SKU

| VU | RPS | p50 (ms) | p95 (ms) | p99 (ms) | error % | k6 CPU max % |
|---|---|---|---|---|---|---|
| 50 | **3.842,9** | 11,9 | 25,5 | 35,2 | 0,00 | 125 |
| 100 | **3.795,6** | 24,5 | 57,2 | 81,4 | 0,00 | 132 |
| 200 | 3.505,0 | 53,7 | 132,2 | **189,9** ❌ | 0,00 | 149 |
| 400 | — | — | — | — | — | *không chạy: đã vỡ ở 200* |

- **Điểm vỡ: 200 VU** — p99 189,9 ms > 150 ms (error vẫn 0%).
- **RPS ngay trước điểm vỡ: 3.795 req/s ⇒ 1/13 mục tiêu NFR**; raw `/tmp/load-read-catalog-1794494252`.

**p99 theo endpoint** (đây là chỗ đáng đọc nhất):

| VU | `products_list` | `product_detail` | `skus_lookup` (10 id) |
|---|---|---|---|
| 50 | 35 | 35 | 35 |
| 100 | 81 | 80 | 82 |
| 200 | **190** | **188** | **191** |

Ba endpoint **khác nhau về chi phí query** (list = 1 query + count, detail = 2 query, batch = 1
`IN (10)`) nhưng p99 chênh nhau **< 2%** ⇒ độ trễ **không** đến từ query nào cả, nó đến từ **hàng đợi
phía trước** (CPU/thread pool của gateway + catalog). Nếu nghẽn là 1 câu query thì chỉ endpoint đó
chậm — số đo nói ngược lại. Đây là bằng chứng để **không** đi tối ưu SQL trong Phase 4.

## 3. `read-search` — `GET /v1/search?q=…`

| VU | RPS | p50 (ms) | p95 (ms) | p99 (ms) | error % | k6 CPU max % |
|---|---|---|---|---|---|---|
| 50 | **4.917,3** | 8,4 | 21,7 | 30,7 | 0,00 | 145 |
| 100 | **4.757,5** | 17,5 | 51,9 | 75,7 | 0,00 | 152 |
| 200 | 4.598,3 | 31,0 | 118,9 | **177,3** ❌ | 0,00 | 168 |

- **Điểm vỡ: 200 VU** — p99 177,3 ms > 150 ms.
- **RPS ngay trước điểm vỡ: 4.758 req/s ⇒ 1/11 mục tiêu NFR**. Đây là scenario **nhanh nhất** của hệ:
  `plainto_tsquery` trên index GIN **1.029 row** nằm trọn trong shared buffer ⇒ p50 **8,4 ms** ở 50 VU.
  ⚠️ Index 1.029 row là **nhỏ**: khi dữ liệu thật lớn hơn, con số này sẽ xấu đi — đừng trích
  "search chịu được 4,7k RPS" mà bỏ mất điều kiện dataset.
- So với catalog: search nhanh hơn ~30% ở cùng VU nhưng **vỡ ở cùng bậc** ⇒ hệ vỡ theo **tổng tải**,
  không theo endpoint riêng lẻ.

## 4. `checkout` — `POST /v1/checkout` (1 request/iteration)

| VU | RPS | p50 (ms) | p95 (ms) | p99 (ms) | error % | k6 CPU max % |
|---|---|---|---|---|---|---|
| 50 | **225,2** | 209,6 | 314,7 | 370,9 | 0,00 | 14 |
| 100 | 230,6 | 411,6 | 649,6 | **761,5** ❌ | 0,00 | 15 |
| 200/400 | — | — | — | — | — | *không chạy: đã vỡ ở 100* |

- **Điểm vỡ: 100 VU** — p99 761,5 ms > 500 ms.
- **RPS ngay trước điểm vỡ: 225 req/s ⇒ 1/222 mục tiêu NFR**; raw `/tmp/load-checkout-1794494968`.
- **Dấu hiệu bão hoà kinh điển**: VU ×2 (50→100) mà RPS **+2,4%** (225,2 → 230,6) trong khi **p50 ×1,96**
  (209,6 → 411,6 ms). Throughput không tăng, chỉ thời gian chờ tăng ⇒ hệ đã ở trần, request xếp hàng.

### Vì sao 225 req/s là con số quan trọng nhất của báo cáo

Mỗi checkout là **1 saga đồng bộ**: `GET cart` → `POST /v1/skus` (giá) → `POST /v1/stock/reserve` →
`POST /v1/payment-intents` → insert order + saga + outbox. Ở 225 req/s ⇒ **~1.100 lời gọi HTTP nội bộ/s**
+ ~225 transaction Postgres/s (mỗi transaction nhiều statement). Cùng một máy: đọc **3,8k RPS**, ghi
**0,23k RPS** — chênh **16×**. Đó chính là lý do Phase 4 tồn tại.

## 5. Nghẽn đầu tiên ở đâu — bằng chứng

Cách đo: probe riêng 1 bậc đúng bằng bậc vỡ (200 VU catalog / 100 VU checkout) và sample
`docker stats --no-stream` **mỗi 3 s** cho **mọi** container (không chỉ k6). Số dưới là **đỉnh**.
`CPUPerc` của Docker tính theo **1 core** ⇒ 286% = **2,86 core**.

**`read-catalog` @200 VU** (tái lập: RPS 3.442 · p99 184,9 ms — khớp lần ramp 3.505 / 189,9 ms):

| Container | CPU đỉnh | Đọc |
|---|---|---|
| `catalog-service` | **286%** | đắt nhất — JPA + serialize JSON cho list/detail |
| `api-gateway` | **248%** | mỗi request đi qua nó: JWT verify + proxy |
| `postgres` | **207%** | 2 core cho ~3,4k RPS × ~1,5 query |
| k6 (client) | 195% | **1/6** ngưỡng cảnh báo ⇒ không phải client |
| redis | 4% | chưa dùng ở đường đọc (Phase 4 mới thêm cache) |

**`checkout` @100 VU** (tái lập: RPS 229,8 · p99 764 ms — khớp 230,6 / 761,5):

| Container | CPU đỉnh | Đọc |
|---|---|---|
| `order-service` | **273%** | orchestrate 5 lời gọi + ghi order/saga/outbox |
| `postgres` | **208%** | transaction của saga + `SELECT … FOR UPDATE` của inventory |
| `rabbitmq` | **152%** | outbox relay publish event `order.*` |
| `inventory-service` | 47% | reserve/commit — khoá theo SKU nên không nghẽn toàn cục |
| `api-gateway` | 46% | không phải nút cổ chai ở đường ghi |
| `payment-service` | 36% | mock provider, rất nhẹ |
| `identity-service` | 372% **chỉ 2 sample đầu** | **Bẫy đọc số**: đây là `setup()` login 400 buyer bằng BCrypt trong ~15 s đầu, **không phải** tải checkout. Từ sample 3 trở đi: **0,1–2,4%** |

**Kết luận nghẽn (bằng chứng, không phải phỏng đoán):**

1. **DB không phải nghẽn**: `lock-wait = 0` ở mọi bậc, buffer hit **99,9–100%**, `conn` 18–34 trong khi
   pool tối đa 10/service ⇒ chưa cạn, `pg_stat_activity` `active` đỉnh **8**. Đi tối ưu Postgres lúc này
   là tối ưu sai chỗ.
2. **Đường đọc nghẽn ở CPU tầng service/gateway**, không phải ở query: p99 của 3 endpoint khác nhau
   chênh < 2% (§2) ⇒ request xếp hàng ở cùng một cửa.
3. **Đường ghi nghẽn ở chuỗi saga đồng bộ**: `order-service` 2,7 core + Postgres 2,1 core + RabbitMQ
   1,5 core cho chỉ 230 req/s. Muốn tăng RPS ghi thì phải **bớt lời gọi đồng bộ / bớt transaction**,
   không phải thêm replica đọc.
4. **Client không phải điểm vỡ**: k6 CPU 1,4–2,0 core ở scenario đọc (nặng nhất về RPS), 0,15 core ở
   checkout.

## 6. Điều đáng chú ý & giả định đã chốt

- **Checkout = 1 request/iteration** (không phải 3). Bằng chứng: `POST /v1/checkout` **không xoá giỏ**
  (probe: 3 lần checkout liên tiếp trên cùng 1 giỏ đều **201**), nên giỏ được dựng **1 lần** trong
  `setup()`. Nếu mỗi iteration phải `clear + set item`, p99 đo được là p99 của *3 request* — sai NFR.
  Hệ quả: RPS ở bảng §4 là **RPS của endpoint checkout**, không phải RPS tổng HTTP.
- **400 buyer, không phải 200**: chuẩn phase ghi 200 buyer (dataset), nhưng bậc cao nhất là 400 VU ⇒
  200 buyer sẽ khiến **2 VU dùng chung 1 giỏ** và trả 422 (lỗi harness, dễ đọc sai thành điểm vỡ).
  Seed 400 = 200 theo chuẩn + 200 đệm; mỗi buyer còn có **cặp SKU riêng**. Kết quả: **error 0,00%** ở
  mọi bậc checkout ⇒ giả thuyết "422 do tranh giỏ" đã bị loại bằng số.
- **Baseline không confirm đơn**: reservation hết hạn sau **15 phút** (TTL) và được sweeper nhả ⇒ stock
  tự hồi. `bash tools/load/seed.sh` chạy lại = **reset `on_hand` về 1.000** (PUT là set tuyệt đối). Nhờ
  vậy đo lại được nhiều lần mà không bị "hết hàng" giả.
- **RPS chia cho 65 s** (ramp 5 + hold 60) chứ không dùng `rate` của k6: k6 tính cả thời gian `setup()`
  (login 400 buyer) ⇒ với checkout, dùng `rate` sẽ **báo thấp hơn** thực tế. Ramp làm pha loãng ≤ 8%,
  đã ghi rõ chứ không làm tròn lên.
- **Điểm vỡ ở đây là "vỡ NFR trên máy dev 12 thread"**, không phải "hệ sập". Error vẫn 0,00% khi vỡ ⇒
  hệ chỉ **chậm**, chưa **sai**. Đừng trích con số này như "hệ chịu được X người dùng".

## 7. Chưa làm / ngoài scope

- **Cache (`SL-4.2`), rate limit (`SL-4.3`), read replica (`SL-4.4`), pool/pgbouncer (`SL-4.5`),
  partition (`SL-4.6`), keyset paging (`SL-4.9`)** — baseline phải là hệ **hiện tại**; thêm bất cứ thứ
  gì là làm mất giá trị so sánh.
- **Flash sale** (`SL-4.7`/`4.8`), **metric/dashboard/alert** (Phase 6), **circuit breaker** (Phase 5).
- Baseline **không** đo: GC log/JVM heap, network retransmit, hoặc p99 của từng **service** phía sau
  gateway (chỉ có p99 theo **endpoint**, đo ở client). Muốn chỉ đúng service nào chậm trong saga thì
  cần trace (Phase 6) — hiện chỉ suy được từ CPU + cấu trúc gọi.
- Nợ kỹ thuật phát sinh: xem `TD-37`, `TD-38`, `TD-45`, `TD-46` trong `Backlog.md` §7.
- **pgbouncer chưa có HA/failover/health-based routing** — nếu bật thành mặc định (khi có nhiều instance
  service chạm `max_connections`) thì phải giải quyết trước, không thì pooler thành **điểm chết duy nhất**
  của mọi service dùng nó.

## 8. Chạy lại (2 lệnh + 3 lệnh)

```bash
# 1) dữ liệu (idempotent; lần 2 phải ra cùng fingerprint)
bash tools/load/seed.sh --buyers 400

# 2) đo — mỗi lệnh ~5 phút, tự dừng ở bậc vỡ, in bảng markdown + lưu raw /tmp/load-<scenario>-<ts>/
bash tools/load.sh --scenario read-catalog
bash tools/load.sh --scenario read-search
bash tools/load.sh --scenario checkout
```

Bản nhanh để thử harness (không dùng số này vào báo cáo): `--vus 50 --duration 10 --no-warmup`.

## 9. Sau `SL-4.2` — cache-aside catalog (before/after trên CÙNG image)

Cách đo: **cùng máy, cùng seed (`d1412cc7427a84a8`), cùng một image catalog**, chỉ đổi
`SHOPLAB_CATALOG_CACHE_ENABLED` ⇒ khác biệt đo được **chỉ** do cache, không do commit khác.

```bash
# OFF
SHOPLAB_CATALOG_CACHE_ENABLED=false docker compose -f infra/docker-compose.yml up -d catalog-service
bash tools/load.sh --scenario read-catalog      # raw: /tmp/load-read-catalog-1794502919
# ON
docker compose -f infra/docker-compose.yml up -d catalog-service
bash tools/load.sh --scenario read-catalog      # raw: /tmp/load-read-catalog-1794502428
```

| VU | OFF: RPS · p99 | ON: RPS · p99 | chênh |
|---|---|---|---|
| 50 | 3.288,9 · 42,5 ms | **4.801,2 · 32,3 ms** | +46 % RPS · −24 % p99 |
| 100 | 3.120,1 · 101,2 ms | **4.799,0 · 70,0 ms** | +54 % · **−31 % p99** |
| 200 | 3.267,1 · 189,8 ms ❌ | **4.890,6 · 145,7 ms** | +50 % · −23 % p99 |
| 400 | *(không chạy — đã vỡ ở 200)* | 5.181,6 · 190,1 ms ❌ | **điểm vỡ lùi 1 bậc** |

| Chỉ số | OFF | ON | Ghi chú |
|---|---|---|---|
| Điểm vỡ | **200 VU** | **400 VU** | lùi đúng **1 bậc** (AC: "lùi ≥ 1 bậc") |
| NFR (50.000 ÷ RPS bậc cuối đạt) | 1/16 | **1/10** | bậc cuối đạt: 100 VU (OFF) → 200 VU (ON) |
| p99 bậc cuối đạt | 101,2 ms | 70,0 ms | **−31 %** ⇒ AC "p99 giảm ≥ 30 %" cũng đạt |
| `pg_stat_database.xact_commit` (cả lần đo) | **679.613** | **18.377** | **−97 %** — đây là thứ cache thật sự mua được |
| `pg_stat_activity` active đỉnh | 3 | **0** | catalog gần như không chạm DB khi đọc |
| Cache | — | hit **99,61 %** (3,76 M hit / 14,6 k miss) · bypass 0 · error 0 | đọc từ `/debug/cache` (delta trước/sau) |

**Nghẽn chuyển đi đâu?** Không chuyển vào DB — nó vẫn ở **tầng service/gateway**: p99 của 3 endpoint vẫn bằng nhau
(145/146/146 ms ở 200 VU) ⇒ vẫn là hàng đợi chung, không phải query. Vì vậy bước tiếp theo đúng là chặn tải ở biên
(`SL-4.3` rate limit) và tách tải đọc (`SL-4.4` read replica), **không** phải tối ưu SQL.

**Drill 4 tính chất** (`bash tools/cache-drill.sh --with-fail-open`, raw `/tmp/cache-drill-1794502415`):

```console
PASS [1] D1 hit ratio 99.2% ≥ 80%
PASS [2] D2 stampede: 200 request đồng thời → chỉ 1 lần đọc DB (≤ 2)
PASS [3] D3 invalidation: detail 16 ms · list 29 ms (≤ 1000)
PASS [4] D4 fail-open: 4 endpoint catalog vẫn 200 khi Redis chết
PASS [5] D4b Redis bật lại: cache tự hoạt động lại (hit=1)
```

## 10. `SL-4.5` — connection pool: Hikari × pgbouncer

**Câu hỏi**: pool bao nhiêu thì *hàng đợi xin connection* bắt đầu ăn vào p99 — và pgbouncer có cứu được không?

**Cách đo** (`bash tools/pool-drill.sh --with-pgbouncer …`, raw `/tmp/pool-drill-1796223319` + `/tmp/pool-final`):

- Cùng seed (`1.000 product · 2.000 SKU · 200 buyer`), cùng client k6; mỗi lượt **hold 45 s** (+5 s ramp).
- Rate limit gateway **TẮT** (k6 đi từ 1 IP ⇒ xô IP sẽ chặn chính phép đo — bài học `SL-4.3`).
- **Restock trước MỖI lượt checkout**: mỗi đơn trừ tồn kho thật, và `reserved` chỉ giảm khi commit/sweeper
  expire (payment window 15 m). Không reset thì lượt sau trả `409 không đủ hàng` và `err 98 %` — **artifact của
  phép đo**, không phải hệ hỏng (đã gặp thật).
- Sample `pg_stat_activity` mỗi 2 s (total / active / idle-in-tx / lock-wait) + CPU container Postgres.

### 10.1. Ma trận Hikari (pool ghi = pool đọc = P)

| pool | scenario | VU | RPS | p50 | p95 | p99 | conn max | active max | pg CPU max |
|---|---|---|---|---|---|---|---|---|---|
| 10 | read-catalog | 100 | 4.515 | 15,8 | 53,9 | **106,7** | 38 | 2 | 3 % |
| 10 | read-catalog | 200 | 5.558 | 23,5 | 99,4 | **144,9** | 38 | 2 | 10 % |
| 10 | checkout | 20 | 234,7 | 77,8 | 106,6 | **126,4** | 47 | 18 | 203 % |
| 10 | checkout | 40 | 263,4 | 142,2 | 205,5 | **249,4** | 48 | 16 | 215 % |
| 20 | read-catalog | 100 | **6.138** | 12,9 | 33,6 | **54,9** | 47 | 3 | 44 % |
| 20 | read-catalog | 200 | 6.571 | 22,1 | 75,0 | **107,7** | 47 | 3 | 15 % |
| 20 | checkout | 20 | 264,5 | 67,7 | 98,6 | **118,9** | 68 | 21 | 260 % |
| 20 | checkout | 40 | 288,1 | 126,2 | 187,7 | **249,7** | 68 | 30 | 276 % |
| 50 | read-catalog | 100 | 5.210 | 13,7 | 45,8 | 79,3 | 48 | 3 | 38 % |
| 50 | read-catalog | 200 | 5.990 | 26,6 | 74,4 | 103,6 | 53 | 2 | 17 % |
| 50 | checkout | 20 | 236,4 | 74,7 | 113,4 | 140,6 | 75 | 21 | 233 % |
| 50 | checkout | 40 | 297,3 | 123,8 | 171,3 | **225,9** | **94** | 39 | 303 % |

**Đọc bảng này đúng cách**: p99 read ở `pool 10` (106,7 ms) không phải vì **pool ghi** — đường đọc đi
**replica** (`SL-4.4`) và trong phép đo này pool replica cũng = 10. Muốn tách bạch thì xem §10.2 (quét riêng
pool replica, pool ghi cố định 5).

### 10.2. Quét riêng pool **replica** (pool ghi cố định 5) — đây là phát hiện chính

| replica pool | VU | RPS | p99 | ghi chú |
|---|---|---|---|---|
| **5** (default cũ từ `SL-4.4`) | 100 | 4.937 | **94,0 ms** | p99 gấp **1,9×** so với 20 |
| **5** | 200 | 5.639 | **148,1 ms** | sát NFR 150 ms |
| **20** | 100 | **6.211** | **50,8 ms** | −46 % p99, +26 % RPS |
| **20** | 200 | **7.082** | **97,5 ms** | |
| 50 | 100 | 6.436 | 54,3 ms | không tốt hơn 20 |
| 50 | 200 | 7.079 | 87,0 ms | trong nhiễu của 20 |

⇒ **Pool 5 là nút cổ chai thật của đường đọc** (hàng đợi xin connection: `active` chỉ 2 nhưng p99 gấp đôi ⇒
request xếp hàng ở Hikari, không phải ở DB). **20 là mức đủ** (50 không thêm gì).

### 10.3. pgbouncer (transaction mode, server pool 5) vs Hikari pool 20 — cùng tải

| scenario | Hikari 20 (trực tiếp) | qua pgbouncer | nhận xét |
|---|---|---|---|
| read-catalog 100 VU | 6.138 · p99 54,9 · **conn 47** | 5.137 · p99 97,4 · **conn 29** | p99 kém hơn (nhiễu +1 hop), connection **−38 %** |
| read-catalog 200 VU | 6.571 · p99 107,7 · conn 47 | **6.854** · p99 100,0 · conn 25 | tương đương, conn **−47 %** |
| checkout 20 VU | **264,5** · p99 **118,9** | 137,4 · p99 **190,4** | **RPS −48 %, p99 +60 %** |
| checkout 40 VU | **288,1** · p99 **249,7** | 148,3 · p99 **368,4** | **RPS −49 %, p99 +48 %** |

- **Vì sao ghi chậm đi một nửa**: pgbouncer chỉ giữ **5 connection/server** (`db order conn max = 5`),
  trong khi 20 client connection của Hikari cùng dồn transaction ghi vào 5 backend ⇒ xếp hàng ở pooler.
  Bằng chứng phụ ở replica: `pg_stat_activity` trên replica thấy **đúng 5** session từ IP của
  `pgbouncer-replica` trong khi catalog giữ 20 client connection — multiplexing có thật.
- **Kết luận về pooler**: pgbouncer mua **số connection**, không mua p99. Nó chỉ đáng khi **Σ pool các
  service/instance** tiến gần `max_connections` (vd nhiều JVM/container, autoscaling) — và khi đó server
  pool phải **≥ nhu cầu thật của workload ghi**, không thì chính nó thành nút cổ chai.

### 10.4. Pool tối thiểu (AC) + khuyến nghị cấu hình

- **Pool ghi tối thiểu**: `10` — p99 checkout 40 VU: pool 10 = **249,4 ms** vs pool 50 = **225,9 ms** (chênh 10,4 %,
  ngay ranh giới ngưỡng 10 %); RPS 263 vs 297 (+13 % khi lên 50 nhưng `conn max` **94/100**). Nghẽn ở 200–300 %
  CPU Postgres ⇒ **không phải nghẽn pool**.
- **Pool đọc tối thiểu**: **`20`** — p99 50,8 ms (100 VU) / 97,5 ms (200 VU), tốt hơn hẳn 5 và ngang 50.
- **`pool = 50` không nên dùng**: chỉ +0…13 % RPS trong nhiễu, nhưng Σ connection chạm **94/100** — đổi "nghẽn
  pool" thành "`too many clients`" đúng như cảnh báo trong ticket.
- **Σ connection vs `max_connections=100`** (sau thay đổi): primary ≈ **42** (catalog 5 · order 6 · inventory/promotion/
  payment 6 · identity 5 · notification/search 4) · replica ≈ **40** (catalog 20 + order 20). Còn dư địa, nhưng
  **đừng** nâng pool ghi lên 50: 5 service × 50 = vượt 100 ngay.
- **Đã đổi default**: `DB_REPLICA_POOL_MAX_SIZE` **5 → 20** (`application.yml` của catalog/order + compose +
  `.env.example`) vì có bằng chứng định lượng; **giữ nguyên** pool ghi 5/6 (không có bằng chứng đủ mạnh để
  nới, và 10 chỉ hơn trong nhiễu).
- **pgbouncer**: giữ ở dạng **profile opt-in** (`--profile pgbouncer`), không bật mặc định. Nếu dùng: server pool
  ≥ 20 cho workload ghi + URL có `prepareThreshold=0`.

### 10.5. Bẫy đã kiểm chứng

- **`prepareThreshold=0`**: với pgbouncer **1.26.1** ở đây, 300 request song song (mỗi request 1 query DB, `q`
  unique để cache luôn miss) vẫn **200 OK**, log **0** dòng `already exists` ⇒ bẫy trong ticket là thật với pooler
  **< 1.21**, còn bản mới đã tự xử lý. Vẫn giữ `prepareThreshold=0` trong `infra/docker-compose.pgbouncer.yml`:
  nó vô hại và bảo đảm không phụ thuộc phiên bản pooler.
- **Env chỉ vào container khi được KHAI BÁO**: `SPRING_DATASOURCE_URL=… docker compose up` **không** có tác dụng
  nếu compose không khai biến đó (lần chạy đầu "qua pgbouncer" thực chất vẫn nối thẳng Postgres — số ra giống
  hệt Hikari). Đã tách `infra/docker-compose.pgbouncer.yml` để việc override là tường minh.
- **Đo tải ghi phải reset dữ liệu**: `reserved` chạm trần ⇒ 409 hàng loạt (xem đầu §10).

## 11. `SL-4.6` — partition `orders` theo tháng + pruning

### 11.1. Dữ liệu & migration

| Hạng mục | Trước | Sau |
|---|---|---|
| `relkind` của `orders` | `r` (bảng thường) | **`p`** (partitioned) |
| Số partition | 0 | **15** (`orders_2026_01` … `orders_2027_03`) |
| Row | 174.266 | **174.266** |
| `sum(total)` | 37.522.938.000,00 | **37.522.938.000,00** |

Dataset: 162.266 đơn có sẵn (dồn tháng 2026‑12 do các drill trước) + **12.000 đơn do drill seed** trải **12 tháng**
(1.000/tháng) cho một buyer, để offset sâu có nghĩa. Seed bằng SQL — cần **khối lượng row**, không cần đi qua
đường ghi (khác `seed.sh`, ở đó chính đường ghi là thứ được đo).

Migration `V6` chạy 6,2 s; log thật:

```
Migrating schema "public" to version "6 - partition orders by month"
DB: V6: đã tạo 14 partition cho orders
DB: V6: migrate OK — 174266 row, sum(total) = 37522938000.00
Successfully applied 1 migration to schema "public", now at version v6 (execution time 00:06.205s)
partition orders: đã tạo orders_2027_03 (2027-03-01T00:00:00Z → 2027-04-01T00:00:00Z)
partition orders: tổng partition hiện có 15
```

Hai dòng cuối là **job** (`OrderPartitionMaintenance`) chạy lúc khởi động — migration tạo tới `now + 2 tháng`,
job bù thêm tháng thứ 3. Assert `count` + `sum(total)` nằm **trong** migration: lệch là `RAISE EXCEPTION`, app
không lên (fail-closed).

### 11.2. Pruning — `EXPLAIN (ANALYZE, BUFFERS)`

Cùng SQL mà repository phát ra (`order by created_at desc, id`), cùng dataset:

| Truy vấn | Trước migrate | Sau migrate |
|---|---|---|
| buyer, **không** filter, offset 10.000 | Bitmap Heap Scan + Sort (`quicksort`, 3,5 MB) trên 17.826 row → **50,5 ms** | Append **15 partition** + Sort → **10,1 ms** |
| buyer **+ `from`/`to`** 1 tháng, offset 800 | Index scan `ix_orders_user_created` → **0,353 ms** | **1 partition** (`orders_2026_11`) → **0,185 ms** |
| admin, **không** filter, offset 20.000 | Gather Merge + **Sort external merge 8,7 MB (ra đĩa)** → **30,6 ms** | Append 15 partition, index `(created_at DESC, id)` → **4,9 ms** |
| admin **+ `from`/`to`** tháng hiện tại, offset 10.000 | **25,7 ms** | **1 partition** → **2,4 ms** |

Đọc bảng này đúng cách:

- **Có `created_at` trong WHERE ⇒ 1 partition.** Đây là toàn bộ lý do partition tồn tại.
- **Không có `created_at` ⇒ mở cả 15 partition** (dòng 1 và 3). Không tệ hơn trước (nhờ index + bảng nhỏ hơn
  nằm gọn trong cache), nhưng **không có pruning** — đúng cảnh báo trong ticket.
- **Trung thực về nguồn gốc cải thiện ở dòng 3**: một phần lớn là do migration tạo thêm index
  `ix_orders_created (created_at DESC, id)`. Trước đó `order by created_at` toàn bảng **không có index nào dùng
  được** ⇒ sort 8,7 MB ra đĩa. Nếu chỉ partition mà không thêm index thì mức giảm sẽ nhỏ hơn nhiều.

### 11.3. p99 `GET /v1/orders` (k6, 20 VU, 45 s, cùng buổi đo)

| Phase | Variant | RPS | p50 | p95 | p99 | err |
|---|---|---|---|---|---|---|
| before | buyer, không filter, page 500 | 684,0 | 25,8 | 45,4 | **59,2 ms** | 0,00 % |
| after | buyer, không filter, page 500 | 972,3 | 17,9 | 33,0 | **43,7 ms** | 0,00 % |
| before | buyer, `from`/`to` = tháng trước, page 40 | 1.037,5 | 17,3 | 28,3 | **34,9 ms** | 0,00 % |
| after | buyer, `from`/`to` = tháng trước, page 40 | 1.992,5 | 8,9 | 14,7 | **18,3 ms** | 0,00 % |

- **Có filter: p99 34,9 → 18,3 ms (−48 %)**, RPS ×1,9 ⇒ đạt AC (≥ 30 %).
- **Không filter: p99 59,2 → 43,7 ms (−26 %)**, RPS +42 % — dưới ngưỡng 30 %, và **đó là kết luận đúng**:
  không có cột partition trong WHERE thì pruning không xảy ra.
- `before` chạy trên **image cũ**: nó bỏ qua `from`/`to` (Spring MVC không bind param lạ), nên hai dòng `before`
  là "hành vi hiện tại" — không phải "đã có filter". Đây là cách duy nhất so được cùng client, cùng request
  shape mà không phải dựng schema thứ hai.

### 11.4. Tháng kế tiếp

```
-- check: insert 1 đơn vào tháng kế tiếp (created_at=2027-01-01T00:00:00Z)
6fa28110-e4de-4055-9dae-1854e51f8b31 @ 2027-01-01 00:00:00+00
INSERT 0 1
   OK: insert vào tháng kế tiếp thành công (partition đã được tạo trước)
```

### 11.5. Khuyến nghị

- **Giữ `from`/`to` bắt buộc về mặt vận hành** (client nên luôn truyền): list "đơn của tôi trong 3 tháng gần
  nhất" là truy vấn thật, và nó rẻ hơn ~2× ở p99.
- **`partitionAheadMonths = 3`** + job chạy **cả lúc khởi động**: thiếu partition = ghi đơn chết, nên thà gọi
  thừa (`CREATE TABLE IF NOT EXISTS`).
- **Không** dùng `DEFAULT` partition (lý do trong Learning note của ticket).
- Việc **không prune được** của `GET /v1/orders/{id}` (tra theo `id` không có `created_at`) là giới hạn đã biết
  ⇒ `TD-47`.

### 11.6. Bẫy đã kiểm chứng

- **FK composite là bắt buộc, không phải lựa chọn**: `order_items` và `order_status_history` phải mang thêm
  `order_created_at` thì mới trỏ được vào PK `(id, created_at)`. Muốn tránh round-trip đọc thêm, `markStatus`
  dùng `UPDATE … RETURNING created_at`.
- **Cận partition phải là UTC tường minh** (`...T00:00:00Z`): dùng `date_trunc` theo timezone của server sẽ
  tạo "lỗ hổng" quanh giao tháng ⇒ insert rơi vào đúng lỗ đó và chết.
- **`e2e-async` recreate cả Postgres**: `set_fail_mode()` gọi `compose up -d notification-service` **không** có
  `--no-deps`; khi compose config drift (ở đây: diff local `restart: "no"`), compose recreate **dependency**,
  gồm `postgres` ⇒ DB restart giữa bài e2e ⇒ 500/400/401 giả (`e2e-async` FAIL 4/9). Chạy lại sau
  `docker compose up -d --wait` ⇒ 48/48. Ghi `TD-48`.

