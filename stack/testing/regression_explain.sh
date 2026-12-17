#!/bin/bash
set -eu
version=$1;
source_path=$2
out=$PWD/plans/$3
bin=/usr/local/pgsql-$version/bin; data=$(mktemp -d)/data
export PGPORT=54399

"$bin/initdb" -D "$data" --no-locale -E UTF8 -A trust >/dev/null
cat >> "$data/postgresql.conf" <<'EOF'
session_preload_libraries = 'auto_explain'
auto_explain.log_min_duration = 0
auto_explain.log_level = info
auto_explain.log_nested_statements = on
autovacuum = off
EOF

"$bin/pg_ctl" -D "$data" -l "$data/log" -w start
make -C "$source_path/src/test/regress" installcheck || true
"$bin/pg_ctl" -D "$data" -m fast stop

rm -rf "$out"; mkdir -p "$out"
for f in "$source_path"/src/test/regress/results/*.out; do
  sed -E \
    -e 's/^([[:space:]]*"Actual Startup Time": )[0-9]*\.[0-9]*,/\1N,/' \
    -e 's/^([[:space:]]*"Actual Total Time": )[0-9]*\.[0-9]*,/\1N,/' \
    -e 's/duration: [0-9]*\.[0-9]* ms/duration: N ms/g' \
    -e 's/cost=[0-9]*[.]*[0-9]*\.\.[0-9]*[.]*[0-9]*/cost=N\.\.N/g' \
    -e 's/rows=[0-9]+/rows=NN/g' \
    -e 's/^([[:space:]]*Query Parameters: ).+$/\1$1 = .../' \
    -e 's/^([[:space:]]*"Temp Written Blocks": )[0-9]+,/\1N,/' \
    -e 's/^([[:space:]]*"Temp Read Blocks": )[0-9]+,/\1N,/' \
    -e 's/pg_stat_get_backend_io\([0-9]*\)/pg_stat_get_backend_io\(N\)/g' \
    -e "s/'[a-zA-Z0-9.:[:space:]]+'::timestamptz/'NNNN'::timestamptz/g" \
    -e "s/'[a-zA-Z0-9.:[:space:]]+'::timestamp/'NNNN'::timestamp/g" \
    -e "s/'[a-zA-Z0-9.:[:space:]]+' ([<=>]+) last_seq_scan/'NNNN' \1 last_seq_scan/g" \
    -e "s/'[a-zA-Z0-9.:[:space:]]+' ([<=>]+) last_idx_scan/'NNNN' \1 last_idx_scan/g" \
    -e "s/'[a-zA-Z0-9.:[:space:]]+' ([<=>]+) stats_reset /'NNNN' \1 stats_reset/g" \
    -e 's/Buckets: [0-9]*/Buckets: NN/g' \
    -e 's/[0-9]+ ([<=>]+) [0-9]+/NN \1 NN/g' \
    -e 's/wal_bytes ([<=>]+) [0-9]+/wal_bytes \1 NN/g' \
    -e 's/Memory Usage: [0-9]*/Memory Usage: NN/g' \
    -e 's/"Hash Buckets": [0-9]*/"Hash Buckets": NN/g' \
    -e 's/"Peak Memory Usage": [0-9]*/"Peak Memory Usage": NN/g' \
    -e 's/SELECT [0-9]+ ([<=>]+) [0-9]+/SELECT NN \1 NN/g' \
    -e 's/Estimates: capacity=[0-9]+ distinct keys=[1-9]+ lookups=[0-9]+ hit percent=[0-9]*[.]*[0-9]*%/Estimates: capacity=NN distinct keys=NN lookups=NN hit percent=N\.N%/' \
    "$f" > "$out/$(basename "$f")"
done
exit
    -e 's/duration: [0-9.]+ ms/duration: N ms/' \
    -e 's/ +\(cost=[^)]*\)//' \
    -e 's/pg_(toast|temp)_[0-9]+/pg_\1_N/g' \
