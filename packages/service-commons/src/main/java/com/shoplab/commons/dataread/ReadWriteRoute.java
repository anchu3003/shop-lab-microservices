package com.shoplab.commons.dataread;

/**
 * Route đọc/ghi của <b>thread hiện tại</b> — quyết định connection lấy từ primary hay replica
 * ({@code SL-4.4}).
 *
 * <p><b>Vì sao ThreadLocal, không phải tham số</b>: quyết định "đọc ở đâu" phải đi tới đúng chỗ lấy
 * connection ({@link javax.sql.DataSource#getConnection()}) mà tầng repository/ORM không biết gì về
 * nó. ThreadLocal là cách duy nhất truyền được thông tin đó xuyên qua Spring Data/Hibernate mà
 * không sửa từng repository.
 *
 * <p><b>Vì sao KHÔNG đặt route theo kiểu "GET = replica"</b>: {@code GET /v1/skus?ids=} là GET
 * nhưng dùng để <b>chốt giá</b> trong checkout ⇒ đọc replica ở đó là bán sai giá. Route phải là
 * quyết định <b>tường minh ở từng đường đọc</b> ({@link ReadRouting#onReplica}), không phải suy ra
 * từ HTTP method.
 *
 * <p><b>Bẫy đã tránh</b>: giá trị được khôi phục về đúng giá trị <b>trước đó</b> (không phải luôn
 * xoá) để route lồng nhau vẫn đúng — xem {@link #restore(Target)}. Quên chuyện này thì request
 * ngoài cùng chạy trên primary trong khi code bên trong vẫn tưởng là replica (hoặc ngược lại).
 *
 * <p>Không phải bean: nó là trạng thái của thread, không phải của application context.
 */
public final class ReadWriteRoute {

  /** Đích của một lần lấy connection. */
  public enum Target {
    /** Primary — mọi đường ghi, và mọi đường đọc cần dữ liệu <b>tuyệt đối tươi</b>. */
    PRIMARY,
    /** Replica — chỉ đường đọc chấp nhận dữ liệu cũ (bounded by replica lag). */
    REPLICA
  }

  private static final ThreadLocal<Target> CURRENT = new ThreadLocal<>();

  private ReadWriteRoute() {}

  /** Route của thread hiện tại; mặc định {@link Target#PRIMARY} (fail-safe: không route ẩn). */
  public static Target current() {
    Target target = CURRENT.get();
    return target == null ? Target.PRIMARY : target;
  }

  /** Đang đọc replica? Dùng cho log/metric — <b>không</b> dùng để quyết định ghi. */
  public static boolean onReplica() {
    return current() == Target.REPLICA;
  }

  /**
   * Ép thread hiện tại đọc ở replica.
   *
   * @return route <b>trước khi</b> ép — truyền lại cho {@link #restore(Target)} khi xong
   */
  public static Target forceReplica() {
    Target previous = current();
    CURRENT.set(Target.REPLICA);
    return previous;
  }

  /** Khôi phục route trước đó. Luôn gọi trong {@code finally} — kể cả khi supplier ném lỗi. */
  public static void restore(Target previous) {
    if (previous == null || previous == Target.PRIMARY) {
      // Xoá hẳn thay vì set PRIMARY: thread pool tái sử dụng thread, để lại giá trị là rò rỉ trạng
      // thái sang request kế tiếp (kinh điển của ThreadLocal).
      CURRENT.remove();
      return;
    }
    CURRENT.set(previous);
  }

  /** Xoá route của thread hiện tại (dùng cho test và cho filter dọn trạng thái). */
  public static void clear() {
    CURRENT.remove();
  }
}
