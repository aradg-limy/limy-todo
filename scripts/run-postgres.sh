#!/bin/bash
set -euo pipefail
bin="$1"
home="$2"
export LC_ALL=C
boot="$(sysctl -n kern.boottime | sed -E 's/^\{ sec = ([0-9]+),.*/\1/')"
for file in "$home/postgres/postmaster.pid" "$home/run/.s.PGSQL.5432.lock"; do
  if [ -f "$file" ] && [ "$(stat -f %m "$file")" -lt "$boot" ]; then
    rm -f "$file"
  fi
done
exec "$bin/postgres" -D "$home/postgres" \
  -c listen_addresses= \
  -c "unix_socket_directories=$home/run" \
  -c unix_socket_permissions=0700 \
  -c max_connections=20 \
  -c shared_buffers=32MB \
  -c wal_sync_method=fsync_writethrough
