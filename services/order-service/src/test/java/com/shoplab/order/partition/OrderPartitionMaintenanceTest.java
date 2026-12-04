package com.shoplab.order.partition;

import static org.assertj.core.api.Assertions.assertThat;
import static org.mockito.ArgumentMatchers.anyString;
import static org.mockito.ArgumentMatchers.eq;
import static org.mockito.Mockito.mock;
import static org.mockito.Mockito.never;
import static org.mockito.Mockito.verify;
import static org.mockito.Mockito.when;

import com.shoplab.order.config.OrderProperties;
import java.time.Clock;
import java.time.Duration;
import java.time.Instant;
import java.time.YearMonth;
import java.time.ZoneOffset;
import java.util.List;
import org.junit.jupiter.api.DisplayName;
import org.junit.jupiter.api.Test;

/**
 * Test logic lịch của job tạo partition (`SL-4.6`) — phần dễ sai nhất.
 *
 * <p>DDL thật chỉ kiểm được trên Postgres (drill `tools/partition-drill.sh --check-next-month`),
 * còn ở đây kiểm: tháng nào được tạo, cận partition có đúng UTC không, idempotent, và job lỗi không
 * được ném ra ngoài (một nhịp lỗi không được giết scheduler).
 */
class OrderPartitionMaintenanceTest {

  private static final Instant NOW = Instant.parse("2026-12-02T10:00:00Z");

  private final OrderPartitionRepository partitions = mock(OrderPartitionRepository.class);

  private OrderPartitionMaintenance maintenance(int aheadMonths) {
    OrderProperties properties =
        new OrderProperties(Duration.ofHours(24), Duration.ofHours(1), 200, aheadMonths);
    return new OrderPartitionMaintenance(partitions, properties, Clock.fixed(NOW, ZoneOffset.UTC));
  }

  @Test
  @DisplayName("tạo partition cho tháng hiện tại + N tháng tới, cận UTC tường minh")
  void shouldCreateCurrentAndUpcomingPartitions() {
    when(partitions.exists(anyString())).thenReturn(false);
    when(partitions.listPartitions()).thenReturn(List.of("orders_2026_12"));

    List<String> created = maintenance(2).ensureUpcoming();

    assertThat(created).containsExactly("orders_2026_12", "orders_2027_01", "orders_2027_02");
    verify(partitions).create("orders_2026_12", "2026-12-01T00:00:00Z", "2027-01-01T00:00:00Z");
    verify(partitions).create("orders_2027_01", "2027-01-01T00:00:00Z", "2027-02-01T00:00:00Z");
    verify(partitions).create("orders_2027_02", "2027-02-01T00:00:00Z", "2027-03-01T00:00:00Z");
  }

  @Test
  @DisplayName("partition đã có → không tạo lại (idempotent, chạy mỗi ngày không sinh rác)")
  void shouldSkipExistingPartitions() {
    when(partitions.exists(anyString())).thenReturn(true);

    assertThat(maintenance(3).ensureUpcoming()).isEmpty();
    verify(partitions, never()).create(anyString(), anyString(), anyString());
  }

  @Test
  @DisplayName("chỉ tạo tháng còn thiếu, không đụng tháng đã có")
  void shouldCreateOnlyMissingMonth() {
    when(partitions.exists(eq("orders_2026_12"))).thenReturn(true);
    when(partitions.exists(eq("orders_2027_01"))).thenReturn(false);

    assertThat(maintenance(1).ensureUpcoming()).containsExactly("orders_2027_01");
    verify(partitions, never()).create(eq("orders_2026_12"), anyString(), anyString());
  }

  @Test
  @DisplayName("DB lỗi → job nuốt lỗi (không giết scheduler) và trả rỗng")
  void shouldSwallowRuntimeException() {
    when(partitions.exists(anyString())).thenThrow(new IllegalStateException("db down"));

    assertThat(maintenance(2).ensureUpcoming()).isEmpty();
  }

  @Test
  @DisplayName("tên partition zero-pad + cận dưới đúng định dạng ISO UTC")
  void shouldFormatNamesAndBoundsInUtc() {
    assertThat(OrderPartitionMaintenance.partitionName(YearMonth.of(2027, 1)))
        .isEqualTo("orders_2027_01");
    assertThat(OrderPartitionMaintenance.lowerBound(YearMonth.of(2027, 1)))
        .isEqualTo("2027-01-01T00:00:00Z");
  }
}
