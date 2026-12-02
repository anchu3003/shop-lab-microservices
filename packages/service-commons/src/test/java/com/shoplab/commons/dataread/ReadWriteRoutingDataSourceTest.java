package com.shoplab.commons.dataread;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;
import static org.mockito.Mockito.mock;
import static org.mockito.Mockito.when;

import java.sql.Connection;
import java.time.Duration;
import javax.sql.DataSource;
import org.junit.jupiter.api.DisplayName;
import org.junit.jupiter.api.Test;

class ReadWriteRoutingDataSourceTest {

  @Test
  @DisplayName("không set route → PRIMARY; forceReplica → REPLICA")
  void shouldResolveTargetFromRoute() throws Exception {
    Connection primaryConnection = mock(Connection.class);
    Connection replicaConnection = mock(Connection.class);
    DataSource primary = mock(DataSource.class);
    DataSource replica = mock(DataSource.class);
    when(primary.getConnection()).thenReturn(primaryConnection);
    when(replica.getConnection()).thenReturn(replicaConnection);

    ReadWriteRoutingDataSource dataSource = new ReadWriteRoutingDataSource(primary, replica);
    dataSource.afterPropertiesSet();

    assertThat(dataSource.getConnection()).isSameAs(primaryConnection);

    ReadWriteRoute.Target previous = ReadWriteRoute.forceReplica();
    try {
      assertThat(dataSource.getConnection()).isSameAs(replicaConnection);
    } finally {
      ReadWriteRoute.restore(previous);
    }
    assertThat(dataSource.getConnection()).isSameAs(primaryConnection);
  }

  @Test
  @DisplayName("route REPLICA mà KHÔNG có replica → ném lỗi, không âm thầm đọc primary")
  void shouldFailLoudlyWhenReplicaMissing() {
    ReadWriteRoutingDataSource dataSource =
        new ReadWriteRoutingDataSource(mock(DataSource.class), null);
    dataSource.afterPropertiesSet();

    ReadWriteRoute.Target previous = ReadWriteRoute.forceReplica();
    try {
      assertThatThrownBy(dataSource::getConnection).isInstanceOf(IllegalStateException.class);
    } finally {
      ReadWriteRoute.restore(previous);
    }
  }

  @Test
  @DisplayName("enabled=true mà thiếu url → fail fast lúc bind config")
  void shouldRejectEnabledWithoutUrl() {
    assertThatThrownBy(
            () -> new ReadDataSourceProperties(true, " ", "shoplab", "", null, null, null, 0))
        .isInstanceOf(IllegalArgumentException.class)
        .hasMessageContaining("shoplab.datasource.read.url");
  }

  @Test
  @DisplayName("default hợp lý: tắt replica, pool nhỏ, ngưỡng lag 1s")
  void shouldProvideSaneDefaults() {
    ReadDataSourceProperties properties =
        new ReadDataSourceProperties(false, null, null, null, null, null, null, 0);

    assertThat(properties.enabled()).isFalse();
    assertThat(properties.pool().maximumPoolSize()).isEqualTo(5);
    assertThat(properties.pool().initializationFailTimeoutMs()).isEqualTo(-1L);
    assertThat(properties.lagWarnThreshold()).isEqualTo(Duration.ofSeconds(1));
    assertThat(properties.lagWindowSamples()).isEqualTo(60);
  }

  @Test
  @DisplayName("lsnToLong ghép 2 nửa 32-bit hex; chuỗi sai định dạng thì báo lỗi")
  void shouldParseLsn() {
    assertThat(ReplicationLagMonitor.lsnToLong("0/0")).isZero();
    assertThat(ReplicationLagMonitor.lsnToLong("0/16B3748")).isEqualTo(0x16B3748L);
    assertThat(ReplicationLagMonitor.lsnToLong("1/0")).isEqualTo(1L << 32);

    assertThatThrownBy(() -> ReplicationLagMonitor.lsnToLong("16B3748"))
        .isInstanceOf(IllegalArgumentException.class);
    assertThatThrownBy(() -> ReplicationLagMonitor.lsnToLong("0/"))
        .isInstanceOf(IllegalArgumentException.class);
  }
}
