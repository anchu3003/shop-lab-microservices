package com.shoplab.order.partition;

import com.shoplab.order.config.OrderProperties;
import java.time.Clock;
import java.time.YearMonth;
import java.time.ZoneOffset;
import java.time.format.DateTimeFormatter;
import java.util.ArrayList;
import java.util.List;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.boot.context.event.ApplicationReadyEvent;
import org.springframework.context.event.EventListener;
import org.springframework.scheduling.annotation.Scheduled;
import org.springframework.stereotype.Component;

/**
 * Tạo trước partition tháng cho {@code orders} (`SL-4.6`).
 *
 * <p><b>Vì sao phải có job</b>: bảng partitioned RANGE không tự sinh partition. Tháng không có
 * partition ⇒ mọi insert đơn trong tháng đó chết với {@code no partition of relation "orders" found
 * for row} — đúng vào lúc traffic cao nhất (đầu tháng). Đây là failure mode tệ nhất của partition:
 * hệ vẫn "chạy" suốt 11 tháng rồi sập.
 *
 * <p><b>Vì sao chạy cả lúc khởi động</b> ({@link ApplicationReadyEvent}): job theo lịch chỉ cứu
 * được nếu process còn sống. Container restart sau nhiều tuần downtime, hoặc job lỗi im lặng vài
 * tháng — khởi động là chỗ cuối cùng chặn được. Idempotent ({@code if not exists} + kiểm {@code
 * pg_class}) nên gọi thừa không sao.
 *
 * <p><b>Vì sao KHÔNG dùng DEFAULT partition</b>: default partition hứng mọi row lỡ rơi ngoài
 * khoảng. Hệ quả: (a) job chết không còn gây lỗi rõ ràng ⇒ lỗi âm thầm, đúng thứ ta muốn tránh; (b)
 * muốn gắn partition mới, Postgres phải quét default partition để chắc không có row nào thuộc
 * khoảng mới ⇒ lock nặng đúng lúc bảng lớn nhất.
 *
 * <p>Mọi mốc thời gian tính theo <b>UTC</b>: cận partition là mốc tuyệt đối, phụ thuộc timezone của
 * JVM/server sẽ tạo "lỗ hổng" quanh giao tháng.
 */
@Component
public class OrderPartitionMaintenance {

  private static final Logger LOG = LoggerFactory.getLogger(OrderPartitionMaintenance.class);
  private static final DateTimeFormatter SUFFIX = DateTimeFormatter.ofPattern("yyyy_MM");

  private final OrderPartitionRepository partitions;
  private final OrderProperties properties;
  private final Clock clock;

  public OrderPartitionMaintenance(
      OrderPartitionRepository partitions, OrderProperties properties, Clock clock) {
    this.partitions = partitions;
    this.properties = properties;
    this.clock = clock;
  }

  @EventListener(ApplicationReadyEvent.class)
  public void onStartup() {
    ensureUpcoming();
  }

  @Scheduled(cron = "${shoplab.order.partition-cron:0 20 2 * * *}")
  public void scheduled() {
    ensureUpcoming();
  }

  /**
   * Bảo đảm có partition cho tháng này và {@code partitionAheadMonths} tháng tới.
   *
   * @return tên các partition vừa tạo (rỗng nếu đã đủ) — dùng cho test/verify
   */
  public List<String> ensureUpcoming() {
    List<String> created = new ArrayList<>();
    try {
      YearMonth currentMonth = YearMonth.now(clock.withZone(ZoneOffset.UTC));
      for (int ahead = 0; ahead <= properties.partitionAheadMonths(); ahead++) {
        YearMonth month = currentMonth.plusMonths(ahead);
        String name = partitionName(month);
        if (partitions.exists(name)) {
          continue;
        }
        partitions.create(name, lowerBound(month), lowerBound(month.plusMonths(1)));
        created.add(name);
        LOG.info(
            "partition orders: đã tạo {} ({} → {})",
            name,
            lowerBound(month),
            lowerBound(month.plusMonths(1)));
      }
      if (!created.isEmpty()) {
        LOG.info("partition orders: tổng partition hiện có {}", partitions.listPartitions().size());
      }
    } catch (RuntimeException ex) {
      // Một nhịp lỗi không được giết scheduler: tháng sau sẽ thử lại. Nhưng phải log ERROR — nếu
      // tháng cuối cùng cũng lỗi thì insert đơn chết, và log là thứ duy nhất nói vì sao.
      LOG.error(
          "partition orders: nhịp tạo partition lỗi — tháng tới có thể không ghi được đơn", ex);
    }
    return created;
  }

  static String partitionName(YearMonth month) {
    return "orders_" + month.format(SUFFIX);
  }

  /** Cận dưới dạng chuỗi UTC tường minh: {@code 2027-01-01T00:00:00Z}. */
  static String lowerBound(YearMonth month) {
    return month.atDay(1) + "T00:00:00Z";
  }
}
