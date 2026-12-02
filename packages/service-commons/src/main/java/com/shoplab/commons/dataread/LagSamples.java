package com.shoplab.commons.dataread;

import java.time.Instant;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Deque;
import java.util.List;

/**
 * Cửa sổ trượt các mẫu replica lag + tính p50/p95/max ({@code SL-4.4}).
 *
 * <p><b>Vì sao giữ mẫu thay vì chỉ log từng lần</b>: AC cần <b>p50/p95/max</b> lag trong một cửa sổ
 * đo. Log rời rạc không cho ra percentile, còn một bộ đếm tổng hợp thì phải tự viết histogram. Giữ
 * {@code N} mẫu gần nhất là cách rẻ nhất để trả lời đúng câu hỏi — và khi Phase 6 có Prometheus thì
 * chỉ thay chỗ <i>đọc</i> số, không đổi chỗ <i>lấy</i> số.
 *
 * <p>Thread-safe bằng {@code synchronized}: sampler ghi ở 1 thread riêng, endpoint đọc ở thread
 * request. Tần suất 1 mẫu/s nên tranh chấp lock là không đáng kể.
 */
public final class LagSamples {

  private final int capacity;
  private final Deque<Sample> samples = new ArrayDeque<>();

  public LagSamples(int capacity) {
    this.capacity = Math.max(1, capacity);
  }

  /** Một lần lấy mẫu. {@code replayDelayMs = -1} nghĩa là replica chưa replay transaction nào. */
  public record Sample(Instant at, boolean inRecovery, long lagBytes, long replayDelayMs) {}

  /**
   * Tổng hợp của cửa sổ hiện tại.
   *
   * @param samples số mẫu trong cửa sổ (0 ⇒ các giá trị percentile là {@code -1})
   * @param inRecovery mẫu gần nhất: replica có đang ở chế độ standby không — {@code false} nghĩa là
   *     "replica" thực ra là một primary thứ hai (read-only không còn thật)
   */
  public record Snapshot(
      int samples,
      boolean inRecovery,
      Instant lastSampleAt,
      long lagBytesP50,
      long lagBytesP95,
      long lagBytesMax,
      long replayDelayMsP50,
      long replayDelayMsP95,
      long replayDelayMsMax) {

    static Snapshot empty() {
      return new Snapshot(0, false, null, -1, -1, -1, -1, -1, -1);
    }
  }

  public synchronized void add(Sample sample) {
    if (samples.size() >= capacity) {
      samples.removeFirst();
    }
    samples.addLast(sample);
  }

  public synchronized Snapshot snapshot() {
    if (samples.isEmpty()) {
      return Snapshot.empty();
    }
    List<Sample> copy = new ArrayList<>(samples);
    long[] bytes = copy.stream().mapToLong(Sample::lagBytes).toArray();
    // Độ trễ replay = -1 khi replica chưa replay transaction nào kể từ lúc start ⇒ loại khỏi
    // percentile (không được coi là "trễ 0 ms", số đó sẽ nói dối là replica rất tươi).
    long[] delays =
        copy.stream().mapToLong(Sample::replayDelayMs).filter(delay -> delay >= 0).toArray();
    Sample last = copy.get(copy.size() - 1);
    return new Snapshot(
        copy.size(),
        last.inRecovery(),
        last.at(),
        percentile(bytes, 50),
        percentile(bytes, 95),
        max(bytes),
        percentile(delays, 50),
        percentile(delays, 95),
        max(delays));
  }

  /**
   * Nearest-rank (không nội suy): với 60 mẫu, p95 = mẫu thứ 57 — đúng nghĩa "mẫu quan sát được".
   */
  static long percentile(long[] values, int percent) {
    if (values.length == 0) {
      return -1;
    }
    long[] sorted = values.clone();
    Arrays.sort(sorted);
    int rank = (int) Math.ceil(percent / 100.0 * sorted.length);
    int index = Math.min(Math.max(rank - 1, 0), sorted.length - 1);
    return sorted[index];
  }

  static long max(long[] values) {
    long result = -1;
    for (long value : values) {
      result = Math.max(result, value);
    }
    return result;
  }
}
