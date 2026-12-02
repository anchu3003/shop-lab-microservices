package com.shoplab.commons.dataread;

import java.sql.Connection;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Statement;
import java.time.Duration;
import java.time.Instant;
import java.util.concurrent.Executors;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicLong;
import java.util.concurrent.atomic.LongAdder;
import javax.sql.DataSource;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

/**
 * Đo <b>replica lag</b> của streaming replication ({@code SL-4.4}) và log WARN khi vượt ngưỡng.
 *
 * <p><b>Hai thước đo, không phải một</b> — vì chúng trả lời hai câu khác nhau:
 *
 * <ul>
 *   <li>{@code lag_bytes} = {@code pg_current_wal_lsn()} (primary) − {@code
 *       pg_last_wal_replay_lsn()} (replica): "còn bao nhiêu WAL chưa replay". Không phụ thuộc đồng
 *       hồ ⇒ là số <b>so sánh được giữa các lần đo</b>.
 *   <li>{@code replay_delay_ms} = {@code now() − pg_last_xact_replay_timestamp()}: "transaction
 *       cuối cùng được replay đã commit cách đây bao lâu". Đây mới là con số <b>người dùng cảm
 *       nhận</b> ("mở lại vẫn thấy giá cũ"), nhưng khi hệ <b>idle</b> nó tăng vô hạn dù lag thật
 *       bằng 0 ⇒ chỉ có nghĩa khi đang có write.
 * </ul>
 *
 * <p><b>Vì sao tự dùng {@link ScheduledExecutorService} chứ không {@code @Scheduled}</b>: {@code
 * order-service} cấu hình {@code spring.task.scheduling.pool.size: 1} (đủ cho outbox relay). Dùng
 * chung scheduler thì sampler lag tranh thread với relay, và một job treo sẽ làm mất mẫu lag — hai
 * việc không liên quan gì nhau. Thread riêng + daemon ⇒ tự chết theo app.
 */
public class ReplicationLagMonitor implements AutoCloseable {

  private static final Logger LOG = LoggerFactory.getLogger(ReplicationLagMonitor.class);

  /** LSN đang ghi ở primary (dạng {@code 0/16B3748}). */
  static final String PRIMARY_LSN_SQL = "select pg_current_wal_lsn()::text";

  /** Trạng thái replay ở replica: in_recovery, LSN đã replay, độ trễ (ms) của transaction cuối. */
  static final String REPLICA_STATE_SQL =
      "select pg_is_in_recovery(),"
          + " coalesce(pg_last_wal_replay_lsn()::text, '0/0'),"
          + " coalesce((extract(epoch from (now() - pg_last_xact_replay_timestamp())) * 1000)::bigint,"
          + " -1)";

  /** Log WARN tối đa 1 dòng / 5 s — lag cao kéo dài không được biến log thành 1 dòng/s. */
  private static final long WARN_INTERVAL_MS = 5_000L;

  private final DataSource primary;
  private final DataSource replica;
  private final Duration warnThreshold;
  private final Duration sampleInterval;
  private final LagSamples samples;
  private final ScheduledExecutorService scheduler;
  private final AtomicLong lastWarnAtMs = new AtomicLong(Long.MIN_VALUE);
  private final LongAdder failures = new LongAdder();

  public ReplicationLagMonitor(
      DataSource primary,
      DataSource replica,
      ReadDataSourceProperties properties,
      LagSamples samples) {
    this.primary = primary;
    this.replica = replica;
    this.warnThreshold = properties.lagWarnThreshold();
    this.sampleInterval = properties.lagSampleInterval();
    this.samples = samples;
    this.scheduler =
        Executors.newSingleThreadScheduledExecutor(
            runnable -> {
              Thread thread = new Thread(runnable, "replica-lag-monitor");
              thread.setDaemon(true);
              return thread;
            });
  }

  /** Bắt đầu lấy mẫu (gọi từ {@code initMethod} của bean). */
  public void start() {
    scheduler.scheduleWithFixedDelay(
        this::safeSample, 0L, Math.max(100L, sampleInterval.toMillis()), TimeUnit.MILLISECONDS);
    LOG.info("replica lag monitor: sample mỗi {} · ngưỡng WARN {}", sampleInterval, warnThreshold);
  }

  /** Lấy 1 mẫu; lỗi kết nối chỉ tăng bộ đếm + WARN rate-limit, không làm chết sampler. */
  private void safeSample() {
    try {
      sample();
    } catch (RuntimeException e) {
      // Không để exception thoát ra khỏi task: ScheduledExecutorService sẽ **huỷ** các lần chạy sau
      // (im lặng) ⇒ mất toàn bộ số đo chỉ vì 1 lần replica restart.
      failures.increment();
      LOG.debug("replica lag: lấy mẫu lỗi", e);
    }
  }

  /** Một lần đo. Public để test/verify gọi trực tiếp mà không phải chờ scheduler. */
  public LagSamples.Sample sample() {
    Instant at = Instant.now();
    long primaryLsn;
    boolean inRecovery;
    long replayLsn;
    long replayDelayMs;
    try {
      primaryLsn = lsnToLong(queryPrimaryLsn());
      try (Connection connection = replica.getConnection();
          Statement statement = connection.createStatement();
          ResultSet rs = statement.executeQuery(REPLICA_STATE_SQL)) {
        if (!rs.next()) {
          throw new SQLException("replica không trả row nào cho " + REPLICA_STATE_SQL);
        }
        inRecovery = rs.getBoolean(1);
        replayLsn = lsnToLong(rs.getString(2));
        replayDelayMs = rs.getLong(3);
      }
    } catch (SQLException e) {
      failures.increment();
      LOG.warn("replica lag: không đo được ({}). Kiểm replica/network.", e.getMessage());
      throw new IllegalStateException("Không đo được replica lag", e);
    }

    // Replay LSN có thể nhích qua LSN mà ta vừa đọc ở primary ⇒ kẹp về 0 thay vì báo số âm vô
    // nghĩa.
    long lagBytes = Math.max(0L, primaryLsn - replayLsn);
    LagSamples.Sample sample = new LagSamples.Sample(at, inRecovery, lagBytes, replayDelayMs);
    samples.add(sample);
    maybeWarn(sample);
    return sample;
  }

  private void maybeWarn(LagSamples.Sample sample) {
    if (!sample.inRecovery()) {
      warnRateLimited(
          "replica KHÔNG ở chế độ recovery (pg_is_in_recovery()=false) — read-only không còn thật,"
              + " kiểm lại cấu hình replica");
      return;
    }
    if (sample.replayDelayMs() >= 0 && sample.replayDelayMs() > warnThreshold.toMillis()) {
      warnRateLimited(
          "replica lag {} ms > ngưỡng {} ms ({} WAL bytes chưa replay) — đường đọc trả dữ liệu cũ",
          sample.replayDelayMs(),
          warnThreshold.toMillis(),
          sample.lagBytes());
    }
  }

  private void warnRateLimited(String format, Object... arguments) {
    long now = System.currentTimeMillis();
    long last = lastWarnAtMs.get();
    if (now - last >= WARN_INTERVAL_MS && lastWarnAtMs.compareAndSet(last, now)) {
      LOG.warn(format, arguments);
    }
  }

  /** Tổng hợp cửa sổ hiện tại — dùng cho {@code /debug/replication}. */
  public LagSamples.Snapshot snapshot() {
    return samples.snapshot();
  }

  /** Số lần lấy mẫu thất bại (replica chết/ngắt mạng) — bằng chứng ở endpoint debug. */
  public long failures() {
    return failures.sum();
  }

  /** Ngưỡng WARN đang áp dụng (ms) — trả ra endpoint debug để số đo đi kèm ngưỡng. */
  public long warnThresholdMs() {
    return warnThreshold.toMillis();
  }

  private String queryPrimaryLsn() throws SQLException {
    try (Connection connection = primary.getConnection();
        Statement statement = connection.createStatement();
        ResultSet rs = statement.executeQuery(PRIMARY_LSN_SQL)) {
      if (!rs.next()) {
        throw new SQLException("primary không trả row nào cho " + PRIMARY_LSN_SQL);
      }
      return rs.getString(1);
    }
  }

  /**
   * {@code pg_lsn} dạng text là 2 nửa 32-bit hex ({@code 0/16B3748}) ⇒ ghép lại thành 64-bit để trừ
   * ra số byte. Hàm thuần để test được mà không cần Postgres.
   */
  static long lsnToLong(String lsn) {
    if (lsn == null) {
      throw new IllegalArgumentException("LSN rỗng");
    }
    int slash = lsn.indexOf('/');
    if (slash <= 0 || slash == lsn.length() - 1) {
      throw new IllegalArgumentException("LSN không đúng định dạng hex/hex: " + lsn);
    }
    long high = Long.parseLong(lsn.substring(0, slash), 16);
    long low = Long.parseLong(lsn.substring(slash + 1), 16);
    return (high << 32) | low;
  }

  @Override
  public void close() {
    scheduler.shutdownNow();
  }
}
