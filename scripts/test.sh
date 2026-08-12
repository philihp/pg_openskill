#!/usr/bin/env bash
# Spin up a throwaway Postgres cluster, install the extension SQL (with
# @extschema@ substituted, mimicking a pg_tle install into schema "openskill"),
# and run the parity + API tests.
set -euo pipefail

cd "$(dirname "$0")/.."

PGVER_BIN="$(pg_config --bindir)"
CLUSTER="$(mktemp -d "${TMPDIR:-/tmp}/pg_openskill_test.XXXXXX")"
PORT="${PGPORT_TEST:-54329}"
export PGHOST="$CLUSTER" PGPORT="$PORT" PGDATABASE=postgres PGUSER=postgres

cleanup() {
  "$PGVER_BIN/pg_ctl" -D "$CLUSTER/data" stop -m immediate -s 2>/dev/null || true
  rm -rf "$CLUSTER"
}
trap cleanup EXIT

"$PGVER_BIN/initdb" -D "$CLUSTER/data" -U postgres --no-sync -A trust >/dev/null
"$PGVER_BIN/pg_ctl" -D "$CLUSTER/data" -s -w \
  -o "-p $PORT -k $CLUSTER -c listen_addresses='' -c fsync=off" start >/dev/null

psql -qX -v ON_ERROR_STOP=1 -c "CREATE SCHEMA openskill;"
sed 's/@extschema@/openskill/g' pg_openskill--0.1.0.sql | psql -qX -v ON_ERROR_STOP=1

psql -qX -v ON_ERROR_STOP=1 \
  -v fixtures="$(cat test/fixtures.json)" \
  -f test/parity.sql
psql -qX -v ON_ERROR_STOP=1 -f test/api.sql

echo "ALL TESTS PASSED"
