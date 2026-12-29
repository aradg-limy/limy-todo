#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/env.sh
export LC_ALL=C
work="$(mktemp -d /tmp/todobar-test.XXXXXX)"
trap '"$pg/pg_ctl" -D "$work/data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$work"' EXIT
"$pg/initdb" -D "$work/data" -U "$USER" -A peer -E UTF8 --no-sync >/dev/null
"$pg/pg_ctl" -D "$work/data" -l "$work/log" -w \
  -o "-c listen_addresses='' -c unix_socket_directories='$work' -c fsync=off" start >/dev/null
export TODOBAR_TEST_SOCKET="$work/.s.PGSQL.5432"
swift test --sdk "$sdk" -Xswiftc -plugin-path -Xswiftc "$plugins" "$@"
