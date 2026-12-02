package com.shoplab.commons.dataread;

import io.swagger.v3.oas.annotations.Hidden;
import java.util.LinkedHashMap;
import java.util.Map;
import org.springframework.beans.factory.ObjectProvider;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.RestController;

/**
 * Số liệu routing + replica lag cho việc verify {@code SL-4.4} — <b>không phải</b> API cho client.
 *
 * <p>Tồn tại khi {@code shoplab.debug-endpoints=true} (chỉ compose local set) và {@code @Hidden}
 * khỏi OpenAPI ⇒ không đổi contract. Endpoint vẫn trả lời khi <b>tắt</b> replica ({@code
 * enabled:false}) để công tắc sự cố cũng kiểm chứng được — nếu 404 thì không phân biệt được "tắt
 * replica" với "tắt debug endpoint".
 */
@RestController
@Hidden
public class ReplicaDebugController {

  private final ReadRouting readRouting;
  private final ReadDataSourceProperties properties;
  private final ObjectProvider<ReplicationLagMonitor> monitor;

  public ReplicaDebugController(
      ReadRouting readRouting,
      ReadDataSourceProperties properties,
      ObjectProvider<ReplicationLagMonitor> monitor) {
    this.readRouting = readRouting;
    this.properties = properties;
    this.monitor = monitor;
  }

  /** Routing (bật/tắt + bộ đếm) + lag p50/p95/max của cửa sổ gần nhất. */
  @GetMapping("/debug/replication")
  public Map<String, Object> replication() {
    Map<String, Object> body = new LinkedHashMap<>();
    body.put("enabled", readRouting.enabled());
    body.put("datasourceUrl", readRouting.enabled() ? properties.url() : null);
    body.put("poolMaxSize", properties.pool().maximumPoolSize());
    body.put("routing", readRouting.counters());

    ReplicationLagMonitor lagMonitor = monitor.getIfAvailable();
    if (lagMonitor == null) {
      // enabled=false ⇒ không có monitor (không có replica để đo). Nói rõ, đừng trả 404.
      body.put("lag", null);
      return body;
    }
    LagSamples.Snapshot snapshot = lagMonitor.snapshot();
    Map<String, Object> lag = new LinkedHashMap<>();
    lag.put("warnThresholdMs", lagMonitor.warnThresholdMs());
    lag.put("failures", lagMonitor.failures());
    lag.put("samples", snapshot.samples());
    lag.put("inRecovery", snapshot.inRecovery());
    lag.put(
        "lastSampleAt",
        snapshot.lastSampleAt() == null ? null : snapshot.lastSampleAt().toString());
    lag.put("lagBytesP50", snapshot.lagBytesP50());
    lag.put("lagBytesP95", snapshot.lagBytesP95());
    lag.put("lagBytesMax", snapshot.lagBytesMax());
    lag.put("replayDelayMsP50", snapshot.replayDelayMsP50());
    lag.put("replayDelayMsP95", snapshot.replayDelayMsP95());
    lag.put("replayDelayMsMax", snapshot.replayDelayMsMax());
    body.put("lag", lag);
    return body;
  }
}
