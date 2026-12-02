# ADR-0011 — Read replica (streaming thật) + routing read/write + đo replica lag

| | |
|---|---|
| **Trạng thái** | Accepted |
| **Ngày** | 2026-12-01 |
| **Liên quan** | `SL-4.4` · `SL-4.1` (baseline) · `SL-4.2` (cache — đọc còn lại mới xuống DB) · `SL-4.5` (connection pool đo trên cả 2 node) · `architecture.md` §7 (bài toán 14) |

## Context

`architecture.md` §3: read:write ≈ **20:1**, peak read 50.000 RPS. Baseline `SL-4.1` đo được điểm vỡ **200 VU**
(p99 189,9 ms > NFR 150) với `catalog-service` 286 % CPU + `api-gateway` 248 % + `postgres` 207 %. Cache-aside
(`SL-4.2`) giảm `xact_commit` của catalog **97 %** — DB rảnh tay hơn hẳn, nhưng **vẫn chỉ có một node**: mọi
connection, mọi transaction, mọi WAL đều nằm trên một Postgres.

Ràng buộc khi tách đọc sang bản sao:

- **Giá trong checkout không được cũ.** `GET /v1/skus?ids=` là GET nhưng dùng để **chốt giá**; đọc replica ở đó là
  bán sai tiền.
- **Phải tắt được** khi replica sự cố — không có "replica chết ⇒ API đọc chết" mà không có đường thoát.
- **Lag phải đo được**, và phải nói rõ ngưỡng nào thì "đọc replica không còn an toàn cho màn hình X".
- **Read-only phải thật**: lỡ route một đường ghi sang replica thì phải **fail**, không được âm thầm ghi vào bản sao
  rồi mất khi replica restart.

## Options

| # | Phương án | Ưu | Nhược | Kết luận |
|---|---|---|---|---|
| A | Không replica; chỉ thêm index/tối ưu query | diff nhỏ nhất | Baseline đã chứng minh p99 của 3 endpoint đọc chênh < 2 % ⇒ nghẽn là **hàng đợi chung**, không phải query | ❌ |
| B | Replica + route theo **HTTP method** (`GET` → replica) | không phải sửa từng endpoint | `GET /v1/skus?ids=` (chốt giá) và `GET /v1/checkout/{id}` (vừa tạo xong) **phải** đọc primary ⇒ sai tiền/sai trạng thái, không có lỗi nào để thấy | ❌ |
| C | **Replica streaming thật + route tường minh từng đường đọc + công tắc env + sampler lag + endpoint debug** | đúng chỗ cần tươi; tắt được bằng 1 env; số đo tái lập | phải khai báo từng route; thêm 1 container + 1 pool; read-your-write **có** độ trễ ở list/detail (đã chấp nhận) | ✅ **Chọn** |
| D | Logical replication / CDC / multi-primary | linh hoạt hơn, replica ghi được | thêm hạ tầng + đổi mô hình consistency; Phase 8 mới cần | ❌ (Phase 8) |
| E | Giả lập lag (delay trong code) để "học" | không cần container | lag là thứ cần **đo**, không phải cần **giả**; số liệu sẽ vô nghĩa | ❌ |

## Decision

### D1 — Streaming replication thật, read-only 2 lớp

`postgres-replica` (Postgres 16) chạy `pg_basebackup -R` một lần khi `PGDATA` rỗng ⇒ sinh `standby.signal` +
`primary_conninfo`, sau đó walreceiver replay liên tục. Server chạy với `hot_standby=on` **và**
`default_transaction_read_only=on`; phía client Hikari cũng `setReadOnly(true)`.

- Role `replicator` (`REPLICATION LOGIN`) tạo bởi `infra/init/02-create-replication-user.sh`; `pg_hba.conf` chỉ mở
  `host replication ... 172.16.0.0/12` (dải Docker), **không** `0.0.0.0/0`.
- Password cho `pg_basebackup`/walreceiver đi qua **`~/.pgpass` (mode 600)**, không nằm trong `primary_conninfo`
  (file trên đĩa) và không nằm trong `argv` (ai `ps` cũng đọc được).
- Healthcheck = `pg_isready` **và** `pg_is_in_recovery()=t`: một replica lỡ chạy ở chế độ primary vẫn "sống" nhưng
  **không** phải replica — đó chính là thứ cần bắt.

### D2 — Routing bọc **chính** datasource của Boot, `lenientFallback=false`

`ReadWriteRoutingDataSource extends AbstractRoutingDataSource`, target PRIMARY = bean `dataSource` mà Spring Boot
tạo từ `spring.datasource.*`. **Không** dựng một pool thứ hai cho primary: hai pool cùng trỏ primary là tự nhân đôi
connection — đúng thứ `SL-4.5` sẽ đi đo, và nó làm phép đo đó vô nghĩa.

Route REPLICA mà không có target replica ⇒ **ném lỗi**, không fallback im lặng. Fallback im lặng biến "đã bật
replica" thành "không request nào đi replica" mà log không có gì.

### D3 — Route khai **tường minh ở controller**, không suy ra từ HTTP method

```java
// catalog — ProductController
@GetMapping("/{id}")
public ProductDetailResponse get(@PathVariable UUID id) {
  return readRouting.onReplica(() -> service.findDetail(id));
}
```

Hai lý do, cả hai đều là bẫy thật:

1. **Phải set route TRƯỚC khi transaction mở connection.** Các method đọc đều `@Transactional(readOnly = true)`;
   transaction manager lấy connection ngay lúc transaction bắt đầu. Set route bên trong method service là **quá
   muộn** — request vẫn đi primary, không có lỗi nào.
2. **Lời gọi nội bộ không bị route nhầm.** Saga checkout đọc giá bằng cách gọi `GET /v1/skus` (primary). Nếu route
   nằm ở tầng repository/service thì mọi đường đọc nội bộ đều có nguy cơ bị đẩy sang replica.

`onReplica` khôi phục route **về đúng giá trị trước đó** (không phải luôn `PRIMARY`) để route lồng nhau vẫn đúng,
và luôn `finally` — thread pool tái sử dụng thread, để lại ThreadLocal là rò rỉ trạng thái sang request sau.

### D4 — Ranh giới "tươi / chấp nhận cũ"

| Đường đọc | Nguồn | Vì sao |
|---|---|---|
| `GET /v1/products` · `GET /v1/products/{id}` · `GET /v1/categories` | **replica** | duyệt/xem sản phẩm: cũ 1–2 s không đổi quyết định mua |
| `GET /v1/skus?ids=` | **primary** | dùng để **chốt giá** trong giỏ/checkout — cũ là bán sai tiền |
| `GET /v1/orders` · `GET /v1/orders/{id}` | **replica** | lịch sử đơn của chính người dùng; cũ vài ms–vài trăm ms chấp nhận được |
| `GET /v1/checkout/{orderId}` | **primary** | client gọi **ngay** sau checkout để hiện tiến trình ⇒ read-your-write |
| mọi `POST/PUT/DELETE` | **primary** | hiển nhiên, nhưng vẫn phải nói: route mặc định là PRIMARY |

`catalog-service` và `order-service` là **hai service duy nhất** route replica. `inventory`/`promotion` không route:
tồn kho và lượt voucher phải tuyệt đối tươi.

### D5 — Không tự fallback; công tắc là **env**

Replica lỗi ⇒ đường đọc 5xx (lỗi nổi lên, không nuốt). Người trực đặt `SHOPLAB_READ_REPLICA_ENABLED=false` rồi
restart ⇒ `enabled=false` thì bean routing **không tồn tại**, JPA/Flyway dùng thẳng `dataSource` như trước
`SL-4.4` — không phải một nhánh code khác, nên không có chuyện "đường tắt chưa bao giờ được test".

Tự động fallback (circuit breaker) để **Phase 5**: nó cần số đo để quyết định, không phải một `try/catch`.

### D6 — Đo lag bằng **hai** thước đo

| Thước đo | Công thức | Trả lời câu gì |
|---|---|---|
| `lag_bytes` | `pg_current_wal_lsn()` (primary) − `pg_last_wal_replay_lsn()` (replica) | "còn bao nhiêu WAL chưa replay" — không phụ thuộc đồng hồ, **so sánh được giữa các lần đo** |
| `replay_delay_ms` | `now() − pg_last_xact_replay_timestamp()` (trên replica) | "transaction cuối được replay đã commit cách đây bao lâu" — **con số người dùng cảm nhận** |

Chỉ số thứ hai mới nói được "màn hình này sẽ thấy dữ liệu cũ bao lâu", nhưng khi hệ **idle** nó tăng vô hạn dù lag
thật bằng 0 ⇒ chỉ có nghĩa khi đang có write. Vì vậy báo cáo luôn kèm **write load** của cửa sổ đo.

Sampler: thread riêng (không dùng `@Scheduled` — `order-service` cấu hình `spring.task.scheduling.pool.size: 1` cho
outbox relay, dùng chung sẽ tranh thread), 1 mẫu/s, cửa sổ 60 mẫu ⇒ p50/p95/max; WARN rate-limit 5 s; đọc ở
`GET /debug/replication` (chỉ khi `SHOPLAB_DEBUG_ENDPOINTS=true`, `@Hidden` khỏi OpenAPI).

## Consequences

### Được — số đo (cùng máy, cùng seed, cùng image, chỉ đổi `SHOPLAB_READ_REPLICA_ENABLED`)

**`read-catalog` — 2 lần chạy liền nhau trên cùng trạng thái máy** (raw: `/tmp/load-read-catalog-1796146026`
ON · `/tmp/load-read-catalog-1796146318` OFF):

| Bậc VU | Replica OFF | Replica ON | Chênh |
|---|---|---|---|
| 50 | 1.461,0 RPS · p99 98,9 ms | 1.495,6 RPS · p99 103,1 ms | +2,4 % RPS · +4,2 ms p99 |
| 100 | 1.444,3 RPS · p99 215,7 ms | 1.614,1 RPS · p99 216,7 ms | **+11,8 % RPS** · +1,0 ms p99 |

- Ở **100 VU** (bậc bão hoà) RPS **+11,8 %** với p99 y nguyên ⇒ phần đọc rời khỏi primary thật sự có tác dụng.
  Ở **50 VU** hệ chưa bão hoà nên chênh nằm trong nhiễu — đúng kỳ vọng, không phải "replica vô dụng".
- ⚠️ **Số tuyệt đối hôm nay thấp hơn báo cáo `SL-4.2`** (1,5 k so với 4,8 k RPS ở 50 VU) vì máy dev đang chạy
  thêm replica + 1 lần seed/load lớn trước đó (load average 8–15 trên 12 thread). Vì vậy **so sánh có nghĩa là
  ON/OFF chạy liền nhau**, không phải so với số tuyệt đối của báo cáo cũ.

**Lag dưới tải** (k6 `read-catalog` 100 VU + `checkout` 10 VU, 60 s: catalog +1.100 xact, order +31.672 xact):

| Node | `lag_bytes` p50/p95/max | `replay_delay_ms` p50/p95/max |
|---|---|---|
| catalog | 704 / 5.344 / **20.720** B | 10 / 27 / **887** ms |
| order | 152 / 5.296 / **39.096** B | 9 / 28 / **329** ms |

⇒ Ngưỡng vận hành chọn: **WARN khi `replay_delay_ms` > 1.000 ms** (`SHOPLAB_REPLICA_LAG_WARN=1s`). Với máy
dev, p95 ~27 ms nên màn hình list/detail an toàn; chỉ khi **max > 1 s** mới là lúc một màn hình cụ thể phải
chuyển về primary. Đây là con số để trả lời câu "đọc replica còn an toàn cho màn hình X không".

**Read-your-write** (drill `R3`): update giá → 20 `GET` ngay ⇒ **0/20 lần còn giá cũ** (giá mới thấy sau
**21–38 ms**); checkout dùng giá mới **ngay request đầu**, `subtotal` khớp tuyệt đối (0 lệch).
**Insert → replica thấy sau 246–366 ms**; ghi vào replica bị từ chối (`cannot execute CREATE TABLE in a
read-only transaction`).

### Mất / phải chấp nhận

- **Read-your-write có độ trễ ở list/detail**: ngay sau khi update, `GET /v1/products/{id}` (cache miss) có thể trả
  giá cũ trong khoảng replica lag. Đánh đổi **đã chấp nhận**, không phải bug — và **không** áp cho checkout (đọc
  primary), nên tiền không bị ảnh hưởng.
- **Thêm 1 container + 1 pool** cho mỗi service route replica: thêm connection tới DB (pool đọc tách riêng), thêm
  bộ nhớ. Đổi lại primary chỉ còn phục vụ ghi + các đường đọc "phải tươi".
- **Không có failover**: replica là điểm chết của đường đọc. Đường thoát là công tắc env (thủ công) tới Phase 5/7.
- **Read-only ở mức vận hành**, không phải ranh giới bảo mật: user `shoplab` vẫn là superuser của cluster,
  `default_transaction_read_only` chỉ là mặc định session.
- **Cần reset volume một lần** khi nâng cấp (init script tạo role replication chỉ chạy lúc volume rỗng) — đã ghi ở
  `.env.example` + compose.

## Revisit

- Khi **p95 `replay_delay_ms` > 1 s ở tải thật** (WARN đã bật sẵn): lúc đó mới cần nói "màn hình X không được đọc
  replica nữa", hoặc nâng replica, hoặc đọc primary có chọn lọc cho màn hình đó.
- Khi **gateway/catalog vẫn là nghẽn sau khi tách đọc** ⇒ bước tiếp theo đúng là `SL-4.5` (connection pool), không
  phải thêm replica thứ hai.
- Khi cần **scale read ngang** (nhiều replica): thêm load balancer đọc + `targetSessionAttrs`, **không** sửa từng
  service — routing nằm ở một chỗ (`ReadRouting`), đây chính là lý do nó ở `service-commons`.
- Khi **failover tự động** thành yêu cầu (Phase 7): patroni/repmgr + health-based routing thay cho công tắc env.
- Khi **`GET /v1/orders` cần read-your-write** (vd màn hình "đơn vừa tạo"): thêm tham số `?primary=1` cho nội bộ,
  không hạ chuẩn toàn hệ.
