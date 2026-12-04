package com.shoplab.order.partition;

import java.util.List;

/**
 * DDL partition của bảng {@code orders} (`SL-4.6`).
 *
 * <p><b>Vì sao tách khỏi job</b>: logic lịch (tháng nào cần partition, đã có chưa) là thứ dễ sai và
 * phải test được bằng unit test; còn DDL thật thì chỉ chạy được trên Postgres. Tách ra để test
 * logic mà không cần DB.
 */
public interface OrderPartitionRepository {

  /** Partition đã tồn tại chưa (tra {@code pg_class}). */
  boolean exists(String partitionName);

  /**
   * Tạo partition rỗng cho khoảng {@code [fromInclusive, toExclusive)}.
   *
   * @param partitionName tên dựng từ {@code orders_YYYY_MM} — <b>không</b> nhận từ input người dùng
   * @param fromInclusiveUtc cận dưới, ISO-8601 UTC (vd {@code 2027-01-01T00:00:00Z})
   * @param toExclusiveUtc cận trên (exclusive), cùng định dạng
   */
  void create(String partitionName, String fromInclusiveUtc, String toExclusiveUtc);

  /** Danh sách partition hiện có (dùng cho log + bước verify). */
  List<String> listPartitions();
}
