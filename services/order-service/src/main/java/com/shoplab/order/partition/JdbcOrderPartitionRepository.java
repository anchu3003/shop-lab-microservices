package com.shoplab.order.partition;

import java.util.List;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

/** JDBC implementation của {@link OrderPartitionRepository}. */
@Repository
public class JdbcOrderPartitionRepository implements OrderPartitionRepository {

  private final JdbcClient jdbc;

  public JdbcOrderPartitionRepository(JdbcClient jdbc) {
    this.jdbc = jdbc;
  }

  @Override
  public boolean exists(String partitionName) {
    return jdbc.sql("select 1 from pg_class where relname = :name and relkind = 'r'")
        .param("name", partitionName)
        .query(Integer.class)
        .optional()
        .isPresent();
  }

  @Override
  public void create(String partitionName, String fromInclusiveUtc, String toExclusiveUtc) {
    // DDL không tham số hoá được identifier/cận partition ⇒ phải nối chuỗi. An toàn vì cả 3 giá trị
    // đều do code sinh (tên khớp `orders_YYYY_MM`, cận là timestamp ISO), không đến từ request.
    // `IF NOT EXISTS`: hai instance cùng chạy job thì một cái thắng, cái còn lại không nổ.
    jdbc.sql(
            "create table if not exists "
                + partitionName
                + " partition of orders for values from ('"
                + fromInclusiveUtc
                + "') to ('"
                + toExclusiveUtc
                + "')")
        .update();
  }

  @Override
  public List<String> listPartitions() {
    return jdbc.sql(
            """
            select c.relname
              from pg_class c
              join pg_inherits i on i.inhrelid = c.oid
             where i.inhparent = 'orders'::regclass
             order by c.relname
            """)
        .query(String.class)
        .list();
  }
}
