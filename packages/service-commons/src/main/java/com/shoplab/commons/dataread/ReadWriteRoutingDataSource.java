package com.shoplab.commons.dataread;

import java.util.LinkedHashMap;
import java.util.Map;
import javax.sql.DataSource;
import org.springframework.jdbc.datasource.lookup.AbstractRoutingDataSource;

/**
 * {@link DataSource} chọn primary hay replica theo {@link ReadWriteRoute} của thread hiện tại.
 *
 * <p>Thiết kế có 2 điểm cố ý:
 *
 * <ol>
 *   <li><b>Bọc chính bean {@code dataSource} của Spring Boot</b> làm target PRIMARY, không tạo một
 *       Hikari pool thứ hai cho primary. Tạo thêm pool là tự nhân đôi số connection tới primary —
 *       đúng thứ {@code SL-4.5} sẽ đi đo, và nó làm phép đo đó vô nghĩa.
 *   <li><b>{@code lenientFallback = false}</b>: route REPLICA mà không có target replica (quên bật
 *       hoặc cấu hình sai) phải <b>ném lỗi</b>. Fallback im lặng về primary sẽ khiến "đã bật
 *       replica" mà thực tế không có request nào đi replica — bug không thể thấy nếu chỉ nhìn log.
 * </ol>
 */
public class ReadWriteRoutingDataSource extends AbstractRoutingDataSource {

  /**
   * @param primary bắt buộc — thường là bean {@code dataSource} do Boot tạo từ {@code
   *     spring.datasource.*}
   * @param replica có thể {@code null} khi tắt replica; lúc đó mọi route REPLICA sẽ ném lỗi thay vì
   *     âm thầm đọc primary
   */
  public ReadWriteRoutingDataSource(DataSource primary, DataSource replica) {
    Map<Object, Object> targets = new LinkedHashMap<>();
    targets.put(ReadWriteRoute.Target.PRIMARY, primary);
    if (replica != null) {
      targets.put(ReadWriteRoute.Target.REPLICA, replica);
    }
    setTargetDataSources(targets);
    setDefaultTargetDataSource(primary);
    setLenientFallback(false);
  }

  @Override
  protected Object determineCurrentLookupKey() {
    return ReadWriteRoute.current();
  }
}
