#!/usr/bin/env bash
# CPU-bound pgbench and sysbench comparison of server images.
#
#   tests/bench.sh [LABEL=]IMAGE...   (first image is the reference; results in $OUT)
#
# Every image runs at once with its datadir on tmpfs and its shipped config, so the working
# set is in memory and the disk is out of the measurement (CPU efficiency, not I/O). Only the
# server under test is unpaused; the others are frozen (docker pause). Server and clients are
# pinned to disjoint CPU sets (default: three physical cores each, both SMT threads). The
# clients are two long-lived containers (pgbench from one fixed image, sysbench from a
# debian image built here) that reach every server over a shared socket volume: no network
# is created. Rounds rotate the image order; the summary is the median of the rounds.
# Before every cell the box must be idle (no foreign containers unless FOREIGN_CONTAINERS=ignore, no foreign CPU load); the
# CPU time not accounted to the bench cgroups is recorded per cell (foreign_pct) and a cell
# above FOREIGN_MAX is retried.
set -uo pipefail

[ $# -ge 1 ] || { echo "usage: $0 [LABEL=]IMAGE..." >&2; exit 2; }
LABELS=(); IMAGES=()
for a in "$@"; do
    if [[ "$a" == *=* ]]; then LABELS+=("${a%%=*}"); IMAGES+=("${a#*=}"); else LABELS+=("$a"); IMAGES+=("$a"); fi
done
PGBENCH_IMAGE="${PGBENCH_IMAGE:-lwa-pgbench:base}"
SYSBENCH="${SYSBENCH:-lwa-pg-bench-client:sysbench}"
DURATION="${DURATION:-60}"
WARMUP="${WARMUP:-15}"
ROUNDS="${ROUNDS:-3}"
CLIENTS="${CLIENTS:-1 16 64}"
WORKLOADS="${WORKLOADS:-pgbench_select pgbench_tpcb sysbench_rw}"
SCALE="${SCALE:-50}"
TABLES="${TABLES:-8}"
TABLE_SIZE="${TABLE_SIZE:-100000}"
SERVER_CPUS="${SERVER_CPUS:-0-2,6-8}"
CLIENT_CPUS="${CLIENT_CPUS:-3-5,9-11}"
CLIENT_NCPU="${CLIENT_NCPU:-6}"
TOTAL_NCPU="${TOTAL_NCPU:-$(nproc)}"
SELECT_SAMPLING="${SELECT_SAMPLING:-0.1}"
TPCB_SAMPLING="${TPCB_SAMPLING:-1}"
FOREIGN_MAX="${FOREIGN_MAX:-3}"
IDLE_MAX="${IDLE_MAX:-2}"
FOREIGN_CONTAINERS="${FOREIGN_CONTAINERS:-block}"  # ignore: only foreign CPU load blocks, not idle foreign containers
WAIT_BUDGET="${WAIT_BUDGET:-7200}"
OUT="${OUT:-.claude/tmp/bench-$(date +%Y%m%d-%H%M%S)}"
RUN_ID="pgbench-bench-$$"
PW=benchpw
DB=bench
mkdir -p "$OUT"
CSV="$OUT/results.csv"
WAITS="$OUT/waits.log"
echo "round,pos,label,workload,clients,tps,lat_avg_ms,lat_p95_ms,foreign_pct,server_util_pct,client_util_pct,attempts" > "$CSV"
: > "$WAITS"
PGC="${RUN_ID}-pgc"
SBC="${RUN_ID}-sbc"
waited=0

cleanup() {
    docker rm -f "$PGC" "$SBC" >/dev/null 2>&1
    for i in "${!IMAGES[@]}"; do
        docker unpause "${RUN_ID}-$i" >/dev/null 2>&1
        docker rm -f "${RUN_ID}-$i" >/dev/null 2>&1
        docker volume rm -f "${RUN_ID}-sock-$i" >/dev/null 2>&1
    done
}
trap cleanup EXIT

ready() {  # the init server and the final one both log the line: the final one is the second
    [ "$(docker logs "$1" 2>&1 | grep -c 'database system is ready to accept connections')" -ge 2 ]
}

psqlx() {  # psqlx <index> <psql args...>
    local i="$1"; shift
    docker exec -e PGPASSWORD="$PW" "$PGC" psql -h "/s/$i" -U postgres -d "$DB" -qAtX "$@"
}

pgb() {  # pgb <index> <pgbench args...>
    local i="$1"; shift
    docker exec -e PGPASSWORD="$PW" "$PGC" pgbench -h "/s/$i" -U postgres "$@" "$DB" 2>&1
}

sbx() {  # sbx <index> <sysbench args...>
    local i="$1"; shift
    docker exec "$SBC" sysbench "$@" --db-driver=pgsql --pgsql-host="/s/$i" --pgsql-port=5432 \
        --pgsql-user=postgres --pgsql-password="$PW" --pgsql-db="$DB" \
        --tables="$TABLES" --table-size="$TABLE_SIZE" 2>&1
}

busy_jiffies() { awk '/^cpu / {print $2+$3+$4+$7+$8+$9}' /proc/stat; }

cg_usec() {  # cpu time (usec) of a container's cgroup
    local id; id="$(docker inspect -f '{{.Id}}' "$1")"
    awk '$1=="usage_usec" {print $2}' "/sys/fs/cgroup/system.slice/docker-${id}.scope/cpu.stat"
}

bench_usec() {  # server <index>, both clients: "<server> <clients>"
    local a b c
    a="$(cg_usec "${RUN_ID}-$1")"; b="$(cg_usec "$PGC")"; c="$(cg_usec "$SBC")"
    echo "$a $((b + c))"
}

foreign_ps() {  # non-bench containers
    docker ps --format '{{.Names}}' | grep -v "^${RUN_ID}" || true
}

wait_idle() {  # block until no foreign containers and < IDLE_MAX% foreign CPU over 5 s
    while :; do
        local other busy0 busy1 pct
        other="$(foreign_ps | tr '\n' ' ')"
        [ "$FOREIGN_CONTAINERS" = ignore ] && other=""
        busy0="$(busy_jiffies)"; sleep 5; busy1="$(busy_jiffies)"
        pct="$(awk -v a="$busy0" -v b="$busy1" -v n="$TOTAL_NCPU" 'BEGIN {printf "%.1f", (b - a) / (5 * 100 * n) * 100}')"
        if [ -z "$other" ] && awk -v p="$pct" -v m="$IDLE_MAX" 'BEGIN {exit !(p < m)}'; then return 0; fi
        if [ "$waited" -ge "$WAIT_BUDGET" ]; then
            echo "$(date -u +%FT%TZ) wait budget exhausted, proceeding (busy ${pct}%, containers: ${other:-none})" | tee -a "$WAITS" >&2
            return 0
        fi
        echo "$(date -u +%FT%TZ) waiting: busy ${pct}%, foreign containers: ${other:-none} (waited ${waited}s)" | tee -a "$WAITS" >&2
        sleep 55; waited=$((waited + 60))
    done
}

p95_ms() {  # per-transaction pgbench logs on stdin: latency (us) is field 3; nearest-rank p95
    python3 -I -c '
import math, sys
v = sorted(int(l.split()[2]) for l in sys.stdin if l.strip())
print("%.3f" % (v[math.ceil(0.95 * len(v)) - 1] / 1000) if v else "")
'
}

cell_pgbench() {  # cell_pgbench <index> <select|tpcb> <clients>; prints tps,avg,p95
    local i="$1" kind="$2" c="$3" j rate extra o tps avg p95
    j=$(( c < CLIENT_NCPU ? c : CLIENT_NCPU ))
    if [ "$kind" = select ]; then rate="$SELECT_SAMPLING"; extra=(-S); else rate="$TPCB_SAMPLING"; extra=(); fi
    docker exec "$PGC" sh -c 'rm -f /log/*'
    o="$(pgb "$i" -n "${extra[@]}" -c "$c" -j "$j" -T "$DURATION" --log --log-prefix=/log/pgb --sampling-rate="$rate")"
    tps="$(awk '/^tps =/ {print $3}' <<<"$o")"
    avg="$(awk '/^latency average/ {print $4}' <<<"$o")"
    p95="$(docker exec "$PGC" sh -c 'cat /log/pgb*' | p95_ms)"
    docker exec "$PGC" sh -c 'rm -f /log/*'
    [ -n "$tps" ] || echo "$o" >> "$OUT/errors.log"
    echo "$tps,$avg,$p95"
}

cell_sysbench() {  # cell_sysbench <index> <threads>; prints tps,avg,p95
    local i="$1" t="$2" o tps avg p95
    o="$(sbx "$i" oltp_read_write --threads="$t" --time="$DURATION" --percentile=95 --report-interval=0 run)"
    tps="$(awk '/transactions:/ {gsub(/\(/,"",$3); print $3}' <<<"$o")"
    avg="$(awk '$1=="avg:" {print $2}' <<<"$o")"
    p95="$(awk '/95th percentile:/ {print $3}' <<<"$o")"
    [ -n "$tps" ] || echo "$o" >> "$OUT/errors.log"
    echo "$tps,$avg,$p95"
}

measure() {  # measure <index> <workload> <clients>; prints tps,avg,p95,foreign_pct,server_util,client_util,attempts
    local i="$1" w="$2" c="$3" attempt=0 res t0 t1 b0 b1 u0 u1 foreign util
    while :; do
        attempt=$((attempt + 1))
        wait_idle
        psqlx "$i" -c CHECKPOINT >/dev/null
        t0="$(date +%s.%N)"; b0="$(busy_jiffies)"; u0="$(bench_usec "$i")"
        case "$w" in
            pgbench_select) res="$(cell_pgbench "$i" select "$c")" ;;
            pgbench_tpcb) res="$(cell_pgbench "$i" tpcb "$c")" ;;
            sysbench_rw) res="$(cell_sysbench "$i" "$c")" ;;
        esac
        t1="$(date +%s.%N)"; b1="$(busy_jiffies)"; u1="$(bench_usec "$i")"
        foreign="$(awk -v t0="$t0" -v t1="$t1" -v b0="$b0" -v b1="$b1" -v u0="$u0" -v u1="$u1" -v n="$TOTAL_NCPU" \
            'BEGIN {split(u0, a, " "); split(u1, b, " "); printf "%.1f", ((b1 - b0) / 100 - (b[1] - a[1] + b[2] - a[2]) / 1e6) / ((t1 - t0) * n) * 100}')"
        util="$(awk -v t0="$t0" -v t1="$t1" -v u0="$u0" -v u1="$u1" -v n="$CLIENT_NCPU" \
            'BEGIN {split(u0, a, " "); split(u1, b, " "); printf "%.0f,%.0f", (b[1] - a[1]) / 1e6 / ((t1 - t0) * n) * 100, (b[2] - a[2]) / 1e6 / ((t1 - t0) * n) * 100}')"
        if [ -n "${res%%,*}" ] && awk -v f="$foreign" -v m="$FOREIGN_MAX" 'BEGIN {exit !(f < m)}'; then break; fi
        echo "retry $w/$c on image $i: foreign ${foreign}%, result '$res'" | tee -a "$WAITS" >&2
        [ "$attempt" -lt 3 ] || break
    done
    echo "$res,$foreign,$util,$attempt"
}

if ! docker image inspect "$SYSBENCH" >/dev/null 2>&1; then
    docker build --network host --label claude.adhoc=1 -t "$SYSBENCH" - <<'EOF' || exit 1
FROM debian:13-slim
RUN apt-get update && apt-get install -y --no-install-recommends sysbench ca-certificates \
    && rm -rf /var/lib/apt/lists/* && sysbench --help | grep -q pgsql
EOF
fi

for i in "${!IMAGES[@]}"; do
    docker volume create --label claude.adhoc=1 "${RUN_ID}-sock-$i" >/dev/null || exit 1
    {
        echo "${LABELS[$i]} ${IMAGES[$i]}"
        docker image inspect "${IMAGES[$i]}" --format '  id {{.Id}} digests {{.RepoDigests}} size {{.Size}}'
    } >> "$OUT/images.txt"
done

for i in "${!IMAGES[@]}"; do
    echo "== start $i: ${LABELS[$i]} (${IMAGES[$i]})"
    docker run -d --name "${RUN_ID}-$i" --label claude.adhoc=1 --network none --cpuset-cpus "$SERVER_CPUS" \
        --shm-size=1g --tmpfs /var/lib/postgresql:size=6g \
        -v "${RUN_ID}-sock-$i:/var/run/postgresql" \
        -e POSTGRES_PASSWORD="$PW" -e POSTGRES_DB="$DB" \
        "${IMAGES[$i]}" >/dev/null || exit 1
done

SOCKS=()
for i in "${!IMAGES[@]}"; do SOCKS+=(-v "${RUN_ID}-sock-$i:/s/$i"); done
docker run -d --init --name "$PGC" --label claude.adhoc=1 --network none --cpuset-cpus "$CLIENT_CPUS" \
    --tmpfs /log:size=2g "${SOCKS[@]}" \
    --entrypoint tail "$PGBENCH_IMAGE" -f /dev/null >/dev/null || exit 1
docker run -d --init --name "$SBC" --label claude.adhoc=1 --network none --cpuset-cpus "$CLIENT_CPUS" \
    "${SOCKS[@]}" \
    --entrypoint tail "$SYSBENCH" -f /dev/null >/dev/null || exit 1
docker exec "$PGC" pgbench --version | tee -a "$OUT/versions.txt"
docker exec "$SBC" sysbench --version | tee -a "$OUT/versions.txt"

for i in "${!IMAGES[@]}"; do
    for _ in $(seq 1 90); do ready "${RUN_ID}-$i" && break; sleep 2; done
    ready "${RUN_ID}-$i" || { docker logs --tail 30 "${RUN_ID}-$i"; exit 1; }
    echo "${LABELS[$i]}: $(psqlx "$i" -c 'select version()')" | tee -a "$OUT/versions.txt"
    psqlx "$i" -c 'select name || '"'='"' || setting from pg_settings order by name' > "$OUT/settings-${LABELS[$i]}.txt"
    pgb "$i" -i -s "$SCALE" -q >/dev/null || exit 1
    sbx "$i" oltp_read_write --threads=8 prepare >/dev/null || exit 1
    psqlx "$i" -c 'VACUUM ANALYZE' >/dev/null || exit 1
    psqlx "$i" -c CHECKPOINT >/dev/null
    docker pause "${RUN_ID}-$i" >/dev/null
done

ref="$(grep -E '^max_connections=' "$OUT/settings-${LABELS[0]}.txt")"
for i in "${!IMAGES[@]}"; do
    grep -qF "$ref" "$OUT/settings-${LABELS[$i]}.txt" || { echo "max_connections differs on ${LABELS[$i]}" >&2; exit 1; }
    diff -u "$OUT/settings-${LABELS[0]}.txt" "$OUT/settings-${LABELS[$i]}.txt" > "$OUT/settings-diff-${LABELS[$i]}.txt"
done

n="${#IMAGES[@]}"
for r in $(seq 1 "$ROUNDS"); do
    for k in $(seq 0 $((n - 1))); do
        i=$(( (k + r - 1) % n ))
        echo "== round $r position $k: ${LABELS[$i]}"
        docker unpause "${RUN_ID}-$i" >/dev/null
        wait_idle
        psqlx "$i" -c CHECKPOINT >/dev/null
        pgb "$i" -n -S -c 16 -j "$CLIENT_NCPU" -T "$WARMUP" >/dev/null
        pgb "$i" -n -c 16 -j "$CLIENT_NCPU" -T "$WARMUP" >/dev/null
        sbx "$i" oltp_read_write --threads=16 --time="$WARMUP" --report-interval=0 run >/dev/null
        for w in $WORKLOADS; do
            for c in $CLIENTS; do
                echo "$r,$k,${LABELS[$i]},$w,$c,$(measure "$i" "$w" "$c")" | tee -a "$CSV"
            done
        done
        docker pause "${RUN_ID}-$i" >/dev/null
    done
done

python3 -I - "$CSV" "${LABELS[@]}" > "$OUT/summary.md" <<'EOF'
import csv, statistics, sys
rows = list(csv.DictReader(open(sys.argv[1])))
labels = sys.argv[2:]
ref = labels[0]
d = {}
for r in rows:
    k = (r["workload"], int(r["clients"]), r["label"])
    d.setdefault(k, {"tps": [], "p95": [], "foreign": [], "srv": [], "cli": []})
    d[k]["srv"].append(float(r["server_util_pct"] or 0)); d[k]["cli"].append(float(r["client_util_pct"] or 0))
    d[k]["tps"].append(float(r["tps"] or 0)); d[k]["p95"].append(float(r["lat_p95_ms"] or 0))
    d[k]["foreign"].append(float(r["foreign_pct"] or 0))
workloads = list(dict.fromkeys(r["workload"] for r in rows))
clients = sorted({int(r["clients"]) for r in rows})
for w in workloads:
    for key, title, fmt in (("tps", "TPS", "{:,.0f}"), ("p95", "p95 latency (ms)", "{:.3f}")):
        print(f"\n### {w}: {title}, median of rounds (% vs {ref}) [min-max]\n")
        print("| clients | " + " | ".join(labels) + " |")
        print("|---:|" + "---:|" * len(labels))
        for c in clients:
            base = statistics.median(d[(w, c, ref)][key])
            cells = []
            for lb in labels:
                v = d[(w, c, lb)][key]
                m = statistics.median(v)
                rel = "" if lb == ref else f" ({(m / base - 1) * 100:+.1f}%)"
                cells.append(fmt.format(m) + rel + " [" + fmt.format(min(v)) + "-" + fmt.format(max(v)) + "]")
            print(f"| {c} | " + " | ".join(cells) + " |")
print("\nServer / client CPU utilization (% of their 6 CPUs, median of rounds):\n")
print("| workload | clients | " + " | ".join(labels) + " |")
print("|---|---:|" + "---:|" * len(labels))
for w in workloads:
    for c in clients:
        print(f"| {w} | {c} | " + " | ".join(
            "{:.0f} / {:.0f}".format(statistics.median(d[(w, c, lb)]["srv"]), statistics.median(d[(w, c, lb)]["cli"])) for lb in labels) + " |")
print(f"\nMax foreign CPU in any cell: {max(float(r['foreign_pct'] or 0) for r in rows):.1f}%; cells needing retries: {sum(int(r['attempts']) > 1 for r in rows)}")
EOF
cat "$OUT/summary.md"
