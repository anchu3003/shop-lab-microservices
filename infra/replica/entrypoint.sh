#!/bin/sh
# ==============================================================================
# entrypoint.sh — biến container Postgres thành READ REPLICA bằng streaming replication
# thật (SL-4.4). Không giả lập lag: lag là thứ cần ĐO, không phải cần GIẢ.
#
# Cách chạy (do compose quy định): `entrypoint: ["/bin/sh", "/replica/entrypoint.sh"]`
#
# Logic:
#   1. PGDATA rỗng  → `pg_basebackup -R` lấy bản sao của primary (ghi luôn standby.signal +
#      primary_conninfo ⇒ Postgres tự chạy ở chế độ standby, replay WAL liên tục).
#   2. Mọi lần start → tạo lại ~/.pgpass (container bị recreate là file trong $HOME mất).
#   3. exec entrypoint gốc của image với `hot_standby=on` + `default_transaction_read_only=on`.
#
# Vì sao dùng ~/.pgpass thay vì nhét password vào `primary_conninfo`:
#   `primary_conninfo` nằm trong `postgresql.auto.conf` = **password nằm trên đĩa** (và trong `ps`).
#   passfile mode 600 là cách libpq chuẩn; walreceiver đọc nó qua $HOME của user postgres.
#
# ⚠️ `default_transaction_read_only=on` là ràng buộc THẬT: lỡ một đường ghi bị route sang replica
#    thì nó **fail** (ERROR: cannot execute INSERT in a read-only transaction) chứ không âm thầm ghi
#    vào một bản sao rồi biến mất khi replica restart.
#
# ⚠️ BẪY ĐÃ GẶP (lần chạy đầu của SL-4.4): script này chạy bằng **root** ($HOME=/root) nên `.pgpass`
#    rơi vào /root, `pg_basebackup` đọc được — nhưng tiến trình server bị `docker-entrypoint.sh`
#    drop xuống user `postgres` (HOME=/var/lib/postgresql) ⇒ walreceiver **không** thấy passfile:
#    `FATAL: fe_sendauth: no password supplied`, replica đứng ở LSN của basebackup và không replay
#    gì. Vì vậy passfile được đặt ở đường dẫn **tường minh** (PGPASSFILE) thuộc user `postgres`, và
#    `-R` ghi luôn `passfile=...` đó vào `primary_conninfo`.
# ==============================================================================
set -eu

PRIMARY_HOST="${PRIMARY_HOST:?PRIMARY_HOST chưa set}"
PRIMARY_PORT="${PRIMARY_PORT:-5432}"
REPL_USER="${POSTGRES_REPLICATION_USER:-replicator}"
REPL_PASS="${POSTGRES_REPLICATION_PASSWORD:?POSTGRES_REPLICATION_PASSWORD chưa set}"
PGDATA="${PGDATA:-/var/lib/postgresql/data}"
# Phải nằm trong home của user `postgres` (server drop quyền xuống user này), không phải /root.
PGPASSFILE="${PGPASSFILE:-/var/lib/postgresql/.pgpass}"
export PGPASSFILE

install_passfile() {
  old_umask="$(umask)"
  umask 077
  : > "$PGPASSFILE"
  printf '%s:%s:*:%s:%s\n' "$PRIMARY_HOST" "$PRIMARY_PORT" "$REPL_USER" "$REPL_PASS" >> "$PGPASSFILE"
  chmod 600 "$PGPASSFILE"
  # Đang là root (mặc định của image) ⇒ file phải thuộc `postgres`, nếu không server không đọc được.
  if [ "$(id -u)" = "0" ]; then
    chown postgres:postgres "$PGPASSFILE" 2>/dev/null || true
  fi
  umask "$old_umask"
}

wait_primary() {
  i=0
  while [ "$i" -lt 60 ]; do
    if pg_isready -q -h "$PRIMARY_HOST" -p "$PRIMARY_PORT" -U "$REPL_USER"; then
      return 0
    fi
    i=$((i + 1))
    sleep 1
  done
  echo "replica: primary $PRIMARY_HOST:$PRIMARY_PORT không sẵn sàng sau 60s" >&2
  return 1
}

install_passfile

if [ ! -s "$PGDATA/PG_VERSION" ]; then
  wait_primary
  echo "replica: chưa có dữ liệu → pg_basebackup từ $PRIMARY_HOST:$PRIMARY_PORT ($REPL_USER)"
  # Basebackup dở dang (bị kill giữa đường) để lại file rác ⇒ pg_basebackup sẽ từ chối ghi.
  rm -rf "$PGDATA"/* "$PGDATA"/.[!.]* 2>/dev/null || true
  # `--checkpoint=fast`: mặc định pg_basebackup chờ checkpoint kế tiếp của primary, mà primary idle
  # thì checkpoint chỉ chạy mỗi 5 phút (checkpoint_timeout) ⇒ replica "đang basebackup" suốt 5 phút
  # dù cluster chỉ vài MB (đã gặp thật: log đứng ở "waiting for checkpoint"). Fast checkpoint đổi
  # lấy một lần fsync — hoàn toàn xứng đáng cho máy dev.
  pg_basebackup \
    -h "$PRIMARY_HOST" -p "$PRIMARY_PORT" -U "$REPL_USER" \
    -D "$PGDATA" -Fp -Xs -R -w -P --checkpoint=fast
  echo "replica: basebackup xong (standby.signal đã có ⇒ sẽ replay WAL)"
fi

# Passfile nằm ngoài volume (`/var/lib/postgresql`, không phải `data/`) ⇒ container bị recreate là mất,
# phải tạo lại mỗi lần start. Rẻ (1 dòng) nên không cần mount riêng.
install_passfile

exec /usr/local/bin/docker-entrypoint.sh postgres \
  -c hot_standby=on \
  -c default_transaction_read_only=on
