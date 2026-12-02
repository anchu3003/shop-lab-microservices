package com.shoplab.commons.dataread;

import java.util.Map;
import java.util.concurrent.atomic.LongAdder;
import java.util.function.Supplier;

/**
 * API để service khai báo "đường đọc này lấy từ replica" ({@code SL-4.4}).
 *
 * <pre>{@code
 * // catalog — ProductController
 * @GetMapping("/{id}")
 * public ProductDetailResponse get(@PathVariable UUID id) {
 *   return readRouting.onReplica(() -> service.findDetail(id));
 * }
 * }</pre>
 *
 * <p><b>Vì sao đặt ở controller, không phải ở service</b>:
 *
 * <ol>
 *   <li>Route phải được set <b>trước khi</b> transaction mở connection.
 *       {@code @Transactional(readOnly = true)} lấy connection ngay lúc bắt đầu transaction ⇒ set
 *       route bên trong method service là <b>quá muộn</b>, request vẫn đi primary mà không có lỗi
 *       nào.
 *   <li>Lời gọi <b>nội bộ</b> (saga checkout đọc giá qua {@code GET /v1/skus}) không bao giờ bị
 *       route nhầm sang replica, vì chỉ đường HTTP được khai báo mới đi replica.
 * </ol>
 *
 * <p>Khi {@code shoplab.datasource.read.enabled=false} (công tắc sự cố): method chạy supplier trực
 * tiếp trên primary, <b>không</b> chạm ThreadLocal — code đường đọc không phải sửa gì, chỉ đổi env.
 */
public class ReadRouting {

  private final boolean enabled;
  private final LongAdder replicaReads = new LongAdder();
  private final LongAdder primaryReads = new LongAdder();

  public ReadRouting(boolean enabled) {
    this.enabled = enabled;
  }

  /** Replica đang được dùng cho đường đọc (false ⇒ mọi thứ về primary như trước {@code SL-4.4}). */
  public boolean enabled() {
    return enabled;
  }

  /**
   * Chạy {@code action} trên replica.
   *
   * <p>Không catch exception: replica chết ⇒ lỗi nổi lên trên (5xx) và người trực quyết định tắt
   * bằng env. <b>Không</b> tự fallback về primary: fallback im lặng biến "primary quá tải" thành
   * "replica chết không ai biết", và làm phép đo lag vô nghĩa (Phase 5 mới có circuit breaker để
   * quyết định chuyện này bằng số).
   */
  public <T> T onReplica(Supplier<T> action) {
    if (!enabled) {
      primaryReads.increment();
      return action.get();
    }
    replicaReads.increment();
    ReadWriteRoute.Target previous = ReadWriteRoute.forceReplica();
    try {
      return action.get();
    } finally {
      ReadWriteRoute.restore(previous);
    }
  }

  /** Bản không trả giá trị — cho đường đọc {@code void} (hiếm). */
  public void onReplica(Runnable action) {
    onReplica(
        () -> {
          action.run();
          return null;
        });
  }

  /**
   * Bộ đếm số lần route — chỉ để <b>soi</b> (log/{@code /debug/replication}), không phải bằng chứng
   * routing: bằng chứng thật nằm ở phía Postgres ({@code log_statement=all}/{@code
   * pg_stat_activity}), vì bộ đếm do chính code quyết định nên nó không thể chứng minh connection
   * đi đâu.
   */
  public Map<String, Long> counters() {
    return Map.of("replicaReads", replicaReads.sum(), "primaryReads", primaryReads.sum());
  }
}
