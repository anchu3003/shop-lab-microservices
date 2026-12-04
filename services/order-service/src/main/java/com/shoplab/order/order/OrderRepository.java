package com.shoplab.order.order;

import java.time.Instant;
import java.util.List;
import java.util.Optional;
import java.util.UUID;

/**
 * Truy cập {@code orders} + {@code order_items} + {@code order_status_history}.
 *
 * <p>Đổi trạng thái dùng compare-and-set {@code WHERE status = :from} (cùng pattern
 * inventory/promotion): hai request chuyển trạng thái đồng thời thì chỉ một cái thắng, cái còn lại
 * thấy 0 row ⇒ service đọc lại để trả kết quả đúng (idempotent nếu trùng đích, 409 nếu lệch).
 */
public interface OrderRepository {

  Optional<OrderRecord> findById(UUID orderId);

  List<OrderItemRecord> findItems(UUID orderId);

  /** Tạo header + items **trong cùng transaction** của caller. */
  void insert(OrderRecord order, List<OrderItemRecord> items);

  /**
   * Compare-and-set trạng thái (chỉ đổi khi trạng thái hiện tại còn là {@code from}).
   *
   * <p>Trả về {@code created_at} của đơn thay vì số row: đơn partitioned theo tháng nên {@code
   * order_status_history} phải ghi kèm {@code order_created_at} (FK composite — xem
   * `V6__partition_orders_by_month.sql`). Lấy luôn trong câu UPDATE bằng {@code RETURNING} ⇒ không
   * thêm round-trip, không phải đọc lại đơn.
   *
   * @return {@code created_at} của đơn nếu chuyển được; empty nếu trạng thái hiện tại không còn là
   *     {@code from} (khi đó caller tự đọc lại để trả kết quả đúng)
   */
  Optional<Instant> markStatus(UUID orderId, OrderStatus from, OrderStatus to, Instant now);

  /** Gắn payment intent vào order (saga checkout tạo order trước khi có intent). */
  void attachPaymentIntent(UUID orderId, UUID paymentIntentId, Instant now);

  /**
   * @param orderCreatedAt {@code orders.created_at} của đơn — một phần của FK composite, thiếu nó
   *     thì insert bị từ chối (đúng ý: history không thể trỏ tới đơn ở partition khác)
   */
  void insertHistory(
      UUID orderId,
      Instant orderCreatedAt,
      OrderStatus from,
      OrderStatus to,
      String reason,
      Instant now);

  /**
   * Danh sách đơn của một user, mới nhất trước (admin truyền userId = null để lấy tất cả).
   *
   * <p>{@code from}/{@code to} là <b>phần bắt buộc để có partition pruning</b>: thiếu chúng thì
   * Postgres đọc mọi partition (`orders` là bảng RANGE theo {@code created_at}). {@code null} =
   * không lọc — giữ hành vi cũ, nhưng chấp nhận quét toàn bộ (xem `EXPLAIN` trong báo cáo SL-4.6).
   */
  List<OrderRecord> findByUser(UUID userId, Instant from, Instant to, int offset, int limit);

  /**
   * Đếm cho pagination — cùng bộ lọc với {@link #findByUser} để {@code totalPages} khớp dữ liệu.
   */
  long countByUser(UUID userId, Instant from, Instant to);
}
