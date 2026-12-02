package com.shoplab.commons.dataread;

import java.time.Duration;
import org.springframework.boot.context.properties.ConfigurationProperties;
import org.springframework.boot.context.properties.bind.DefaultValue;

/**
 * Cấu hình read replica ({@code shoplab.datasource.read.*}, {@code SL-4.4}) — 12-factor: đổi hành
 * vi bằng env, không build lại image.
 *
 * <pre>
 * SHOPLAB_READ_REPLICA_ENABLED=false      # công tắc sự cố: false ⇒ mọi đường đọc về primary
 * shoplab.datasource.read.url=jdbc:postgresql://postgres-replica:5432/catalog
 * shoplab.datasource.read.username=shoplab
 * shoplab.datasource.read.password=***    # cùng user/password với primary (role được replicate)
 * </pre>
 *
 * @param enabled bật/tắt routing sang replica
 * @param url JDBC URL của replica — <b>bắt buộc</b> khi {@code enabled=true} (fail fast)
 * @param username user đọc; thực tế trùng user primary vì role là dữ liệu được replicate
 * @param password password của user đó
 * @param pool cấu hình Hikari của pool replica
 * @param lagWarnThreshold ngưỡng lag (theo <b>thời gian replay</b>) để log WARN
 * @param lagSampleInterval nhịp lấy mẫu lag
 * @param lagWindowSamples số mẫu giữ lại để tính p50/p95/max
 */
@ConfigurationProperties(prefix = "shoplab.datasource.read")
public record ReadDataSourceProperties(
    @DefaultValue("false") boolean enabled,
    String url,
    String username,
    @DefaultValue("") String password,
    @DefaultValue Pool pool,
    @DefaultValue("1s") Duration lagWarnThreshold,
    @DefaultValue("1s") Duration lagSampleInterval,
    @DefaultValue("60") int lagWindowSamples) {

  public ReadDataSourceProperties {
    if (pool == null) {
      pool = new Pool(5, 1, 3000, -1, "read-replica-pool");
    }
    if (lagWarnThreshold == null) {
      lagWarnThreshold = Duration.ofSeconds(1);
    }
    if (lagSampleInterval == null) {
      lagSampleInterval = Duration.ofSeconds(1);
    }
    if (lagWindowSamples <= 0) {
      lagWindowSamples = 60;
    }
    // Fail fast: bật replica mà không có URL là cấu hình sai, không phải "chạy tạm không replica".
    if (enabled && (url == null || url.isBlank())) {
      throw new IllegalArgumentException(
          "shoplab.datasource.read.enabled=true nhưng thiếu shoplab.datasource.read.url"
              + " (đặt POSTGRES_REPLICA_HOST/POSTGRES_REPLICA_PORT hoặc tắt SHOPLAB_READ_REPLICA_ENABLED)");
    }
  }

  /**
   * Pool của replica.
   *
   * @param maximumPoolSize trần connection tới replica — <b>cố ý</b> tách khỏi pool primary: hết
   *     connection ở replica chỉ làm chậm đường đọc, không được kéo theo đường ghi
   * @param minimumIdle giữ 1 connection nóng để request đầu tiên không phải chờ bắt tay
   * @param connectionTimeoutMs chờ connection; quá lâu thì request xếp hàng thay vì báo lỗi
   * @param initializationFailTimeoutMs {@code -1} = <b>không</b> chết lúc khởi động khi replica
   *     chưa lên (compose khởi động song song): service vẫn boot, đường ghi vẫn làm việc, đường đọc
   *     lỗi cho tới khi replica sẵn sàng
   * @param name tên pool — hiện trong log Hikari và trong {@code pg_stat_activity.application_name}
   */
  public record Pool(
      @DefaultValue("5") int maximumPoolSize,
      @DefaultValue("1") int minimumIdle,
      @DefaultValue("3000") long connectionTimeoutMs,
      @DefaultValue("-1") long initializationFailTimeoutMs,
      @DefaultValue("read-replica-pool") String name) {}
}
