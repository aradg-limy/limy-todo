sdk=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk
plugins=/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing
pg=/opt/homebrew/opt/postgresql@18/bin
[ -d "$sdk" ] || { echo "Missing SDK: $sdk" >&2; exit 1; }
[ -x "$pg/postgres" ] || { echo "Missing Postgres 18: brew install postgresql@18" >&2; exit 1; }
