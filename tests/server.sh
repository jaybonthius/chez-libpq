#!/bin/sh
# server.sh init|start|stop|kill FOLDER PORT
# A PostgreSQL server of the tests' own in FOLDER, from the programs in PG_BIN.
set -eu
command=$1 folder=$2 port=$3
# Without a locale in the environment, macOS starts a thread to find one,
# and a server refuses to run with threads.
export LC_ALL=C

case $command in
init)
  mkdir -p "$folder/socket"
  chmod 700 "$folder/socket"
  printf 'pencil 7' > "$folder/password"
  "$PG_BIN/initdb" -D "$folder/data" -U tester --pwfile="$folder/password" -A scram-sha-256 \
    -E UTF8 --locale-provider=libc --locale=C --no-sync > "$folder/initdb.log"
  (
    cd "$folder"
    authority() {
      openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=$1" -keyout "$1.key" -out "$1.crt" 2>/dev/null
    }
    certificate() {
      openssl req -newkey rsa:2048 -nodes -subj "/CN=$2" -keyout "$1.key" -out "$1.csr" 2>/dev/null
      printf '%s\n' "$3" > "$1.ext"
      openssl x509 -req -in "$1.csr" -CA authority.crt -CAkey authority.key -CAcreateserial \
        -days 2 -sha256 -extfile "$1.ext" -out "$1.crt" 2>/dev/null
      chmod 600 "$1.key"
    }
    authority authority
    authority other-authority
    certificate server localhost 'subjectAltName=DNS:localhost'
    certificate address elsewhere 'subjectAltName=IP:127.0.0.1'
    certificate client certified 'extendedKeyUsage=clientAuth'
  )
  cp "$folder/server.crt" "$folder/server.key" "$folder/address.crt" "$folder/address.key" \
    "$folder/authority.crt" "$folder/data/"
  cat >> "$folder/data/postgresql.conf" <<CONFIGURATION
listen_addresses = '127.0.0.1'
port = $port
unix_socket_directories = '$folder/socket'
ssl = on
ssl_ca_file = 'authority.crt'
fsync = off
timezone = 'UTC'
log_statement = all
log_line_prefix = '%m [%p] '
CONFIGURATION
  cat > "$folder/data/pg_hba.conf" <<CONFIGURATION
local all all scram-sha-256
hostnossl all unencrypted 127.0.0.1/32 trust
hostnossl all encrypted 127.0.0.1/32 reject
hostssl all certified 127.0.0.1/32 cert
host all all 127.0.0.1/32 scram-sha-256
CONFIGURATION
  ;;
start)
  "$PG_BIN/pg_ctl" -D "$folder/data" -l "$folder/log" -w -s start
  ;;
stop)
  "$PG_BIN/pg_ctl" -D "$folder/data" -m immediate -w -s stop
  ;;
kill)
  kill -9 "$(head -n 1 "$folder/data/postmaster.pid")"
  ;;
esac
