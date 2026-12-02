package com.shoplab.commons.dataread;

import com.zaxxer.hikari.HikariConfig;
import com.zaxxer.hikari.HikariDataSource;
import javax.sql.DataSource;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.ObjectProvider;
import org.springframework.beans.factory.annotation.Qualifier;
import org.springframework.boot.autoconfigure.AutoConfiguration;
import org.springframework.boot.autoconfigure.condition.ConditionalOnClass;
import org.springframework.boot.autoconfigure.condition.ConditionalOnMissingBean;
import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.boot.autoconfigure.condition.ConditionalOnWebApplication;
import org.springframework.boot.context.properties.EnableConfigurationProperties;
import org.springframework.boot.jdbc.autoconfigure.DataSourceAutoConfiguration;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Primary;
import org.springframework.jdbc.datasource.lookup.AbstractRoutingDataSource;

/**
 * Cắm read replica cho service dùng DB ({@code SL-4.4}): pool đọc → replica, routing theo thread,
 * đo lag, endpoint debug.
 *
 * <p><b>Vì sao là auto-configuration của commons</b>: catalog và order cần <b>cùng</b> logic này
 * (routing + lag + read-only). Copy ở 2 service là 2 bản để lệch nhau — đúng thứ đã ghi thành nợ ở
 * {@code TD-19}/{@code TD-32}.
 *
 * <p><b>Thứ tự auto-config là phần dễ sai nhất</b> (bẫy tương tự đã gặp ở {@code SL-3.2}):
 *
 * <ul>
 *   <li>{@code after = DataSourceAutoConfiguration}: phải để Boot tạo bean {@code dataSource} từ
 *       {@code spring.datasource.*} <b>trước</b> — ta bọc chính bean đó, không dựng lại. Dựng lại
 *       là có 2 pool cùng trỏ primary, làm sai phép đo của {@code SL-4.5}.
 *   <li>{@code beforeName = …}: JdbcTemplate/JPA/Flyway dùng {@code @ConditionalOnSingleCandidate
 *       (DataSource)} — điều kiện chỉ thấy bean <b>đã đăng ký</b> tại lúc nó được đánh giá. Khai
 *       {@code beforeName} (dạng chuỗi, vì commons không có các dependency đó) để chúng thấy bean
 *       {@code readWriteDataSource} là ứng viên duy nhất ({@code @Primary}).
 * </ul>
 */
@AutoConfiguration(
    after = DataSourceAutoConfiguration.class,
    beforeName = {
      "org.springframework.boot.jdbc.autoconfigure.JdbcTemplateAutoConfiguration",
      "org.springframework.boot.jdbc.autoconfigure.DataSourceTransactionManagerAutoConfiguration",
      "org.springframework.boot.hibernate.autoconfigure.HibernateJpaAutoConfiguration",
      "org.springframework.boot.flyway.autoconfigure.FlywayAutoConfiguration"
    })
@ConditionalOnClass({AbstractRoutingDataSource.class, HikariDataSource.class})
@EnableConfigurationProperties(ReadDataSourceProperties.class)
public class ReadRoutingAutoConfiguration {

  private static final Logger LOG = LoggerFactory.getLogger(ReadRoutingAutoConfiguration.class);

  /** Công tắc ở tầng code: luôn có bean này để đường đọc không phải kiểm tra env. */
  @Bean
  @ConditionalOnMissingBean
  ReadRouting readRouting(ReadDataSourceProperties properties) {
    LOG.info(
        "read replica: {} (lag WARN khi > {} ms)",
        properties.enabled()
            ? "BẬT — đường đọc khai báo sẽ đi replica"
            : "TẮT — mọi đọc về primary",
        properties.lagWarnThreshold().toMillis());
    return new ReadRouting(properties.enabled());
  }

  /**
   * Pool đọc tới replica. {@code destroyMethod=close} để graceful shutdown không để connection
   * treo.
   *
   * <p>{@code initializationFailTimeout = -1} (xem {@link ReadDataSourceProperties.Pool}): compose
   * khởi động song song, replica cần chạy {@code pg_basebackup} trước khi phục vụ ⇒ service không
   * được chết vì replica chưa lên.
   */
  @Bean(name = "readDataSource", destroyMethod = "close")
  @ConditionalOnProperty(name = "shoplab.datasource.read.enabled", havingValue = "true")
  @ConditionalOnMissingBean(name = "readDataSource")
  HikariDataSource readDataSource(ReadDataSourceProperties properties) {
    ReadDataSourceProperties.Pool pool = properties.pool();
    HikariConfig config = new HikariConfig();
    config.setJdbcUrl(properties.url());
    config.setUsername(properties.username());
    config.setPassword(properties.password());
    config.setPoolName(pool.name());
    config.setMaximumPoolSize(pool.maximumPoolSize());
    config.setMinimumIdle(pool.minimumIdle());
    config.setConnectionTimeout(pool.connectionTimeoutMs());
    config.setInitializationFailTimeout(pool.initializationFailTimeoutMs());
    // Read-only ở phía client + `default_transaction_read_only=on` ở phía replica: hai lớp, vì "lỡ
    // ghi vào replica" phải fail chứ không được im lặng.
    config.setReadOnly(true);
    LOG.info(
        "read replica pool '{}' → {} (max {} connection)",
        pool.name(),
        properties.url(),
        pool.maximumPoolSize());
    return new HikariDataSource(config);
  }

  /**
   * Datasource mà JPA/Flyway/JdbcTemplate sẽ dùng ({@code @Primary}).
   *
   * <p>Khi {@code enabled=false} bean này <b>không tồn tại</b> ⇒ Boot/JPA dùng thẳng {@code
   * dataSource} như trước {@code SL-4.4}. Nhờ vậy công tắc sự cố là "đổi env rồi restart", không
   * phải một nhánh code khác.
   */
  @Bean(name = "readWriteDataSource")
  @Primary
  @ConditionalOnProperty(name = "shoplab.datasource.read.enabled", havingValue = "true")
  @ConditionalOnMissingBean(name = "readWriteDataSource")
  DataSource readWriteDataSource(
      @Qualifier("dataSource") DataSource primary,
      @Qualifier("readDataSource") DataSource replica) {
    return new ReadWriteRoutingDataSource(primary, replica);
  }

  /** Sampler lag: thread riêng, sống cùng app ({@code initMethod}/{@code destroyMethod}). */
  @Bean(initMethod = "start", destroyMethod = "close")
  @ConditionalOnProperty(name = "shoplab.datasource.read.enabled", havingValue = "true")
  @ConditionalOnMissingBean
  ReplicationLagMonitor replicationLagMonitor(
      @Qualifier("dataSource") DataSource primary,
      @Qualifier("readDataSource") DataSource replica,
      ReadDataSourceProperties properties) {
    return new ReplicationLagMonitor(
        primary, replica, properties, new LagSamples(properties.lagWindowSamples()));
  }

  /** Endpoint verify {@code /debug/replication} — chỉ tồn tại khi service bật debug endpoint. */
  @Bean
  @ConditionalOnProperty(name = "shoplab.debug-endpoints", havingValue = "true")
  @ConditionalOnWebApplication(type = ConditionalOnWebApplication.Type.SERVLET)
  @ConditionalOnClass(name = "io.swagger.v3.oas.annotations.Hidden")
  ReplicaDebugController replicaDebugController(
      ReadRouting readRouting,
      ReadDataSourceProperties properties,
      ObjectProvider<ReplicationLagMonitor> monitor) {
    return new ReplicaDebugController(readRouting, properties, monitor);
  }
}
