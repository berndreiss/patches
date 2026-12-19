#!/bin/bash

usage() {
    echo "Usage: [RUN_PG=YES|NO] [KEEP_DATA=YES|NO] $(basename "$0") <directory for binaries> <directory for source code> <directory for output> [<port>]" >&2
    exit 1
}

[ -z "${3-}" ] && usage

set -eu

#DIRECTORY FOR BINARIES
bin="$1";
#DIRECTORY FOR SOURCE CODE
source_path="$2"
#DIRECTORY FOR OUTPUT FILES
out="$3"
export PGPORT="${4:-54399}"

#FLAG WHETHER TO RUN PG, IF NOT YES, ONLY NORMALIZE EXISTING OUTPUT
RUN_PG="${RUN_PG:-YES}"

if [[ "$RUN_PG" == YES ]]; then

    #SET UP TEMPORARY DATA DIRECTORY FOR PG
    datadir=$(mktemp -d)
    data="$datadir/data"

    #INIT THE CLUSTER
    "$bin/initdb" -D "$data" --no-locale -E UTF8 -A trust >/dev/null
    cat >> "$data/postgresql.conf" <<'EOF'
    session_preload_libraries = 'auto_explain'
    auto_explain.log_min_duration = 0
    auto_explain.log_level = info
    auto_explain.log_nested_statements = on
    autovacuum = off
EOF

    #START UP PG INSTANCE, RUN REGRESSION TESTS AND STOP AGAIN
    "$bin/pg_ctl" -D "$data" -l "$data/log" -w start
    make -C "$source_path/src/test/regress" installcheck || true
    "$bin/pg_ctl" -D "$data" -m fast stop
fi

#RECREATE DIRECTORY FOR OUTPUT FILES
rm -rf "$out"; mkdir -p "$out"

#NORMALIZE EXPLAIN OUTPUT
for f in "$source_path"/src/test/regress/results/*.out; do
  sed -E \
    -e 's/^([[:space:]]*"Actual (Startup|Total) Time": )[0-9.]*/\1N/g' \
    -e 's/((duration|time|Time)[=:][[:space:]]?)[0-9.]+/\1N/g' \
    -e ':temp' -e 's/^([[:space:]]*"Temp (Written|Read) Blocks": N*)[0-9]/\1N/' -e 't temp' \
    -e ':bucket' -e 's/((Buckets|Memory Usage)"?: N*)[0-9]/\1N/' -e 't bucket' \
    -e ':pgstat' -e 's/(pg_stat_get_backend_io\(N*)[0-9]/\1N/' -e 't pgstat' \
    -e ':comppre' -e 's/[0-9](N*) ([<=>]+)/N\1 \2/' -e 't comppre' \
    -e ':comppost' -e 's/([<=>]+) (N*)[0-9]/\1 \2N/' -e 't comppost' \
    -e "s/'[0-9{},]+'::(oid|pg_[a-z])/'NN'::\1/g" \
    -e "s/'[a-zA-Z0-9.:+[:space:]-]+'(::(timestamptz|timestamp))/'NNNN'\1/g" \
    -e "s/'[a-zA-Z0-9.:+[:space:]-]+' ([<=>]+) (last_seq_scan|last_idx_scan|stats_reset)/'NNNN' \1 \2/g" \
    -e 's/^([[:space:]]*Query Parameters: ).+$/\1$1 = .../' \
    -e 's/pg_temp_[0-9]+/pg_temp_NN/g' \
    -e "s/(pg_stat_have_stats\('index', )[0-9]+, [0-9]+/\1NN, NN/g" \
    -e "s/(relid|oid) = ?'[0-9]+'/\1 = 'NN/g" \
    -e "s/(pg[a-z_]+\.pg[a-z_]+\(')[0-9]+/\1NN/g" \
    -e 's/(pg_stat_get_((xact_)?(function_calls|tuples_inserted)|live_tuples)\()[0-9]+/\1NN/g' \
    -e "s/(= ?)'[0-9]+'/\1'NN'/g" \
    -e "s#(['"\""[:space:]])(/[a-zA-Z0-9_.]+)+#\1PATH#g" \
    "$f" > "$out/$(basename "$f")"
done

#REMOVE THE TEMPORARY DATA DIRECTORY
if [[ "$RUN_PG" == YES && "$KEEP_DATA" != YES ]]; then
    rm -rf $datadir
fi

#UNSET FLAG FOR FUTURE RUNS
unset RUN_PG
exit
