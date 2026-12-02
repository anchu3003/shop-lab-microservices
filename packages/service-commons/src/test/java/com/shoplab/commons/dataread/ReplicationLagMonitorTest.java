package com.shoplab.commons.dataread;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;
import static org.mockito.ArgumentMatchers.anyString;
import static org.mockito.Mockito.mock;
import static org.mockito.Mockito.when;

import java.sql.Connection;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Statement;
import java.time.Duration;
import javax.sql.DataSource;
import org.junit.jupiter.api.DisplayName;
import org.junit.jupiter.api.Test;

class ReplicationLagMonitorTest {

  private final LagSamples samples = new LagSamples(10);
  private final ReadDataSourceProperties properties =
      new ReadDataSourceProperties(
          true,
          "jdbc:postgresql://replica:5432/catalog",
          "shoplab",
          "pwd",
          null,
          Duration.ofSeconds(1),
          Duration.ofSeconds(1),
          10);

  private static DataSource primaryReturning(String lsn) throws SQLException {
    ResultSet rs = mock(ResultSet.class);
    when(rs.next()).thenReturn(true);
    when(rs.getString(1)).thenReturn(lsn);
    Statement statement = mock(Statement.class);
    when(statement.executeQuery(anyString())).thenReturn(rs);
    Connection connection = mock(Connection.class);
    when(connection.createStatement()).thenReturn(statement);
    DataSource dataSource = mock(DataSource.class);
    when(dataSource.getConnection()).thenReturn(connection);
    return dataSource;
  }

  private static DataSource replicaReturning(boolean inRecovery, String replayLsn, long delayMs)
      throws SQLException {
    ResultSet rs = mock(ResultSet.class);
    when(rs.next()).thenReturn(true);
    when(rs.getBoolean(1)).thenReturn(inRecovery);
    when(rs.getString(2)).thenReturn(replayLsn);
    when(rs.getLong(3)).thenReturn(delayMs);
    Statement statement = mock(Statement.class);
    when(statement.executeQuery(anyString())).thenReturn(rs);
    Connection connection = mock(Connection.class);
    when(connection.createStatement()).thenReturn(statement);
    DataSource dataSource = mock(DataSource.class);
    when(dataSource.getConnection()).thenReturn(connection);
    return dataSource;
  }

  @Test
  @DisplayName("lag = LSN primary − LSN đã replay, đo bằng byte")
  void shouldComputeLagBytes() throws SQLException {
    ReplicationLagMonitor monitor =
        new ReplicationLagMonitor(
            primaryReturning("0/20"), replicaReturning(true, "0/8", 350), properties, samples);

    LagSamples.Sample sample = monitor.sample();

    assertThat(sample.lagBytes()).isEqualTo(0x18L);
    assertThat(sample.replayDelayMs()).isEqualTo(350);
    assertThat(sample.inRecovery()).isTrue();
    assertThat(monitor.snapshot().samples()).isEqualTo(1);
    monitor.close();
  }

  @Test
  @DisplayName("replica replay vượt LSN primary đọc được ⇒ kẹp 0, không trả số âm")
  void shouldClampNegativeLagToZero() throws SQLException {
    ReplicationLagMonitor monitor =
        new ReplicationLagMonitor(
            primaryReturning("0/10"), replicaReturning(true, "0/20", 0), properties, samples);

    assertThat(monitor.sample().lagBytes()).isZero();
    monitor.close();
  }

  @Test
  @DisplayName("replica chết ⇒ ném lỗi + tăng bộ đếm failures (không trả số 0 giả)")
  void shouldCountFailuresWhenReplicaUnavailable() throws SQLException {
    DataSource brokenReplica = mock(DataSource.class);
    when(brokenReplica.getConnection()).thenThrow(new SQLException("connection refused"));
    ReplicationLagMonitor monitor =
        new ReplicationLagMonitor(primaryReturning("0/10"), brokenReplica, properties, samples);

    assertThatThrownBy(monitor::sample).isInstanceOf(IllegalStateException.class);
    assertThat(monitor.failures()).isEqualTo(1);
    assertThat(monitor.snapshot().samples()).isZero();
    monitor.close();
  }
}
