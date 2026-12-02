package com.shoplab.commons.dataread;

import static org.assertj.core.api.Assertions.assertThat;

import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.DisplayName;
import org.junit.jupiter.api.Test;

class ReadWriteRouteTest {

  @AfterEach
  void clearRoute() {
    ReadWriteRoute.clear();
  }

  @Test
  @DisplayName("mặc định là PRIMARY — không route ẩn sang replica")
  void shouldDefaultToPrimary() {
    assertThat(ReadWriteRoute.current()).isEqualTo(ReadWriteRoute.Target.PRIMARY);
    assertThat(ReadWriteRoute.onReplica()).isFalse();
  }

  @Test
  @DisplayName("forceReplica trả route trước đó để restore đúng")
  void shouldRestorePreviousTarget() {
    ReadWriteRoute.Target previous = ReadWriteRoute.forceReplica();

    assertThat(ReadWriteRoute.current()).isEqualTo(ReadWriteRoute.Target.REPLICA);
    assertThat(ReadWriteRoute.onReplica()).isTrue();

    ReadWriteRoute.restore(previous);
    assertThat(ReadWriteRoute.current()).isEqualTo(ReadWriteRoute.Target.PRIMARY);
  }

  @Test
  @DisplayName("route lồng nhau: inner restore KHÔNG kéo outer về primary")
  void shouldKeepOuterReplicaWhenInnerRestores() {
    ReadWriteRoute.Target outer = ReadWriteRoute.forceReplica();
    try {
      ReadWriteRoute.Target inner = ReadWriteRoute.forceReplica();
      ReadWriteRoute.restore(inner);
      // Đây là điểm dễ sai: restore(PRIMARY) mù quáng sẽ làm request ngoài chạy primary trong khi
      // code vẫn tưởng là replica.
      assertThat(ReadWriteRoute.current()).isEqualTo(ReadWriteRoute.Target.REPLICA);
    } finally {
      ReadWriteRoute.restore(outer);
    }
    assertThat(ReadWriteRoute.current()).isEqualTo(ReadWriteRoute.Target.PRIMARY);
  }

  @Test
  @DisplayName("route là trạng thái của TỪNG thread, không rò sang thread khác")
  void shouldBeThreadLocal() throws Exception {
    ReadWriteRoute.Target previous = ReadWriteRoute.forceReplica();
    try {
      boolean[] otherThreadSawReplica = {true};
      Thread thread =
          new Thread(() -> otherThreadSawReplica[0] = ReadWriteRoute.onReplica(), "route-test");
      thread.start();
      thread.join();
      assertThat(otherThreadSawReplica[0]).isFalse();
      assertThat(ReadWriteRoute.onReplica()).isTrue();
    } finally {
      ReadWriteRoute.restore(previous);
    }
  }
}
