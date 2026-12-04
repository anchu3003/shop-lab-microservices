-- =============================================================================
-- V6__partition_orders_by_month.sql — `orders` thành bảng PARTITION theo tháng (SL-4.6)
--
-- Vì sao partition theo `created_at` (RANGE) chứ không theo `user_id`: 99% truy vấn list chỉ cần
--   **đơn gần đây**, và thứ tự thời gian cắt được cả dữ liệu nóng/lạnh (vacuum, index, backup).
--   Hash theo user_id chỉ chia đều chứ không cắt được lịch sử ⇒ để Phase 8 (sharding).
--
-- Ba ràng buộc của Postgres phải nói TRƯỚC, không phát hiện giữa đường:
--   1) Bảng partitioned **bắt buộc** PK/unique chứa cột partition ⇒ `PRIMARY KEY (id, created_at)`.
--   2) FK trỏ tới bảng partitioned phải trỏ tới **đúng bộ cột** đó ⇒ `order_items` và
--      `order_status_history` phải mang thêm `order_created_at` (composite FK). Đây là cái giá của
--      integrity: giữ được `ON DELETE CASCADE` và chặn item mồ côi.
--   3) `insert into orders ...` KHÔNG cần biết partition — declarative tự route theo `created_at`.
--      Nhưng nếu **không có** partition phủ timestamp đó thì insert chết ("no partition of relation")
--      ⇒ phải có job tạo trước (`OrderPartitionMaintenance`).
--
-- Vì sao migrate một phát bằng rename + copy (thay vì create/backfill/swap online): volume dev
--   (162k row) copy trong ~1 s; làm online cần trigger/CDC + double-write — ngoài scope ticket.
--   Ở production: create mới → backfill theo batch → swap trong transaction ngắn, hoặc dùng
--   `pg_partman`/`pg_repack`. Ghi lại để không ai tưởng file này dùng được nguyên xi cho prod.
--
-- Fail-closed: migration ASSERT số row + `sum(total)` trước/sau; lệch ⇒ RAISE EXCEPTION ⇒ app
--   không khởi động được. Thà không lên còn hơn lên với bảng thiếu đơn.
-- =============================================================================

-- 1) Bỏ FK con: chúng trỏ `orders(id)`, không thể trỏ PK composite (điều kiện 1 ở trên).
ALTER TABLE order_items DROP CONSTRAINT order_items_order_id_fkey;
ALTER TABLE order_status_history DROP CONSTRAINT order_status_history_order_id_fkey;

-- 2) Mang `created_at` của đơn xuống bảng con để dựng lại FK dạng composite.
ALTER TABLE order_items ADD COLUMN order_created_at TIMESTAMPTZ;
UPDATE order_items i SET order_created_at = o.created_at FROM orders o WHERE o.id = i.order_id;

ALTER TABLE order_status_history ADD COLUMN order_created_at TIMESTAMPTZ;
UPDATE order_status_history h
   SET order_created_at = o.created_at FROM orders o WHERE o.id = h.order_id;

-- Hàng mồ côi (nếu có) sẽ NULL ⇒ chặn ngay, không đoán.
DO $$
DECLARE
  items_orphans BIGINT;
  history_orphans BIGINT;
BEGIN
  SELECT count(*) INTO items_orphans FROM order_items WHERE order_created_at IS NULL;
  SELECT count(*) INTO history_orphans FROM order_status_history WHERE order_created_at IS NULL;
  IF items_orphans > 0 OR history_orphans > 0 THEN
    RAISE EXCEPTION
      'V6: có row mồ côi (order_items=%, order_status_history=%) — không thể dựng FK composite',
      items_orphans, history_orphans;
  END IF;
END $$;

ALTER TABLE order_items ALTER COLUMN order_created_at SET NOT NULL;
ALTER TABLE order_status_history ALTER COLUMN order_created_at SET NOT NULL;

-- 3) Dựng bảng partitioned mới. Đổi tên bảng cũ + index của nó để không đụng tên.
ALTER TABLE orders RENAME TO orders_legacy;
ALTER INDEX orders_pkey RENAME TO orders_legacy_pkey;
DROP INDEX ix_orders_user_created;

CREATE TABLE orders (
    id                UUID           NOT NULL,
    user_id           UUID           NOT NULL,
    status            VARCHAR(20)    NOT NULL,
    subtotal          NUMERIC(12, 2) NOT NULL,
    discount          NUMERIC(12, 2) NOT NULL DEFAULT 0,
    total             NUMERIC(12, 2) NOT NULL,
    currency          CHAR(3)        NOT NULL,
    idempotency_key   VARCHAR(64)    NOT NULL,
    payment_intent_id UUID,
    created_at        TIMESTAMPTZ    NOT NULL,
    updated_at        TIMESTAMPTZ    NOT NULL,
    -- Cột partition phải nằm trong PK (ràng buộc của Postgres với bảng partitioned).
    -- `id` vẫn là UUID ngẫu nhiên ⇒ thực tế vẫn unique một cột, chỉ là DB không khai được.
    CONSTRAINT orders_pkey PRIMARY KEY (id, created_at),
    CONSTRAINT ck_orders_status
        CHECK (status IN ('PENDING_PAYMENT', 'CONFIRMED', 'CANCELLED', 'EXPIRED')),
    CONSTRAINT ck_orders_amounts_non_negative CHECK (subtotal >= 0 AND discount >= 0 AND total >= 0),
    CONSTRAINT ck_orders_discount_within_subtotal CHECK (discount <= subtotal),
    CONSTRAINT ck_orders_total_consistent CHECK (total = subtotal - discount)
) PARTITION BY RANGE (created_at);

-- 4) Partition cho toàn bộ dải dữ liệu hiện có ∪ [tháng này − 1, tháng này + 2].
--    Cận dùng timestamp UTC tường minh (`...T00:00:00Z`): cận partition là mốc thời gian, phụ thuộc
--    timezone của server sẽ tạo ra "lỗ hổng" đúng vào đêm giao tháng — bẫy kinh điển.
DO $$
DECLARE
  lo_ts   TIMESTAMPTZ;
  hi_ts   TIMESTAMPTZ;
  m       TIMESTAMP;
  m_end   TIMESTAMP;
  created INTEGER := 0;
BEGIN
  SELECT min(created_at), max(created_at) INTO lo_ts, hi_ts FROM orders_legacy;

  m := date_trunc('month', LEAST(
         COALESCE(lo_ts, now()) AT TIME ZONE 'UTC',
         (now() AT TIME ZONE 'UTC') - INTERVAL '1 month'));

  WHILE m <= date_trunc('month', GREATEST(
                   COALESCE(hi_ts, now()) AT TIME ZONE 'UTC',
                   (now() AT TIME ZONE 'UTC') + INTERVAL '2 months')) LOOP
    m_end := m + INTERVAL '1 month';
    EXECUTE format(
      'CREATE TABLE IF NOT EXISTS %I PARTITION OF orders FOR VALUES FROM (%L) TO (%L)',
      'orders_' || to_char(m, 'YYYY_MM'),
      to_char(m, 'YYYY-MM-DD"T00:00:00Z"'),
      to_char(m_end, 'YYYY-MM-DD"T00:00:00Z"'));
    created := created + 1;
    m := m_end;
  END LOOP;

  RAISE NOTICE 'V6: đã tạo % partition cho orders', created;
END $$;

-- 5) Copy dữ liệu + ASSERT trước khi xoá bảng cũ.
INSERT INTO orders (id, user_id, status, subtotal, discount, total, currency, idempotency_key,
                    payment_intent_id, created_at, updated_at)
SELECT id, user_id, status, subtotal, discount, total, currency, idempotency_key,
       payment_intent_id, created_at, updated_at
  FROM orders_legacy;

DO $$
DECLARE
  n_before BIGINT;
  n_after  BIGINT;
  s_before NUMERIC;
  s_after  NUMERIC;
BEGIN
  SELECT count(*), COALESCE(sum(total), 0) INTO n_before, s_before FROM orders_legacy;
  SELECT count(*), COALESCE(sum(total), 0) INTO n_after,  s_after  FROM orders;
  IF n_before <> n_after OR s_before <> s_after THEN
    RAISE EXCEPTION
      'V6: migrate lệch — row % → %, sum(total) % → %', n_before, n_after, s_before, s_after;
  END IF;
  RAISE NOTICE 'V6: migrate OK — % row, sum(total) = %', n_after, s_after;
END $$;

DROP TABLE orders_legacy;

-- 6) Index trên parent (partitioned index ⇒ mỗi partition tự có index con).
--    `ix_orders_user_created` phục vụ "đơn của tôi, mới nhất trước"; `ix_orders_created` phục vụ
--    list admin / báo cáo theo khoảng thời gian (trước đây là seq scan + sort toàn bảng).
CREATE INDEX ix_orders_user_created ON orders (user_id, created_at DESC, id);
CREATE INDEX ix_orders_created ON orders (created_at DESC, id);

-- 7) FK composite (điều kiện 2). ON DELETE CASCADE giữ nguyên hành vi cũ.
ALTER TABLE order_items
  ADD CONSTRAINT order_items_order_fkey
  FOREIGN KEY (order_id, order_created_at) REFERENCES orders (id, created_at) ON DELETE CASCADE;

ALTER TABLE order_status_history
  ADD CONSTRAINT order_status_history_order_fkey
  FOREIGN KEY (order_id, order_created_at) REFERENCES orders (id, created_at) ON DELETE CASCADE;

-- FK composite cần index (order_id, order_created_at) ở bảng con: thiếu nó thì mỗi lần CASCADE
-- hoặc kiểm tra parent là một seq scan trên bảng con.
CREATE INDEX ix_order_items_order_created ON order_items (order_id, order_created_at);
CREATE INDEX ix_order_status_history_order_created
  ON order_status_history (order_id, order_created_at);

