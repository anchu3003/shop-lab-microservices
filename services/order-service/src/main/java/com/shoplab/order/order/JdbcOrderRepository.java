package com.shoplab.order.order;

import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Timestamp;
import java.time.Instant;
import java.util.List;
import java.util.Optional;
import java.util.UUID;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

/** Cài đặt JDBC của {@link OrderRepository}. */
@Repository
public class JdbcOrderRepository implements OrderRepository {

  private static final String SELECT_ORDER =
      """
      select id, user_id, status, subtotal, discount, total, currency, idempotency_key,
             payment_intent_id, created_at, updated_at
        from orders
      """;

  private final JdbcClient jdbc;

  public JdbcOrderRepository(JdbcClient jdbc) {
    this.jdbc = jdbc;
  }

  @Override
  public Optional<OrderRecord> findById(UUID orderId) {
    return jdbc.sql(SELECT_ORDER + " where id = :id")
        .param("id", orderId)
        .query(this::mapOrder)
        .optional();
  }

  @Override
  public List<OrderItemRecord> findItems(UUID orderId) {
    return jdbc.sql(
            """
            select id, sku_id, sku_code, title, unit_price, currency, qty, line_total
              from order_items where order_id = :id order by id
            """)
        .param("id", orderId)
        .query(
            (rs, rowNum) ->
                new OrderItemRecord(
                    rs.getObject("id", UUID.class),
                    rs.getObject("sku_id", UUID.class),
                    rs.getString("sku_code"),
                    rs.getString("title"),
                    rs.getBigDecimal("unit_price"),
                    rs.getString("currency"),
                    rs.getInt("qty"),
                    rs.getBigDecimal("line_total")))
        .list();
  }

  @Override
  public void insert(OrderRecord order, List<OrderItemRecord> items) {
    jdbc.sql(
            """
            insert into orders
              (id, user_id, status, subtotal, discount, total, currency, idempotency_key,
               payment_intent_id, created_at, updated_at)
            values
              (:id, :userId, :status, :subtotal, :discount, :total, :currency, :idempotencyKey,
               :paymentIntentId, :createdAt, :updatedAt)
            """)
        .param("id", order.id())
        .param("userId", order.userId())
        .param("status", order.status().name())
        .param("subtotal", order.subtotal())
        .param("discount", order.discount())
        .param("total", order.total())
        .param("currency", order.currency())
        .param("idempotencyKey", order.idempotencyKey())
        .param("paymentIntentId", order.paymentIntentId(), java.sql.Types.OTHER)
        .param("createdAt", Timestamp.from(order.createdAt()))
        .param("updatedAt", Timestamp.from(order.updatedAt()))
        .update();

    for (OrderItemRecord item : items) {
      jdbc.sql(
              """
              insert into order_items
                (id, order_id, order_created_at, sku_id, sku_code, title, unit_price, currency, qty,
                 line_total)
              values
                (:id, :orderId, :orderCreatedAt, :skuId, :skuCode, :title, :unitPrice, :currency,
                 :qty, :lineTotal)
              """)
          .param("id", item.id())
          .param("orderId", order.id())
          // FK composite (order_id, order_created_at) → orders (id, created_at): item phải mang
          // created_at của đơn, nếu không insert bị từ chối.
          .param("orderCreatedAt", Timestamp.from(order.createdAt()))
          .param("skuId", item.skuId())
          .param("skuCode", item.skuCode())
          .param("title", item.title())
          .param("unitPrice", item.unitPrice())
          .param("currency", item.currency())
          .param("qty", item.qty())
          .param("lineTotal", item.lineTotal())
          .update();
    }
  }

  @Override
  public Optional<Instant> markStatus(UUID orderId, OrderStatus from, OrderStatus to, Instant now) {
    // RETURNING created_at: đơn nằm trong partition theo tháng nên history phải ghi kèm
    // order_created_at (FK composite). Lấy luôn ở đây để không phải SELECT thêm lần nữa.
    return jdbc.sql(
            """
            update orders set status = :to, updated_at = :now
             where id = :id and status = :from
            returning created_at
            """)
        .param("id", orderId)
        .param("from", from.name())
        .param("to", to.name())
        .param("now", Timestamp.from(now))
        .query((rs, rowNum) -> rs.getTimestamp("created_at").toInstant())
        .optional();
  }

  @Override
  public void attachPaymentIntent(UUID orderId, UUID paymentIntentId, Instant now) {
    jdbc.sql(
            """
            update orders set payment_intent_id = :paymentIntentId, updated_at = :now
             where id = :id
            """)
        .param("paymentIntentId", paymentIntentId)
        .param("now", Timestamp.from(now))
        .param("id", orderId)
        .update();
  }

  @Override
  public void insertHistory(
      UUID orderId,
      Instant orderCreatedAt,
      OrderStatus from,
      OrderStatus to,
      String reason,
      Instant now) {
    jdbc.sql(
            """
            insert into order_status_history
              (id, order_id, order_created_at, from_status, to_status, reason, created_at)
            values (:id, :orderId, :orderCreatedAt, :from, :to, :reason, :now)
            """)
        .param("id", UUID.randomUUID())
        .param("orderId", orderId)
        .param("orderCreatedAt", Timestamp.from(orderCreatedAt))
        .param("from", from == null ? null : from.name(), java.sql.Types.VARCHAR)
        .param("to", to.name())
        .param("reason", reason, java.sql.Types.VARCHAR)
        .param("now", Timestamp.from(now))
        .update();
  }

  @Override
  public List<OrderRecord> findByUser(
      UUID userId, Instant from, Instant to, int offset, int limit) {
    // `created_at` trong WHERE là điều kiện để Postgres PRUNE partition (bảng RANGE theo tháng).
    // Không có nó ⇒ quét mọi partition; có nó ⇒ chỉ partition giao với khoảng được mở.
    StringBuilder where = new StringBuilder(" where 1 = 1");
    if (userId != null) {
      where.append(" and user_id = :userId");
    }
    if (from != null) {
      where.append(" and created_at >= :from");
    }
    if (to != null) {
      where.append(" and created_at < :to");
    }
    JdbcClient.StatementSpec spec =
        jdbc.sql(SELECT_ORDER + where + " order by created_at desc, id limit :limit offset :offset")
            .param("limit", limit)
            .param("offset", offset);
    spec = bindRange(spec, userId, from, to);
    return spec.query(this::mapOrder).list();
  }

  @Override
  public long countByUser(UUID userId, Instant from, Instant to) {
    StringBuilder where = new StringBuilder(" where 1 = 1");
    if (userId != null) {
      where.append(" and user_id = :userId");
    }
    if (from != null) {
      where.append(" and created_at >= :from");
    }
    if (to != null) {
      where.append(" and created_at < :to");
    }
    JdbcClient.StatementSpec spec = jdbc.sql("select count(*) from orders" + where);
    spec = bindRange(spec, userId, from, to);
    Long count = spec.query(Long.class).single();
    return count == null ? 0 : count;
  }

  private static JdbcClient.StatementSpec bindRange(
      JdbcClient.StatementSpec spec, UUID userId, Instant from, Instant to) {
    // Bind theo đúng thứ tự đã xuất hiện trong WHERE (userId → from → to).
    JdbcClient.StatementSpec bound = spec;
    if (userId != null) {
      bound = bound.param("userId", userId);
    }
    if (from != null) {
      bound = bound.param("from", Timestamp.from(from));
    }
    if (to != null) {
      bound = bound.param("to", Timestamp.from(to));
    }
    return bound;
  }

  private OrderRecord mapOrder(ResultSet rs, int rowNum) throws SQLException {
    return new OrderRecord(
        rs.getObject("id", UUID.class),
        rs.getObject("user_id", UUID.class),
        OrderStatus.valueOf(rs.getString("status")),
        rs.getBigDecimal("subtotal"),
        rs.getBigDecimal("discount"),
        rs.getBigDecimal("total"),
        rs.getString("currency"),
        rs.getString("idempotency_key"),
        rs.getObject("payment_intent_id", UUID.class),
        rs.getTimestamp("created_at").toInstant(),
        rs.getTimestamp("updated_at").toInstant());
  }
}
