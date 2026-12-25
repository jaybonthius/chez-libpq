#!/bin/sh
# with-server.sh PORT COMMAND...: runs COMMAND beside a server that ends with it.
set -eu
port=$1
shift
here=$(cd "$(dirname "$0")" && pwd)
folder=$(mktemp -d /tmp/chez-libpq.XXXXXX)
finish() {
  if [ -f "$folder/bouncer/pid" ]; then kill -QUIT "$(cat "$folder/bouncer/pid")"; fi
  "$here/server.sh" stop "$folder" "$port" || true
  rm -rf "$folder"
}
trap finish EXIT
trap 'exit 1' INT TERM
"$here/server.sh" init "$folder" "$port"
"$here/server.sh" start "$folder" "$port"
"$PG_BIN/psql" -X -q -v ON_ERROR_STOP=1 -f "$here/setup.sql" \
  "postgresql://tester:pencil%207@/postgres?host=$folder/socket&port=$port"
PGTEST_FOLDER=$folder PGTEST_PORT=$port "$@"
