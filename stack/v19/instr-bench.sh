#!/bin/bash
#
# instr-bench.sh - measure the overhead of instrumentation in PostgreSQL builds
#
# Usage: instr-bench.sh BINDIR [BINDIR ...]
#
# For each BINDIR, the bin directory of an installation (e.g. master and
# master plus a patch), this creates a fresh cluster, loads the test data
# defined below, and runs each case in a session of its own: once to warm
# up, then $RUNS times.  It prints the best run of each case per build,
# relative to the first build.
#
# Each case is a workload at one of three levels of instrumentation:
#   noinstr  none (pg_stat_statements is loaded, but track = none)
#   stmt     per statement: pg_stat_statements with track = all
#   node     per plan node: EXPLAIN ANALYZE, or auto_explain for statements
#            run from PL/pgSQL
#
# With PERF=1, it also counts the instructions the backend executed, with
# perf stat.  Instruction counts repeat to about 0.01% between runs, so they
# show small differences reliably.  Wall clock time varies by a few percent
# even on an otherwise idle machine.  To make it more repeatable, disable
# turbo/boost and use the "performance" CPU frequency governor (as root, and
# not on a production machine):
#   echo 1 > /sys/devices/system/cpu/intel_pstate/no_turbo   # Intel
#   echo 0 > /sys/devices/system/cpu/cpufreq/boost           # AMD
#   cpupower frequency-set -g performance
#
# Environment:
#   WORKDIR      directory for the clusters and results (default: ./instr-bench)
#   PORT         port for the clusters (default: 5499)
#   RUNS         measured runs per case (default: 3)
#   CASES        cases to run (default: all, see add_case below)
#   PERF=1       count instructions (needs kernel.perf_event_paranoid <= 2)
#   SERVER_CPUS  CPUs to pin the server to with taskset, e.g. "2-3"
#   CLIENT_CPUS  CPUs to pin psql to

set -e
[ $# -ge 1 ] || { sed -n '3,/^$/s/^# \{0,1\}//p' "$0"; exit 1; }

WORKDIR=${WORKDIR:-$PWD/instr-bench}
PORT=${PORT:-5499}
RUNS=${RUNS:-3}
SOCK=$WORKDIR/sock
RESULTS=$WORKDIR/results.csv

# ---------------------------------------------------------------------------
# Cases
# ---------------------------------------------------------------------------

NOINSTR="SET pg_stat_statements.track = none;"
STMT="SET pg_stat_statements.track = 'all';"
AUTO_EXPLAIN="$NOINSTR LOAD 'auto_explain';
SET auto_explain.log_min_duration = '1h'; SET auto_explain.log_analyze = on;
SET auto_explain.log_buffers = on; SET auto_explain.log_timing = off;
SET auto_explain.log_nested_statements = on;"

declare -a ALL_CASES
declare -A SETTINGS QUERY
add_case() { ALL_CASES+=("$1"); SETTINGS[$1]=$2; QUERY[$1]=$3; }

# SELECT count(*) over 10M rows: without instrumentation, with
# pg_stat_statements, and with EXPLAIN ANALYZE counting rows only, rows and
# buffers, and everything (the defaults, i.e. also timing)
add_case seq_noinstr "$NOINSTR" "SELECT count(*) FROM t"
add_case seq_stmt "$STMT" "SELECT count(*) FROM t"
add_case seq_node_rows "$NOINSTR" \
	"EXPLAIN (ANALYZE, BUFFERS OFF, TIMING OFF, COSTS OFF, SUMMARY OFF) SELECT count(*) FROM t"
add_case seq_node "$NOINSTR" \
	"EXPLAIN (ANALYZE, BUFFERS, TIMING OFF, COSTS OFF, SUMMARY OFF) SELECT count(*) FROM t"
add_case seq_node_timing "$NOINSTR" \
	"EXPLAIN (ANALYZE, COSTS OFF, SUMMARY OFF) SELECT count(*) FROM t"

# 100k single-row FETCHes from a PL/pgSQL cursor over a table with 100
# partitions
add_case cursor_noinstr "$NOINSTR" "SELECT fetch_all()"
add_case cursor_stmt "$STMT" "SELECT fetch_all()"
add_case cursor_node "$AUTO_EXPLAIN" "SELECT fetch_all()"

# EXPLAIN ANALYZE of a 100k-row INSERT whose row trigger skips every row,
# so that nothing is written
add_case trigger_node "$NOINSTR" \
	"EXPLAIN (ANALYZE, BUFFERS, TIMING OFF, COSTS OFF, SUMMARY OFF) INSERT INTO trig_tab SELECT g FROM generate_series(1, 100000) g"

# A nested loop over 1M rows whose inner index scan never matches: two
# buffer hits per probe and nothing else
add_case nestloop_noinstr "$NOINSTR
SET enable_hashjoin = off; SET enable_mergejoin = off; SET enable_memoize = off;
SET enable_material = off; SET enable_bitmapscan = off; SET enable_indexonlyscan = off;" \
	"SELECT count(*) FROM nl_outer o JOIN nl_inner i ON i.k = o.k"

# 300k single-row SELECTs from PL/pgSQL
add_case selects_stmt "$STMT" "SELECT select_loop()"

CASES=${CASES:-${ALL_CASES[*]}}

# ---------------------------------------------------------------------------
# Test data
# ---------------------------------------------------------------------------

CONF="
shared_buffers = 1GB
shared_preload_libraries = 'pg_stat_statements'
max_parallel_workers_per_gather = 0
jit = off
autovacuum = off
listen_addresses = ''
"

DATA_SQL=$(cat <<'SQL'
CREATE EXTENSION pg_stat_statements;
CREATE EXTENSION pg_prewarm;

-- seq_*
CREATE TABLE t (a int, b int);
INSERT INTO t SELECT g, g FROM generate_series(1, 10000000) g;

-- nestloop_*: odd outer keys, even inner ones over the same range, so that
-- nothing matches and the probes spread over all leaf pages of the index
CREATE TABLE nl_outer AS SELECT g * 2 + 1 AS k FROM generate_series(0, 999999) g;
CREATE TABLE nl_inner AS SELECT g * 20 AS k FROM generate_series(1, 100000) g;
CREATE INDEX nl_inner_k ON nl_inner (k);

-- selects_*
CREATE TABLE one_row (a int);
INSERT INTO one_row VALUES (1);
CREATE FUNCTION select_loop() RETURNS int LANGUAGE plpgsql AS $$
DECLARE x int;
BEGIN
  FOR i IN 1..300000 LOOP
    SELECT a INTO x FROM one_row;
  END LOOP;
  RETURN x;
END $$;

-- cursor_*
CREATE TABLE p (k int, v int) PARTITION BY RANGE (k);
SELECT format('CREATE TABLE p_%s PARTITION OF p FOR VALUES FROM (%s) TO (%s)',
              i, i, i + 1)
  FROM generate_series(1, 100) i \gexec
INSERT INTO p SELECT g % 100 + 1, g FROM generate_series(1, 100000) g;
CREATE FUNCTION fetch_all() RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE
  c CURSOR FOR SELECT v FROM p;
  r record;
  n bigint := 0;
BEGIN
  OPEN c;
  LOOP
    FETCH c INTO r;
    EXIT WHEN NOT FOUND;
    n := n + 1;
  END LOOP;
  CLOSE c;
  RETURN n;
END $$;

-- trigger_*
CREATE TABLE trig_tab (a int);
CREATE FUNCTION trig_skip() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  RETURN NULL;
END $$;
CREATE TRIGGER trig_skip BEFORE INSERT ON trig_tab
  FOR EACH ROW EXECUTE FUNCTION trig_skip();

VACUUM FREEZE ANALYZE;
SQL
)

# All test data is read from shared buffers
PREWARM="SELECT count(pg_prewarm(oid)) FROM pg_class
  WHERE relnamespace = 'public'::regnamespace AND relkind IN ('r', 'i');"

# ---------------------------------------------------------------------------
# Measurement
# ---------------------------------------------------------------------------

server=()
client=()
[ -n "$SERVER_CPUS" ] && server=(taskset -c "$SERVER_CPUS")
[ -n "$CLIENT_CPUS" ] && client=(taskset -c "$CLIENT_CPUS")

if [ -n "$PERF" ] && ! perf stat -e instructions:u -o /dev/null true 2>/dev/null; then
	echo "PERF=1, but perf cannot count instructions here (no perf, no hardware" >&2
	echo "counters in this VM, or kernel.perf_event_paranoid > 2)" >&2
	exit 1
fi

# Send SQL to the psql session of the current case
send() { echo "$*" >&"${PSQL[1]}"; }

# Read the session's output until the next "\echo $1", remembering the last
# "Time:" psql printed; stop on errors
read_until() {
	local line
	ms=
	while read -r -u "${PSQL[0]}" line; do
		case "$line" in
			"$1") return ;;
			Time:*) ms=$(echo "$line" | awk '{print $2}') ;;
			*ERROR*) echo "$name: $line" >&2; exit 1 ;;
			pid=*) pid=${line#pid=} ;;
		esac
	done
}

# Sum a perf stat counter (hybrid CPUs report each kind of core separately)
perf_count() { awk -F, -v ev="$1" '$3 ~ ev && $1 ~ /^[0-9]+$/ { s += $1 } END { print s + 0 }' "$2"; }

mkdir -p "$WORKDIR" "$SOCK"
echo "build,bindir,case,run,ms,instructions" > "$RESULTS"

build=0
for bindir in "$@"; do
	build=$((build + 1))
	data=$WORKDIR/data-$build
	echo "== build $build: $bindir"

	rm -rf "$data"
	"$bindir/initdb" -D "$data" -U postgres --no-sync >/dev/null
	echo "$CONF" >> "$data/postgresql.conf"
	"${server[@]}" "$bindir/pg_ctl" -D "$data" -l "$WORKDIR/server-$build.log" -w \
		-o "-p $PORT -k $SOCK" start >/dev/null
	trap '"$bindir/pg_ctl" -D "$data" -w -m immediate stop >/dev/null 2>&1' EXIT

	echo "$DATA_SQL" | "$bindir/psql" -X -q -v ON_ERROR_STOP=1 -h "$SOCK" -p "$PORT" \
		-U postgres -d postgres >/dev/null

	for name in $CASES; do
		[ -n "${QUERY[$name]}" ] || { echo "unknown case: $name" >&2; exit 1; }

		coproc PSQL { "${client[@]}" "$bindir/psql" -X -q -At -h "$SOCK" -p "$PORT" \
			-U postgres -d postgres 2>&1; }
		pid=
		send "$PREWARM"
		send "${SETTINGS[$name]}"
		send "SELECT 'pid=' || pg_backend_pid();"
		send '\timing on'
		send '\echo READY'
		read_until READY

		# run 0 warms up
		for run in $(seq 0 "$RUNS"); do
			if [ -n "$PERF" ]; then
				perf stat -e instructions:u -x, -o "$WORKDIR/perf.out" -p "$pid" &
				perf_pid=$!
				sleep 0.3		# let perf attach
			fi
			send "${QUERY[$name]};"
			send '\echo DONE'
			read_until DONE
			ins=
			if [ -n "$PERF" ]; then
				kill -INT "$perf_pid"
				wait "$perf_pid" 2>/dev/null || true
				ins=$(perf_count instructions "$WORKDIR/perf.out")
			fi
			[ "$run" -gt 0 ] && echo "$build,$bindir,$name,$run,$ms,$ins" >> "$RESULTS"
		done

		send '\q'
		wait "$PSQL_PID" 2>/dev/null || true
		echo "   $name"
	done

	"$bindir/pg_ctl" -D "$data" -w -m fast stop >/dev/null
	trap - EXIT
done

# ---------------------------------------------------------------------------
# Summary: the best run of each case per build, relative to build 1
# ---------------------------------------------------------------------------

echo
awk -F, -v cases="$CASES" -v builds="$build" -v perf="$PERF" '
function best(arr, k, v) { if (!(k in arr) || v < arr[k]) arr[k] = v }
function rel(v, base) { return base ? (v / base - 1) * 100 : 0 }
NR > 1 {
	k = $3 SUBSEP $1
	best(ms, k, $5); best(ins, k, $6)
}
END {
	printf "%-17s %-5s %9s %8s", "case", "build", "ms", "vs. 1"
	if (perf)
		printf " %15s %8s", "instructions", "vs. 1"
	printf "\n"
	n = split(cases, c, " ")
	for (i = 1; i <= n; i++)
		for (b = 1; b <= builds; b++) {
			k = c[i] SUBSEP b
			base = c[i] SUBSEP 1
			printf "%-17s %-5s %9.1f %+7.1f%%", c[i], b, ms[k], rel(ms[k], ms[base])
			if (perf)
				printf " %15.0f %+7.2f%%", ins[k], rel(ins[k], ins[base])
			printf "\n"
		}
}' "$RESULTS"
echo
echo "raw results: $RESULTS"
