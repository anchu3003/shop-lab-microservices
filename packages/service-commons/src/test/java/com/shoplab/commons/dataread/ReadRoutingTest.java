package com.shoplab.commons.dataread;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.DisplayName;
import org.junit.jupiter.api.Test;

class ReadRoutingTest {

  @AfterEach
  void clearRoute() {
    ReadWriteRoute.clear();
  }

  @Test
  @DisplayName("tắt replica: chạy supplier trên primary, không chạm ThreadLocal")
  void shouldStayOnPrimaryWhenDisabled() {
    ReadRouting routing = new ReadRouting(false);

    String result =
        routing.onReplica(
            () -> {
              assertThat(ReadWriteRoute.onReplica()).isFalse();
              return "ok";
            });

    assertThat(result).isEqualTo("ok");
    assertThat(routing.enabled()).isFalse();
    assertThat(routing.counters())
        .containsEntry("primaryReads", 1L)
        .containsEntry("replicaReads", 0L);
  }

  @Test
  @DisplayName("bật replica: supplier thấy route REPLICA, và route được trả lại sau khi xong")
  void shouldRouteToReplicaWhenEnabled() {
    ReadRouting routing = new ReadRouting(true);

    routing.onReplica(() -> assertThat(ReadWriteRoute.onReplica()).isTrue());

    assertThat(ReadWriteRoute.current()).isEqualTo(ReadWriteRoute.Target.PRIMARY);
    assertThat(routing.counters()).containsEntry("replicaReads", 1L);
  }

  @Test
  @DisplayName(
      "supplier ném lỗi vẫn phải trả route về như cũ (không rò trạng thái sang request sau)")
  void shouldRestoreRouteWhenSupplierThrows() {
    ReadRouting routing = new ReadRouting(true);

    assertThatThrownBy(
            () ->
                routing.onReplica(
                    () -> {
                      throw new IllegalStateException("replica chết");
                    }))
        .isInstanceOf(IllegalStateException.class);

    assertThat(ReadWriteRoute.current()).isEqualTo(ReadWriteRoute.Target.PRIMARY);
  }
}
