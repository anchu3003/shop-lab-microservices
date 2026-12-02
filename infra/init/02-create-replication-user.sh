#!/bin/bash
# ==============================================================================
# 02-create-replication-user.sh — tạo role streaming replication cho read replica (SL-4.4)
#
# Được Postgres image gọi MỘT LẦN khi data dir còn rỗng (cùng lúc 01-create-databases.sh).
# ⇒ Áp dụng cho volume mới: `bash tools/reset-infra.sh` một lần khi nâng cấp từ trước SL-4.4.
#
# Vì sao phải sửa `pg_hba.conf` thủ công:
#   `pg_basebackup` mở connection kiểu **replication**, mà default `pg_hba.conf` của image chỉ cho
#   replication từ localhost. Không thêm dòng `host replication ...` thì replica không bao giờ lấy
#   được bản basebackup, và lỗi chỉ hiện ở log container replica ("no pg_hba.conf entry").
#
# Bảo mật: chỉ mở cho dải mạng Docker (172.16.0.0/12), không mở `0.0.0.0/0`; password lấy từ
# POSTGRES_REPLICATION_PASSWORD (`:?` trong compose ⇒ thiếu là compose báo lỗi ngay).
# ==============================================================================
set -euo pipefail

db_user="${POSTGRES_USER:?POSTGRES_USER chưa được set}"
db_main="${POSTGRES_DB:-$db_user}"
repl_user="${POSTGRES_REPLICATION_USER:-replicator}"
repl_pass="${POSTGRES_REPLICATION_PASSWORD:?POSTGRES_REPLICATION_PASSWORD chưa được set}"

echo "init: tạo/refresh role replication '$repl_user'"

# Quote `%I`/`%L` để password có ký tự đặc biệt vẫn đúng, và để `$$` không bị shell expand.
# Heredoc quote ('EOSQL') ⇒ shell KHÔNG expand gì; tham số truyền qua `-v` của psql.
psql -v ON_ERROR_STOP=1 \
     --username "$db_user" \
     --dbname "$db_main" \
     -v repl_user="$repl_user" \
     -v repl_pass="$repl_pass" <<'EOSQL'
SELECT format('CREATE ROLE %I WITH REPLICATION LOGIN PASSWORD %L', :'repl_user', :'repl_pass')
WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'repl_user')\gexec
SELECT format('ALTER ROLE %I WITH REPLICATION LOGIN PASSWORD %L', :'repl_user', :'repl_pass')\gexec
EOSQL

hba_file="${PGDATA:?PGDATA chưa được set}/pg_hba.conf"
hba_line="host replication ${repl_user} 172.16.0.0/12 scram-sha-256"

# Idempotent: chạy lại script (vd sau khi xoá volume nhưng giữ PGDATA?) không sinh dòng trùng.
if ! grep -qxF "$hba_line" "$hba_file"; then
  printf '%s\n' "$hba_line" >> "$hba_file"
  echo "init: đã thêm vào pg_hba.conf → $hba_line"
fi

psql -v ON_ERROR_STOP=1 --username "$db_user" --dbname "$db_main" -tAc "select pg_reload_conf()" > /dev/null

echo "init: replication sẵn sàng (user=$repl_user, wal_level=$(psql -tAc 'show wal_level' --username "$db_user" --dbname "$db_main"), max_wal_senders=$(psql -tAc 'show max_wal_senders' --username "$db_user" --dbname "$db_main"))"
