package com.shoplab.commons.dataread;

import static org.assertj.core.api.Assertions.assertThat;

import java.time.Instant;
import org.junit.jupiter.api.DisplayName;
import org.junit.jupiter.api.Test;

class LagSamplesTest {

  private static LagSamples.Sample sample(long lagBytes, long replayDelayMs) {
    return new LagSamples.Sample(Instant.now(), true, lagBytes, replayDelayMs);
  }

  @Test
  @DisplayName("cửa sổ rỗng → mọi percentile = -1 (không bịa số 0)")
  void shouldReportMinusOneWhenEmpty() {
    LagSamples.Snapshot snapshot = new LagSamples(10).snapshot();

    assertThat(snapshot.samples()).isZero();
    assertThat(snapshot.lagBytesP50()).isEqualTo(-1);
    assertThat(snapshot.lagBytesP95()).isEqualTo(-1);
    assertThat(snapshot.replayDelayMsMax()).isEqualTo(-1);
    assertThat(snapshot.lastSampleAt()).isNull();
  }

  @Test
  @DisplayName("chỉ giữ N mẫu gần nhất (cửa sổ trượt)")
  void shouldKeepOnlyCapacity() {
    LagSamples samples = new LagSamples(3);
    samples.add(sample(1, 10));
    samples.add(sample(2, 20));
    samples.add(sample(3, 30));
    samples.add(sample(4, 40));

    LagSamples.Snapshot snapshot = samples.snapshot();

    assertThat(snapshot.samples()).isEqualTo(3);
    assertThat(snapshot.lagBytesMax()).isEqualTo(4);
  }

  @Test
  @DisplayName("p50/p95/max tính trên mẫu quan sát được (nearest-rank)")
  void shouldComputePercentiles() {
    LagSamples samples = new LagSamples(100);
    for (int i = 1; i <= 100; i++) {
      samples.add(sample(i, i * 10));
    }

    LagSamples.Snapshot snapshot = samples.snapshot();

    assertThat(snapshot.lagBytesP50()).isEqualTo(50);
    assertThat(snapshot.lagBytesP95()).isEqualTo(95);
    assertThat(snapshot.lagBytesMax()).isEqualTo(100);
    assertThat(snapshot.replayDelayMsP50()).isEqualTo(500);
    assertThat(snapshot.replayDelayMsMax()).isEqualTo(1000);
  }

  @Test
  @DisplayName("delay = -1 (chưa replay transaction nào) bị loại khỏi percentile")
  void shouldIgnoreUnknownReplayDelay() {
    LagSamples samples = new LagSamples(10);
    samples.add(sample(0, -1));
    samples.add(sample(0, -1));
    samples.add(sample(0, 700));

    LagSamples.Snapshot snapshot = samples.snapshot();

    assertThat(snapshot.replayDelayMsMax()).isEqualTo(700);
    assertThat(snapshot.lagBytesMax()).isZero();
  }

  @Test
  @DisplayName("inRecovery của snapshot lấy từ mẫu MỚI NHẤT")
  void shouldExposeLatestInRecovery() {
    LagSamples samples = new LagSamples(10);
    samples.add(new LagSamples.Sample(Instant.now(), true, 0, 0));
    samples.add(new LagSamples.Sample(Instant.now(), false, 0, 0));

    assertThat(samples.snapshot().inRecovery()).isFalse();
  }
}
