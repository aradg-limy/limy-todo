#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/env.sh
unset PGHOST PGPORT PGUSER PGDATABASE PGOPTIONS PGSERVICE PGPASSWORD
./scripts/build.sh

home="$HOME/Library/Application Support/Todobar"
agents="$HOME/Library/LaunchAgents"
domain="gui/$(id -u)"
app="$HOME/Applications/Todobar.app"
export LC_ALL=C

stop_agent() {
  launchctl bootout "$domain/$1" 2>/dev/null || true
  for _ in $(seq 1 60); do
    launchctl print "$domain/$1" >/dev/null 2>&1 || return 0
    sleep 0.5
  done
  echo "$1 did not stop" >&2
  exit 1
}

stop_app() {
  stop_agent local.todobar.app
  pkill -U "$(id -u)" -f "^$app/Contents/MacOS/Todobar" 2>/dev/null || true
  for _ in $(seq 1 20); do
    pgrep -U "$(id -u)" -f "^$app/Contents/MacOS/Todobar" >/dev/null || return 0
    sleep 0.25
  done
  echo "Todobar is still running" >&2
  exit 1
}

restore() {
  code=$?
  if [ "$code" != 0 ] && [ -d "$app" ] && [ -f "$agents/local.todobar.app.plist" ]; then
    launchctl bootstrap "$domain" "$agents/local.todobar.app.plist" 2>/dev/null || true
    echo "Install failed. The previous version was started again." >&2
  fi
}

umask 077
mkdir -p "$home/run" "$home/backups"
chmod 700 "$home" "$home/run" "$home/backups"
umask 022
mkdir -p "$agents" "$HOME/Applications"

trap restore EXIT
stop_app

if [ ! -f "$home/postgres/PG_VERSION" ]; then
  rm -rf "$home/postgres.new"
  "$pg/initdb" -D "$home/postgres.new" -U "$USER" -A peer -E UTF8 >/dev/null
  mv "$home/postgres.new" "$home/postgres"
fi

new="$(mktemp)"
cat > "$new" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>local.todobar.postgres</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>$home/run-postgres.sh</string>
    <string>$pg</string>
    <string>$home</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ExitTimeOut</key><integer>30</integer>
  <key>StandardErrorPath</key><string>$home/postgres.log</string>
</dict>
</plist>
PLIST
plutil -lint "$new" >/dev/null
if ! cmp -s "$new" "$agents/local.todobar.postgres.plist" ||
  ! cmp -s scripts/run-postgres.sh "$home/run-postgres.sh"; then
  stop_agent local.todobar.postgres
  install -m 700 scripts/run-postgres.sh "$home/run-postgres.sh"
  install -m 644 "$new" "$agents/local.todobar.postgres.plist"
fi
rm -f "$new"
launchctl print "$domain/local.todobar.postgres" >/dev/null 2>&1 ||
  launchctl bootstrap "$domain" "$agents/local.todobar.postgres.plist"

for attempt in $(seq 1 60); do
  "$pg/pg_isready" -q -h "$home/run" && break
  [ "$attempt" = 60 ] && { echo "Postgres did not start, see $home/postgres.log" >&2; exit 1; }
  sleep 0.5
done

exists="$("$pg/psql" -h "$home/run" -d postgres -Atc "select 1 from pg_database where datname = 'todobar'")"
if [ "$exists" = 1 ]; then
  dump="$home/backups/todobar-$(date +%Y%m%d-%H%M%S).dump"
  (umask 077; "$pg/pg_dump" -h "$home/run" -Fc --exclude-table-data=slack_checks -f "$dump.part" todobar)
  mv "$dump.part" "$dump"
  find "$home/backups" -name "todobar-*.dump" -mtime +30 -delete
  ls -1t "$home/backups/"todobar-*.dump | tail -n +31 | while IFS= read -r old; do rm -f "$old"; done
else
  "$pg/createdb" -h "$home/run" todobar
fi

rm -rf "$app.new"
ditto dist/Todobar.app "$app.new"
rm -rf "$app"
mv "$app.new" "$app"
cat > "$agents/local.todobar.app.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>local.todobar.app</string>
  <key>ProgramArguments</key><array><string>$app/Contents/MacOS/Todobar</string></array>
  <key>AssociatedBundleIdentifiers</key><string>local.todobar.app</string>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>ProcessType</key><string>Interactive</string>
</dict>
</plist>
PLIST
plutil -lint "$agents/local.todobar.app.plist" >/dev/null
launchctl bootstrap "$domain" "$agents/local.todobar.app.plist"
for attempt in $(seq 1 20); do
  launchctl print "$domain/local.todobar.app" | grep -q "state = running" && break
  [ "$attempt" = 20 ] && { echo "Todobar did not start" >&2; exit 1; }
  sleep 0.5
done
echo "Installed $app"
