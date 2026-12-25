#!/bin/sh
# run.sh SCHEME DEPENDENCIES, beside the server of tests/with-server.sh.
set -eu
settings="host=$PGTEST_FOLDER/socket port=$PGTEST_PORT user=tester password='pencil 7' dbname=postgres"
"$PG_BIN/psql" -X -q "$settings" <<'SQL'
create table measured(id bigint, name text, amount numeric(12,2), at timestamptz, note text);
insert into measured
  select i, 'customer ' || i, (i % 100000) / 100.0, timestamptz '2026-01-01 00:00+00' + i * interval '37 seconds',
         case when i % 10 = 0 then null when i % 97 = 0 then 'naïve café 東京 🚀 ' || i else md5(i::text) end
  from generate_series(1, 1000000) i;
vacuum analyze measured;
SQL
for level in 2 3; do
  echo "optimize-level $level"
  "$1" -q --libdirs "src::build/o$level/src:$2" --program "build/o$level/bench/stream.so" "$settings"
done
echo 'psql, FETCH_COUNT=1000, the whole process'
for i in 1 2 3 4 5; do
  ( time -p "$PG_BIN/psql" -X -A -t -v FETCH_COUNT=1000 -c 'select * from measured' "$settings" > /dev/null ) 2>&1 | grep real
done
