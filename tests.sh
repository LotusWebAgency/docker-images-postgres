#!/usr/bin/env bash
# Behavior tests for an already-built image; CI runs them before Trivy and publish.
#
#   IMAGE=<ref> ./tests.sh                full list (amd64)
#   IMAGE=<ref> TESTS=smoke ./tests.sh    reduced list for the arm64 QEMU run: contract, init,
#                                         pgvector and pg_trgm, the read-only run
#   OFFICIAL_IMAGE=<ref>                  official image whose data directory the new image must
#                                         start on (default postgres:19)
#   UARCH=baseline|v3                     the build's microarchitecture level (default baseline):
#                                         v3 images must carry the x86-64-v3 gate on amd64
#   PGO=auto|on|off                       the build's PGO setting (default auto: the image must
#                                         say on for amd64 and off for arm64)
#
# Needs docker and jq on the host. Containers run with --network none unless a test needs a non-loopback address (password checks:
# the loopback is trust in pg_hba.conf, as in the official image). Clients run inside the container.
# Containers and volumes carry a label and are removed on exit.
# SQL with $$ quoting and jq-style literals are single-quoted on purpose.
# shellcheck disable=SC2016
set -euo pipefail
cd "$(dirname "$0")"

IMAGE="${IMAGE:?set IMAGE to the image under test}"
OFFICIAL_IMAGE="${OFFICIAL_IMAGE:-postgres:19}"
TESTS="${TESTS:-all}"
case "$TESTS" in all | smoke) ;; *) echo "TESTS must be all or smoke" >&2; exit 2 ;; esac
UARCH="${UARCH:-baseline}"
case "$UARCH" in baseline | v3) ;; *) echo "UARCH must be baseline or v3" >&2; exit 2 ;; esac
PGO="${PGO:-auto}"
case "$PGO" in auto | on | off) ;; *) echo "PGO must be auto, on or off" >&2; exit 2 ;; esac
# The versions the image must report are the Dockerfile's pins.
PSP_VERSION="$(sed -n 's/^ARG PSP_VERSION=//p' Dockerfile)"
for pin in PGVECTOR PG_CRON PG_TDE PG_STAT_MONITOR PGAUDIT PG_REPACK WAL2JSON; do
    v="$(sed -n "s/^ARG ${pin}_VERSION=//p" Dockerfile)"
    [ -n "$v" ] || { echo "${pin}_VERSION missing in the Dockerfile" >&2; exit 2; }
    printf -v "${pin}_VERSION" %s "$v"
done
[ -n "$PSP_VERSION" ] || { echo "PSP_VERSION missing in the Dockerfile" >&2; exit 2; }
LABEL="lwa-postgres-tests=$$"
PW=s3cret-pw
WAIT="${WAIT:-180}"
pass=0
fail=0

ok() { pass=$((pass + 1)); echo "ok   - $1"; }
not_ok() { fail=$((fail + 1)); echo "FAIL - $1" >&2; }
check() {
    local name="$1"; shift
    if "$@" >/dev/null 2>&1; then ok "$name"; else not_ok "$name"; fi
}
# expect <name> <want> <command...>: the command's stdout must equal <want>.
expect() {
    local name="$1" want="$2" got; shift 2
    got="$("$@" 2>/dev/null)" || true
    if [ "$got" = "$want" ]; then ok "$name"; else not_ok "$name"; echo "  want: $want" >&2; echo "  got:  ${got:0:300}" >&2; fi
}
finish() {
    echo "$pass passed, $fail failed"
    [ "$fail" -eq 0 ]
}
cleanup() {
    local ids
    ids="$(docker ps -aq --filter "label=$LABEL")"
    # shellcheck disable=SC2086
    [ -z "$ids" ] || docker rm -f -v $ids >/dev/null 2>&1 || true
    ids="$(docker volume ls -q --filter "label=$LABEL")"
    # shellcheck disable=SC2086
    [ -z "$ids" ] || docker volume rm $ids >/dev/null 2>&1 || true
    [ -z "${fixture:-}" ] || rm -rf "$fixture"
}
trap cleanup EXIT

# Unique names; $$ separates parallel runs. The name is generated in a subshell, so no counter.
cname() { echo "lwa-pg-$$-$(cut -c1-8 /proc/sys/kernel/random/uuid)"; }
volume() {
    local v; v="$(cname)"
    docker volume create --label "$LABEL" "$v" >/dev/null
    echo "$v"
}
# start <name> [docker run args...] -- [postgres args...]: runs the image detached, on no network
# unless NET says otherwise.
start() {
    local name="$1"; shift
    local -a dargs=()
    while [ "$#" -gt 0 ] && [ "$1" != -- ]; do dargs+=("$1"); shift; done
    [ "$#" -eq 0 ] || shift
    docker run -d --name "$name" --label "$LABEL" --label claude.adhoc=1 --network "${NET:-none}" "${dargs[@]}" "$IMAGE" "$@" >/dev/null
}
ready() { docker exec "$1" pg_isready -h 127.0.0.1 -q; }
wait_ready() {
    local name="$1"
    for _ in $(seq 1 "$WAIT"); do
        ready "$name" 2>/dev/null && return 0
        [ "$(docker inspect -f '{{.State.Running}}' "$name")" = true ] || break
        sleep 1
    done
    echo "  $name did not become ready; last log lines:" >&2
    docker logs "$name" 2>&1 | tail -n 15 >&2 || true
    return 1
}
# sql <container> <query> [psql args]: tuples only, over the unix socket (local trust).
sql() {
    local c="$1" q="$2"; shift 2
    docker exec "$c" psql -XtAq -v ON_ERROR_STOP=1 -U postgres "$@" -c "$q"
}
# addr <container>: the container's own address on its bridge network, where pg_hba.conf asks for
# the password (the loopback is trust).
addr() { docker exec "$1" hostname -i | awk '{print $1}'; }
# pw_check <container> <user> <db> <password> <label>: the password works from the container's
# own address, and a wrong one is refused (so the check cannot pass on trust).
pw_check() {
    local c="$1" u="$2" d="$3" p="$4" what="$5" a
    a="$(addr "$c")"
    expect "$what: the password works from the container's own address" "1" \
        docker exec -e PGPASSWORD="$p" "$c" psql -XtAq -h "$a" -U "$u" -d "$d" -c 'select 1'
    check "$what: a wrong password from that address is refused" bash -c \
        "! docker exec -e PGPASSWORD='${p}-wrong' '$c' psql -XtAq -h '$a' -U '$u' -d '$d' -c 'select 1'"
}
# restart <container>: docker restart, then wait until the server answers on TCP again.
restart() {
    docker restart -t 30 "$1" >/dev/null && wait_ready "$1"
}

# gate_check: on amd64, a v3 image links the ISA gate into its executables (never into shared
# objects) and a baseline one does not. A v3 image that runs here passed its own gate; the refusal
# on an older CPU is kit/uarch.sh's job (CI runs it).
gate_check() {
    local arch gate='requires an x86-64-v3 CPU' bad what="do not carry"
    arch="$(docker image inspect "$IMAGE" -f '{{.Architecture}}')"
    if [ "$arch" != amd64 ]; then ok "gate: not applicable on $arch"; return; fi
    [ "$UARCH" = v3 ] && what=carry
    # Every ELF file in the PG bindir (scripts are skipped); lists those that break the rule.
    bad="$(docker run --rm --network none --label "$LABEL" --entrypoint sh "$IMAGE" -c '
        gate="$1"; uarch="$2"; n=0
        for f in /usr/lib/postgresql/19/bin/*; do
            [ -f "$f" ] || continue
            [ "$(head -c 4 "$f" | od -An -c | tr -d " ")" = "177ELF" ] || continue
            n=$((n + 1))
            c="$(grep -c "$gate" "$f")" || c=0
            if [ "$uarch" = v3 ]; then [ "$c" -ge 1 ] || echo "${f##*/}"; else [ "$c" -eq 0 ] || echo "${f##*/}"; fi
        done
        [ "$n" -ge 40 ] || echo "only $n ELF executables"' sh "$gate" "$UARCH" | paste -sd' ')"
    expect "gate: every ELF executable in bin/ (${UARCH}) $what the v3 gate" "" echo "$bad"
    expect "gate: no shared object carries the v3 gate" "0" \
        docker run --rm --network none --label "$LABEL" --entrypoint sh "$IMAGE" -c "grep -l '$gate' /usr/lib/postgresql/19/lib/*.so* | wc -l"
}

# sbom_check: the CycloneDX file the SBOM attestation reads names every pin of the Dockerfile.
sbom_check() {
    local got want
    got="$(docker run --rm --network none --label "$LABEL" --entrypoint cat "$IMAGE" /usr/share/sbom/postgres.cdx.json |
        jq -r '.components[] | "\(.name) \(.version)"' | sort)"
    want="$(printf '%s\n' "postgresql ${PSP_VERSION%.*}" "percona-server-postgresql $PSP_VERSION" "pgvector $PGVECTOR_VERSION" \
        "pg_cron $PG_CRON_VERSION" "pg_tde $PG_TDE_VERSION" "libkmip $(sed -n 's/^ARG LIBKMIP_COMMIT=//p' Dockerfile)" \
        "pg_stat_monitor $PG_STAT_MONITOR_VERSION" "pgaudit $PGAUDIT_VERSION" "pg_repack $PG_REPACK_VERSION" \
        "wal2json $WAL2JSON_VERSION" | sort)"
    [ "$got" = "$want" ]
}

# readme_block <first line>: the README's shell block that starts with that line, so the documented
# commands are the tested ones. Lines in a list item are indented by two spaces.
readme_block() {
    awk -v first="$1" '{ sub(/^  /, "") } $0 == first { p = 1 } p && /^```/ { exit } p' README.md
}

# ---- image contract: metadata, files and users, no server ----
contract() {
    local sh=(docker run --rm --network none --label "$LABEL" --entrypoint sh "$IMAGE" -c)
    expect "metadata: PGDATA is the official versioned directory" /var/lib/postgresql/19/docker "${sh[@]}" 'echo "$PGDATA"'
    expect "metadata: VOLUME /var/lib/postgresql, SIGINT stop signal, port 5432, entrypoint and cmd" \
        '{"/var/lib/postgresql":{}} SIGINT {"5432/tcp":{}} [docker-entrypoint.sh] [postgres]' \
        docker image inspect "$IMAGE" -f '{{json .Config.Volumes}} {{.Config.StopSignal}} {{json .Config.ExposedPorts}} {{.Config.Entrypoint}} {{.Config.Cmd}}'
    expect "user: the image starts as root, as the official one does (the entrypoint drops to postgres)" "0" \
        docker run --rm --network none --label "$LABEL" --entrypoint id "$IMAGE" -u
    expect "metadata: vendor label" "Lotus Web Agency" docker image inspect "$IMAGE" -f '{{index .Config.Labels "org.opencontainers.image.vendor"}}'
    expect "metadata: kit-ref label equals kit/KIT_REF" "$(cat kit/KIT_REF)" docker image inspect "$IMAGE" -f '{{index .Config.Labels "com.lotuswebagency.kit-ref"}}'
    expect "metadata: uarch label equals UARCH" "$UARCH" docker image inspect "$IMAGE" -f '{{index .Config.Labels "com.lotuswebagency.uarch"}}'
    # PGO=auto (the default): the server is profile-guided on amd64 and a plain build on arm64.
    local want="$PGO"
    if [ "$PGO" = auto ]; then
        want=off
        [ "$(docker image inspect "$IMAGE" -f '{{.Architecture}}')" = amd64 ] && want=on
    fi
    expect "metadata: pgo label matches the build ($want)" "$want" docker image inspect "$IMAGE" -f '{{index .Config.Labels "com.lotuswebagency.pgo"}}'
    # The label only repeats the build argument. build/server.sh records how many backend objects gcc
    # found a profile for, which is zero or no record at all when the profile was not used.
    if [ "$want" = on ]; then
        expect "pgo: more than 700 backend objects were compiled with the training profile" "ok" \
            "${sh[@]}" 'read -r used total < /usr/share/postgresql/19/pgo-profile && [ "$used" -gt 700 ] && [ "$used" -le "$total" ] && echo ok'
    else
        expect "pgo: no profile record in a build without PGO" "absent" \
            "${sh[@]}" 'test -e /usr/share/postgresql/19/pgo-profile && echo present || echo absent'
    fi
    expect "build: pg_config reports no profile flags (extensions must not inherit them)" "clean" \
        "${sh[@]}" 'flags="$(pg_config --cflags --cppflags --ldflags --ldflags_ex --ldflags_sl --configure)" || exit 1; case "$flags" in *fprofile*) echo "$flags" ;; *) echo clean ;; esac'
    check "sbom: every source-built component is listed with its pinned version" sbom_check
    expect "user: postgres is 999:999 with the official home and /bin/bash" "999:999:/var/lib/postgresql:/bin/bash" \
        "${sh[@]}" 'echo "$(id -u postgres):$(id -g postgres):$(getent passwd postgres | cut -d: -f6):$(getent passwd postgres | cut -d: -f7)"'
    expect "dirs: /var/lib/postgresql 1777 and /run/postgresql 3777 (postgres-owned), initdb.d present" \
        "1777 postgres /var/lib/postgresql|3777 postgres /run/postgresql|755 root /docker-entrypoint-initdb.d" \
        "${sh[@]}" 'for d in /var/lib/postgresql /run/postgresql /docker-entrypoint-initdb.d; do printf "%s %s %s|" "$(stat -c %a "$d")" "$(stat -c %U "$d")" "$d"; done | sed "s/|\$//"'
    expect "files: upstream license texts and this repository's own ship in the image" "ok" \
        "${sh[@]}" 'for d in postgresql pgvector pg_cron pg_tde pg_stat_monitor pgaudit pg_repack wal2json docker-postgres; do [ -n "$(ls /usr/share/licenses/$d)" ] || exit 1; done; grep -q "Vasilii Dementev" /usr/share/licenses/lotuswebagency-postgres/LICENSE && echo ok'
    expect "files: no setuid or setgid file anywhere" "" "${sh[@]}" 'find / -xdev -type f -perm /6000'
    expect "files: busybox network and login applets are gone" "" \
        "${sh[@]}" 'for a in nc wget telnet login passwd mount; do command -v $a; done; true'
    expect "files: the official paths exist (versioned bin dir, sample config, forked entrypoints)" "ok" \
        "${sh[@]}" 'test -x /usr/lib/postgresql/19/bin/pg_upgrade && grep -qF "listen_addresses = '"'*'"'" /usr/share/postgresql/postgresql.conf.sample && test -x /usr/local/bin/docker-entrypoint.sh && test -x /usr/local/bin/docker-ensure-initdb.sh && test -L /usr/local/bin/docker-enforce-initdb.sh && echo ok'
    expect "binaries: the server and the client tools resolve on PATH" "" \
        "${sh[@]}" 'for b in postgres initdb pg_ctl psql pg_dump pg_dumpall pg_restore pg_basebackup pg_upgrade pg_isready pg_controldata createdb vacuumdb reindexdb pgbench gosu bash; do command -v $b >/dev/null || echo "missing $b"; done'
    expect "binaries: postgres --version runs as root and reports major 19" "19" \
        bash -c "docker run --rm --network none --label '$LABEL' --entrypoint postgres '$IMAGE' --version | awk '{print \$3}' | cut -d. -f1"
    expect "binaries: postgres --version is Percona Server for PostgreSQL $PSP_VERSION" "postgres (PostgreSQL) ${PSP_VERSION%.*} - Percona Server for PostgreSQL $PSP_VERSION" \
        docker run --rm --network none --label "$LABEL" --entrypoint postgres "$IMAGE" --version
    local flag
    for flag in --with-icu --with-ssl=openssl --with-lz4 --with-zstd --with-libxml --with-libxslt --with-uuid=e2fs --with-ldap --with-readline --with-gssapi --with-pam --with-liburing --with-libcurl --with-libnuma --with-system-tzdata=/usr/share/zoneinfo --disable-rpath; do
        check "build: pg_config --configure has $flag" bash -c "docker run --rm --network none --label '$LABEL' --entrypoint pg_config '$IMAGE' --configure | grep -qE -e \"'?$flag'? \" -e \"'?$flag'?\$\""
    done
    expect "build: the install tree is the official layout (sharedir, bindir)" "/usr/share/postgresql/19 /usr/lib/postgresql/19/bin" \
        bash -c "docker run --rm --network none --label '$LABEL' --entrypoint pg_config '$IMAGE' --sharedir --bindir | paste -sd' '"
    # No RPATH/RUNPATH check here: the runtime image has no readelf. kit/elf-audit.sh, a CI step on
    # every build, fails on any RPATH or RUNPATH.
    gate_check
    expect "files: /usr/bin/psql is a working link to the PG bindir (client tools as in the Wolfi package)" \
        "psql (PostgreSQL) ${PSP_VERSION%.*} - Percona Server for PostgreSQL $PSP_VERSION /usr/lib/postgresql/19/bin/psql" \
        "${sh[@]}" 'echo "$(/usr/bin/psql --version) $(readlink /usr/bin/psql)"'
    expect "env: LANG is en_US.utf8 and the locale exists" "en_US.utf8" \
        "${sh[@]}" 'locale -a | grep -qx en_US.utf8 && echo "$LANG"'
    expect "env: PG_VERSION is the PostgreSQL release of the server, as in the official image" "${PSP_VERSION%.*}" \
        "${sh[@]}" 'echo "$PG_VERSION"'
    expect "env: PGHOST is not set (the compiled-in socket directory is the official one)" "" "${sh[@]}" 'echo "$PGHOST"'
    expect "build: no time zone data in the install tree (system tzdata)" "absent" \
        "${sh[@]}" 'test -e /usr/share/postgresql/19/timezone && echo present || echo absent'
}

# ---- initialization: password, TCP auth, custom user/db, initdb args, locale, persistence ----
t_init() {
    local c v; c="$(cname)"; v="$(volume)"
    # The default bridge, not --network none: the loopback is trust in pg_hba.conf (as in the
    # official image), so password checks need a connection from the container's own address.
    NET=bridge start "$c" -e POSTGRES_PASSWORD="$PW" -e POSTGRES_USER=app -e POSTGRES_DB=appdb \
        -e POSTGRES_INITDB_ARGS=--no-data-checksums -v "$v":/var/lib/postgresql --
    if ! wait_ready "$c"; then not_ok "init: server starts on an empty volume"; return; fi
    ok "init: server starts on an empty volume"
    expect "init: POSTGRES_USER and POSTGRES_DB create the role and database" "app|appdb" \
        sql "$c" "select current_user || '|' || current_database()" -U app -d appdb
    pw_check "$c" app appdb "$PW" init
    expect "init: the password is stored as SCRAM-SHA-256" "t" sql "$c" "select rolpassword like 'SCRAM-SHA-256\$%' from pg_authid where rolname = 'app'" -U app -d appdb
    expect "init: listen_addresses is * (from the sample config)" "*" sql "$c" 'show listen_addresses' -U app -d appdb
    expect "init: the socket directory is /var/run/postgresql" "/var/run/postgresql" sql "$c" 'show unix_socket_directories' -U app -d appdb
    expect "init: POSTGRES_INITDB_ARGS reach initdb (checksums off)" "off" sql "$c" 'show data_checksums' -U app -d appdb
    expect "init: the server identifies as Percona Server for PostgreSQL $PSP_VERSION" "PostgreSQL ${PSP_VERSION%.*} - Percona Server for PostgreSQL $PSP_VERSION" \
        sql "$c" "select substring(version() from '^(.*) on ')" -U app -d appdb
    expect "init: server major version 19, UTF8 encoding" "19|UTF8" \
        sql "$c" "select current_setting('server_version_num')::int / 10000 || '|' || current_setting('server_encoding')" -U app -d appdb
    expect "locale: the database uses en_US.utf8" "en_US.utf8" sql "$c" "select datcollate from pg_database where datname = 'appdb'" -U app -d appdb
    expect "locale: the libc collations were imported into pg_collation" "t" sql "$c" "select count(*) > 0 from pg_collation where collname = 'en_US.utf8'" -U app -d appdb
    expect "locale: COLLATE \"en_US.utf8\" sorts" "a,B,c" \
        sql "$c" "select string_agg(x, ',' order by x collate \"en_US.utf8\") from (values ('B'),('a'),('c')) v(x)" -U app -d appdb
    expect "tz: a named zone resolves from the system tzdata (Bangkok is UTC+7)" "07:00:00" \
        sql "$c" "select (now() at time zone 'Asia/Bangkok') - (now() at time zone 'UTC')" -U app -d appdb
    expect "tz: pg_timezone_names lists the zone database and timezone_abbreviations is Default" "true|Default" \
        sql "$c" "select (select count(*) > 400 from pg_timezone_names) || '|' || current_setting('timezone_abbreviations')" -U app -d appdb
    expect "ownership: PGDATA belongs to UID 999, mode 700" "999 700" docker exec "$c" stat -c '%u %a' /var/lib/postgresql/19/docker
    expect "ownership: every file in PGDATA belongs to UID 999" "" docker exec "$c" find /var/lib/postgresql/19/docker '!' -user 999
    expect "ownership: the server runs as UID 999 (PID 1)" "999" docker exec "$c" stat -c %u /proc/1
    check "init: the init server finished before the real one started" bash -c "docker logs '$c' 2>&1 | grep -q 'PostgreSQL init process complete; ready for start up.'"
    sql "$c" 'create table keep (v int); insert into keep values (42)' -U app -d appdb >/dev/null
    check "stop: docker stop (SIGINT) shuts the server down and exits 0" bash -c "docker stop -t 30 '$c' >/dev/null && [ \"\$(docker inspect -f '{{.State.ExitCode}}' '$c')\" = 0 ]"
    check "stop: the log shows a clean shutdown" bash -c "docker logs '$c' 2>&1 | grep -q 'database system is shut down'"
    if [ "$TESTS" = smoke ]; then return; fi
    docker start "$c" >/dev/null
    wait_ready "$c" || true
    expect "restart: data survives a container restart" "42" sql "$c" 'select v from keep' -U app -d appdb
    check "restart: the second start skips initialization" bash -c "docker logs '$c' 2>&1 | grep -q 'Skipping initialization'"
    docker rm -f "$c" >/dev/null
    local c2; c2="$(cname)"
    NET=bridge start "$c2" -v "$v":/var/lib/postgresql --
    wait_ready "$c2" || true
    pw_check "$c2" app appdb "$PW" "restart (recreated container)"
    expect "restart: data survives a recreated container on the same volume" "42" \
        docker exec -e PGPASSWORD="$PW" "$c2" psql -XtAq -h "$(addr "$c2")" -U app -d appdb -c 'select v from keep'
}

t_secrets() {
    fixture="${fixture:-$(mktemp -d)}"
    mkdir -p "$fixture/secrets"
    chmod 755 "$fixture" "$fixture/secrets"
    printf '%s' "$PW-from-file" > "$fixture/secrets/pw"
    printf 'fileuser' > "$fixture/secrets/user"
    printf 'filedb' > "$fixture/secrets/db"
    chmod 644 "$fixture"/secrets/*
    local c; c="$(cname)"
    NET=bridge start "$c" -e POSTGRES_PASSWORD_FILE=/s/pw -e POSTGRES_USER_FILE=/s/user -e POSTGRES_DB_FILE=/s/db \
        -v "$fixture/secrets":/s:ro --
    if ! wait_ready "$c"; then not_ok "secrets: server starts with *_FILE variables"; return; fi
    ok "secrets: server starts with *_FILE variables"
    expect "secrets: user, database and password come from the files" "fileuser|filedb" \
        docker exec -e PGPASSWORD="$PW-from-file" "$c" psql -XtAq -h "$(addr "$c")" -U fileuser -d filedb -c "select current_user || '|' || current_database()"
    pw_check "$c" fileuser filedb "$PW-from-file" secrets
    check "secrets: VAR and VAR_FILE together are refused" bash -c \
        "docker run --rm --network none --label '$LABEL' -e POSTGRES_PASSWORD=a -e POSTGRES_PASSWORD_FILE=/s/pw -v '$fixture/secrets':/s:ro '$IMAGE' 2>&1 | grep -q 'are exclusive'"
    expect "env: no password and no POSTGRES_HOST_AUTH_METHOD=trust is an error (exit 1)" "1" \
        bash -c "docker run --rm --network none --label '$LABEL' '$IMAGE' >/dev/null 2>&1; echo \$?"
}

t_initdb_d() {
    fixture="${fixture:-$(mktemp -d)}"
    local d="$fixture/initdb.d"
    mkdir -p "$d"
    chmod 755 "$fixture"
    echo "create table seen (step text); insert into seen values ('sql');" > "$d/10-plain.sql"
    cat > "$d/20-exec.sh" <<'EOS'
#!/bin/sh
psql -v ON_ERROR_STOP=1 -U postgres -c "insert into seen values ('exec')"
EOS
    cat > "$d/30-sourced.sh" <<'EOS'
psql -v ON_ERROR_STOP=1 -U postgres -c "insert into seen values ('sourced')"
EOS
    echo "insert into seen values ('ignored');" > "$d/90-ignored.txt"
    # The compressed scripts are made inside the image, which carries gzip, xz and zstd.
    docker run --rm -i --network none --label "$LABEL" --user "$(id -u):$(id -g)" -v "$d":/w -w /w --entrypoint sh "$IMAGE" -s <<'EOS'
echo "insert into seen values ('gz');" | gzip -c > 40-gz.sql.gz
echo "insert into seen values ('xz');" | xz -c > 50-xz.sql.xz
echo "insert into seen values ('zst');" | zstd -q -c > 60-zst.sql.zst
EOS
    chmod 755 "$d/20-exec.sh"
    chmod 644 "$d/10-plain.sql" "$d/30-sourced.sh" "$d/90-ignored.txt" "$d"/*.gz "$d"/*.xz "$d"/*.zst
    local c; c="$(cname)"
    start "$c" -e POSTGRES_PASSWORD="$PW" -v "$d":/docker-entrypoint-initdb.d:ro --
    if ! wait_ready "$c"; then not_ok "initdb.d: server starts after the scripts ran"; return; fi
    ok "initdb.d: server starts after the scripts ran"
    expect "initdb.d: .sql, executable .sh, sourced .sh, .sql.gz, .sql.xz and .sql.zst run in name order" "sql exec sourced gz xz zst" \
        sql "$c" "select string_agg(step, ' ' order by ctid) from seen"
    check "initdb.d: an unknown extension is ignored" bash -c "docker logs '$c' 2>&1 | grep -q 'ignoring /docker-entrypoint-initdb.d/90-ignored.txt'"

    # A script that fails leaves a half-initialized data directory, which the next start accepts
    # (upstream behavior, see the README): what a restart policy would do, then the documented fix.
    local f="$fixture/failing.d" v b
    mkdir -p "$f"
    echo "create table seen (step text); insert into seen values ('before');" > "$f/10-before.sql"
    echo "select this is not sql;" > "$f/20-bad.sql"
    echo "insert into seen values ('after');" > "$f/30-after.sql"
    chmod 755 "$f"
    chmod 644 "$f"/*
    v="$(volume)"; b="$(cname)"
    check "initdb.d: a failing script stops initialization (non-zero exit)" bash -c \
        "rc=0; timeout -k 10 120 docker run --name '$b' --label '$LABEL' --label claude.adhoc=1 --network none -e POSTGRES_PASSWORD=x -v '$v':/var/lib/postgresql -v '$f':/docker-entrypoint-initdb.d:ro '$IMAGE' >/dev/null 2>&1 || rc=\$?; [ \$rc != 0 ] && [ \$rc != 124 ] && [ \$rc != 137 ]"
    docker start "$b" >/dev/null
    if ! wait_ready "$b"; then not_ok "initdb.d: the next start accepts the half-initialized data directory"; return; fi
    ok "initdb.d: the next start accepts the half-initialized data directory"
    check "initdb.d: that start skips initialization" bash -c "docker logs '$b' 2>&1 | grep -q 'Skipping initialization'"
    expect "initdb.d: the scripts after the failing one never ran" "before" sql "$b" "select string_agg(step, ' ') from seen"
    docker rm -f "$b" >/dev/null
    docker volume rm "$v" >/dev/null
    rm "$f/20-bad.sql"
    v="$(volume)"; b="$(cname)"
    start "$b" -e POSTGRES_PASSWORD=x -v "$v":/var/lib/postgresql -v "$f":/docker-entrypoint-initdb.d:ro --
    if ! wait_ready "$b"; then not_ok "initdb.d: a wiped volume and fixed scripts initialize"; return; fi
    expect "initdb.d: a wiped volume and fixed scripts run every step" "before after" sql "$b" "select string_agg(step, ' ' order by ctid) from seen"
}

# ---- data directories the image must not start on top of, or next to ----
# refused <label> <volume> <mount point> <path named in the error>
refused() {
    local what="$1" v="$2" mnt="$3" path="$4" out rc=0
    out="$(timeout -k 10 120 docker run --rm --network none --label "$LABEL" -e POSTGRES_PASSWORD="$PW" -v "$v":"$mnt" "$IMAGE" 2>&1)" || rc=$?
    if [ "$rc" = 1 ] && grep -qF 'appears to be PostgreSQL data in' <<<"$out" && grep -qF "$path" <<<"$out"; then
        ok "$what"
    else
        not_ok "$what"; echo "  exit $rc: ${out:0:300}" >&2
    fi
}
# seed <volume> <directory below the volume> <major>: a PG_VERSION file, which is what the
# entrypoint looks for.
seed() {
    docker run --rm --network none --label "$LABEL" -v "$1":/w --entrypoint sh "$IMAGE" -c "mkdir -p '/w/$2' && echo '$3' > '/w/$2/PG_VERSION'"
}
t_old_layouts() {
    local v
    v="$(volume)"; seed "$v" . 17
    refused "old layout: a 17 volume mounted at /var/lib/postgresql/data is refused" "$v" /var/lib/postgresql/data /var/lib/postgresql/data
    refused "old layout: a 17 volume mounted at /var/lib/postgresql is refused" "$v" /var/lib/postgresql /var/lib/postgresql
    v="$(volume)"
    refused "old layout: an empty volume at /var/lib/postgresql/data is refused" "$v" /var/lib/postgresql/data '/var/lib/postgresql/data (unused mount/volume)'
    v="$(volume)"; seed "$v" 18/docker 18
    refused "older major: a volume holding 18/docker is refused" "$v" /var/lib/postgresql /var/lib/postgresql/18/docker
    expect "older major: no database was initialized next to it" "/w/18/docker/PG_VERSION" \
        docker run --rm --network none --label "$LABEL" -v "$v":/w --entrypoint sh "$IMAGE" -c 'find /w -name PG_VERSION'
}

t_ensure_initdb() {
    local v; v="$(volume)"
    check "ensure-initdb: initializes an empty data directory and exits 0" \
        docker run --rm --network none --label "$LABEL" -e POSTGRES_PASSWORD="$PW" -v "$v":/var/lib/postgresql --entrypoint docker-ensure-initdb.sh "$IMAGE"
    check "ensure-initdb: is a no-op on an initialized data directory" \
        docker run --rm --network none --label "$LABEL" -e POSTGRES_PASSWORD="$PW" -v "$v":/var/lib/postgresql --entrypoint docker-ensure-initdb.sh "$IMAGE"
    check "enforce-initdb: fails on an initialized data directory" \
        bash -c "! docker run --rm --network none --label '$LABEL' -e POSTGRES_PASSWORD='$PW' -v '$v':/var/lib/postgresql --entrypoint docker-enforce-initdb.sh '$IMAGE'"
}

# ---- initialization options: custom socket directory, trust, WAL directory, C.UTF-8 ----
t_options() {
    local c v addr
    # A PGHOST from a shared env_file (the database host of the application) must not reach the
    # init-time psql: the entrypoint clears it, as upstream does, and uses the socket.
    c="$(cname)"
    start "$c" -e POSTGRES_PASSWORD="$PW" -e PGHOST=db -e POSTGRES_DB=appdb --
    if wait_ready "$c"; then
        ok "PGHOST: a fresh volume initializes with PGHOST=db in the environment"
        expect "PGHOST: POSTGRES_DB was created" "appdb" sql "$c" 'select datname from pg_database where datname = '"'appdb'" -h /var/run/postgresql
        expect "PGHOST: the compiled-in socket directory is /var/run/postgresql" "/var/run/postgresql" sql "$c" 'show unix_socket_directories' -h /var/run/postgresql
        check "PGHOST: the socket file is in /var/run/postgresql" docker exec "$c" test -S /var/run/postgresql/.s.PGSQL.5432
    else
        not_ok "PGHOST: a fresh volume initializes with PGHOST=db in the environment"
    fi

    c="$(cname)"
    NET=bridge start "$c" -e POSTGRES_HOST_AUTH_METHOD=trust --
    if wait_ready "$c"; then
        ok "trust: POSTGRES_HOST_AUTH_METHOD=trust starts without a password"
        addr="$(docker exec "$c" hostname -i | awk '{print $1}')"
        expect "trust: a connection from the container's own address needs no password" "1" \
            docker exec "$c" psql -XtAq -h "$addr" -U postgres -c 'select 1'
    else
        not_ok "trust: POSTGRES_HOST_AUTH_METHOD=trust starts without a password"
    fi

    c="$(cname)"; v="$(volume)"
    start "$c" -e POSTGRES_PASSWORD="$PW" -e POSTGRES_INITDB_WALDIR=/var/lib/postgresql/wal -v "$v":/var/lib/postgresql --
    if wait_ready "$c"; then
        ok "waldir: POSTGRES_INITDB_WALDIR starts"
        expect "waldir: pg_wal is a symlink to the directory, owned by UID 999" "/var/lib/postgresql/wal 999" \
            docker exec "$c" sh -c 'echo "$(readlink "$PGDATA/pg_wal") $(stat -c %u /var/lib/postgresql/wal)"'
    else
        not_ok "waldir: POSTGRES_INITDB_WALDIR starts"
    fi

    c="$(cname)"
    start "$c" -e POSTGRES_PASSWORD="$PW" -e POSTGRES_INITDB_ARGS=--locale=C.UTF-8 --
    if wait_ready "$c"; then
        ok "locale: initdb --locale=C.UTF-8 starts"
        expect "locale: the database uses C.UTF-8" "C.UTF-8" sql "$c" "select datcollate from pg_database where datname = 'postgres'"
    else
        not_ok "locale: initdb --locale=C.UTF-8 starts"
    fi

    c="$(cname)"
    start "$c" -e POSTGRES_PASSWORD="$PW" -e 'POSTGRES_INITDB_ARGS=--locale-provider=builtin --locale=C.UTF-8' --
    if wait_ready "$c"; then
        ok "locale: the builtin C.UTF-8 provider starts"
        expect "locale: every database uses the builtin provider, whose version does not follow glibc" "b C.UTF-8 1" \
            sql "$c" "select distinct datlocprovider::text || ' ' || datlocale || ' ' || pg_database_collation_actual_version(oid) from pg_database"
    else
        not_ok "locale: the builtin C.UTF-8 provider starts"
    fi
}

# ---- build options the official image also has: GSSAPI and PAM in pg_hba.conf, io_uring ----
t_features() {
    local c; c="$(cname)"
    start "$c" -e POSTGRES_PASSWORD="$PW" --
    if wait_ready "$c"; then
        ok "features: server starts"
        # The view parses the file as it is now; a method the build lacks is an error row
        # ("... is not supported on this platform"), and the server would refuse to load the file.
        docker exec "$c" sh -c 'printf "%s\n" "host all all 192.0.2.0/24 gss include_realm=0 krb_realm=EXAMPLE.COM" "hostgssenc all all 198.51.100.0/24 gss" "host all all 203.0.113.0/24 pam pamservice=postgresql" >> "$PGDATA/pg_hba.conf"'
        expect "features: pg_hba.conf lines with the gss and pam methods parse without error" "gss gss pam|0" \
            sql "$c" "select (select string_agg(auth_method, ' ' order by line_number) from pg_hba_file_rules where auth_method in ('gss', 'pam')) || '|' || (select count(*) from pg_hba_file_rules where error is not null)"
        check "features: pg_reload_conf() accepts the reload" sql "$c" 'select pg_reload_conf()'
    else
        not_ok "features: server starts"
    fi

    # io_uring needs the host kernel and a seccomp profile that allows it (Docker's default blocks
    # it), and QEMU has no io_uring syscalls: only a native image on a host that allows it.
    local arch host sysctl
    arch="$(docker image inspect "$IMAGE" -f '{{.Architecture}}')"
    host="$(docker version -f '{{.Server.Arch}}')"
    sysctl="$(docker run --rm --network none --label "$LABEL" --entrypoint cat "$IMAGE" /proc/sys/kernel/io_uring_disabled 2>/dev/null || echo missing)"
    # Kernels before 6.6 have no io_uring_disabled sysctl and allow io_uring.
    if [ "$arch" != "$host" ] || { [ "$sysctl" != 0 ] && [ "$sysctl" != missing ]; }; then
        echo "skip - io_uring: image $arch on a $host host, kernel.io_uring_disabled=$sysctl"
        return
    fi
    c="$(cname)"
    start "$c" --security-opt seccomp=unconfined -e POSTGRES_PASSWORD="$PW" -- postgres -c io_method=io_uring
    if wait_ready "$c"; then
        ok "io_uring: the server starts with -c io_method=io_uring"
        expect "io_uring: io_method is io_uring and queries run" "io_uring|3" \
            sql "$c" "create table uring (v int); insert into uring select generate_series(1, 3); checkpoint; select current_setting('io_method') || '|' || count(*) from uring"
    else
        not_ok "io_uring: the server starts with -c io_method=io_uring"
    fi
}

# ---- extensions: pgvector, pg_trgm, the rest of contrib ----
t_extensions() {
    local c; c="$(cname)"
    start "$c" -e POSTGRES_PASSWORD="$PW" --
    if ! wait_ready "$c"; then not_ok "extensions: server starts"; return; fi
    ok "extensions: server starts"
    expect "extensions: vector and pg_trgm are available" "pg_trgm vector" \
        sql "$c" "select string_agg(name, ' ' order by name) from pg_available_extensions where name in ('vector','pg_trgm')"
    expect "extensions: pgvector is the pinned $PGVECTOR_VERSION" "$PGVECTOR_VERSION" sql "$c" "select default_version from pg_available_extensions where name = 'vector'"
    check "extensions: CREATE EXTENSION vector and pg_trgm" sql "$c" 'create extension vector; create extension pg_trgm'
    expect "pgvector: the installed extension version is the pinned $PGVECTOR_VERSION" "$PGVECTOR_VERSION" sql "$c" "select extversion from pg_extension where extname = 'vector'"
    expect "pgvector: distance operator" "1" sql "$c" "select '[1,2,3]'::vector <-> '[1,2,4]'::vector"
    check "pgvector: an HNSW index builds" sql "$c" "create table items (id int, e vector(3)); insert into items values (1, '[9,9,9]'), (2, '[1,1,1]'); create index on items using hnsw (e vector_l2_ops)"
    expect "pgvector: the HNSW index answers a nearest-neighbor query" "2" \
        sql "$c" "begin; set local enable_seqscan = off; select id from items order by e <-> '[1,1,2]' limit 1; commit"
    expect "pg_trgm: the similarity operator" "t" sql "$c" "select 'postgres' % 'postgras'"
    if [ "$TESTS" = smoke ]; then return; fi
    # Every other extension the image ships but the ones that need a preload (t_pg_cron, t_percona).
    local ext failed=""
    for ext in $(sql "$c" "select name from pg_available_extensions where name not in ('pg_cron','pg_stat_monitor','pgaudit','pg_tde','plpgsql','vector','pg_trgm') order by 1"); do
        sql "$c" "create extension \"$ext\" cascade" >/dev/null 2>&1 || failed="$failed $ext"
    done
    expect "extensions: every other extension installs" "" echo "${failed# }"
    expect "extensions: the image ships at least 40 extensions" "t" sql "$c" "select count(*) >= 40 from pg_available_extensions"
    expect "pg_cron: CREATE EXTENSION without the preload fails (unknown cron.database_name)" "t" \
        bash -c "docker exec '$c' psql -XtAq -U postgres -c 'create extension pg_cron' 2>&1 | grep -q 'unrecognized configuration parameter \"cron.database_name\"' && echo t"
    expect "pg_cron: shared_preload_libraries is empty by default, as upstream" "" sql "$c" 'show shared_preload_libraries'
}

t_pg_cron() {
    local c; c="$(cname)"
    start "$c" -e POSTGRES_PASSWORD="$PW" -- postgres -c shared_preload_libraries=pg_cron -c cron.database_name=postgres -c cron.use_background_workers=on
    if ! wait_ready "$c"; then not_ok "pg_cron: server starts with the preload"; return; fi
    ok "pg_cron: server starts with the preload"
    expect "pg_cron: the preload is active" "pg_cron" sql "$c" 'show shared_preload_libraries'
    check "pg_cron: CREATE EXTENSION pg_cron" sql "$c" 'create extension pg_cron'
    sql "$c" 'create table ticks (at timestamptz default now())' >/dev/null
    sql "$c" "select cron.schedule('tick', '1 seconds', 'insert into ticks default values')" >/dev/null
    local rows=0
    for _ in $(seq 1 30); do
        rows="$(sql "$c" 'select count(*) from ticks')"
        [ "$rows" -ge 2 ] && break
        sleep 1
    done
    if [ "$rows" -ge 2 ]; then ok "pg_cron: a 1-second job ran at least twice"; else not_ok "pg_cron: a 1-second job ran at least twice (rows: $rows)"; fi
    expect "pg_cron: the run log records successes" "t" sql "$c" "select count(*) > 0 from cron.job_run_details where status = 'succeeded'"
}

# ---- Percona and ops extensions: one container with every preload ----
# pg_tde, pg_stat_monitor, pgaudit and pg_cron are preloaded together; pg_repack and wal2json need
# no preload (wal2json needs wal_level=logical and, from PostgreSQL 19, output_plugin_libraries).
t_percona() {
    local c; c="$(cname)"
    start "$c" -e POSTGRES_PASSWORD="$PW" -- postgres -c shared_preload_libraries=pg_cron,pg_stat_monitor,pgaudit,pg_tde \
        -c cron.database_name=postgres -c pgaudit.log=read -c wal_level=logical -c output_plugin_libraries=wal2json
    if ! wait_ready "$c"; then not_ok "percona: server starts with the four preloads"; return; fi
    ok "percona: server starts with the four preloads"
    expect "percona: the preloads are active" "pg_cron,pg_stat_monitor,pgaudit,pg_tde" sql "$c" 'show shared_preload_libraries'
    check "percona: CREATE EXTENSION pg_cron, pg_stat_monitor, pgaudit, pg_tde and pg_repack" \
        sql "$c" 'create extension pg_cron; create extension pg_stat_monitor; create extension pgaudit; create extension pg_tde; create extension pg_repack'
    # pg_cron, pg_tde and pg_stat_monitor version their SQL objects as major.minor; the last two
    # also report the full release, which must be the pin.
    expect "percona: pg_tde and pg_stat_monitor report the pinned releases" "pg_tde $PG_TDE_VERSION|$PG_STAT_MONITOR_VERSION" \
        sql "$c" "select pg_tde_version() || '|' || pg_stat_monitor_version()"
    expect "percona: extension versions are the pins" \
        "pg_cron ${PG_CRON_VERSION%.*}|pg_repack $PG_REPACK_VERSION|pg_stat_monitor ${PG_STAT_MONITOR_VERSION%.*}|pg_tde ${PG_TDE_VERSION%.*}|pgaudit $PGAUDIT_VERSION" \
        sql "$c" "select string_agg(extname || ' ' || extversion, '|' order by extname collate \"C\") from pg_extension where extname in ('pg_cron','pg_tde','pg_stat_monitor','pgaudit','pg_repack')"

    # pg_tde: a file key provider, an encrypted table, and the plaintext absent from its file.
    # An ordinary table with the same marker proves the search can find plaintext.
    check "pg_tde: a file key provider and a database key" sql "$c" "select pg_tde_add_database_key_provider_file('file-provider', '/var/lib/postgresql/tde-keyring.per'); select pg_tde_create_key_using_database_key_provider('db-key', 'file-provider'); select pg_tde_set_key_using_database_key_provider('db-key', 'file-provider')"
    check "pg_tde: an encrypted table (tde_heap) takes inserts" sql "$c" "create table secret_tde (v text) using tde_heap; insert into secret_tde select 'PLAINTEXT-MARKER-0123456789' from generate_series(1, 200); create table secret_plain (v text); insert into secret_plain select 'PLAINTEXT-MARKER-0123456789' from generate_series(1, 200); checkpoint"
    expect "pg_tde: the encrypted table reads back" "200" sql "$c" "select count(*) from secret_tde where v = 'PLAINTEXT-MARKER-0123456789'"
    expect "pg_tde: pg_tde_is_encrypted is true for the encrypted table and false for the plain one" "true|false" \
        sql "$c" "select pg_tde_is_encrypted('secret_tde') || '|' || pg_tde_is_encrypted('secret_plain')"
    local tde plain
    tde="$(sql "$c" "select pg_relation_filepath('secret_tde')")"
    plain="$(sql "$c" "select pg_relation_filepath('secret_plain')")"
    local marker=PLAINTEXT-MARKER-0123456789 dir=/var/lib/postgresql/19/docker
    check "pg_tde: the marker is in the plain table's file" docker exec "$c" grep -aq "$marker" "$dir/$plain"
    expect "pg_tde: the marker is not in the encrypted table's file" "0" bash -c "docker exec '$c' grep -ac '$marker' '$dir/$tde' || true"

    # pg_stat_monitor: a distinctive query shows up.
    sql "$c" "select 'psm-marker-' || 42" >/dev/null
    expect "pg_stat_monitor: a query shows up in the pg_stat_monitor view" "t" \
        sql "$c" "select count(*) > 0 from pg_stat_monitor where query like '%psm-marker-%' and query not like '%pg_stat_monitor%'"

    # pgaudit: pgaudit.log = read writes an AUDIT line for a SELECT.
    sql "$c" "create table audited (v int); insert into audited values (1)" >/dev/null
    sql "$c" "select v from audited" >/dev/null
    check "pgaudit: pgaudit.log=read emits an AUDIT line for a SELECT" bash -c "docker logs '$c' 2>&1 | grep -q 'AUDIT: SESSION,.*,READ,SELECT,.*select v from audited'"

    # pg_repack: the client rewrites a table with a primary key.
    sql "$c" "create table repacked (id int primary key, v text); insert into repacked select i, 'row' || i from generate_series(1, 1000) i; delete from repacked where id % 2 = 0" >/dev/null
    check "pg_repack: pg_repack -t repacks a table" docker exec "$c" pg_repack -U postgres -d postgres -t repacked
    expect "pg_repack: the table keeps its rows" "500" sql "$c" 'select count(*) from repacked'

    # wal2json: a logical slot returns JSON for an insert.
    sql "$c" "create table wj (id int primary key, v text)" >/dev/null
    check "wal2json: a logical replication slot with the wal2json plugin" sql "$c" "select pg_create_logical_replication_slot('wj_slot', 'wal2json')"
    sql "$c" "insert into wj values (1, 'one')" >/dev/null
    expect "wal2json: a logical slot returns JSON for an insert" "insert|wj|one" \
        sql "$c" "select c ->> 'kind' || '|' || (c ->> 'table') || '|' || (c -> 'columnvalues' ->> 1) from (select jsonb_array_elements(data::jsonb -> 'change') c from pg_logical_slot_get_changes('wj_slot', null, null) where data like '%\"insert\"%') x"
}

# ---- pg_tde: WAL is plaintext until pg_tde.wal_encrypt is on ----
# wal_has <container> <directory> <string>: the string is in some file of the directory.
wal_has() { docker exec "$1" grep -aqr -- "$3" "$2"; }
t_wal_encryption() {
    local c v data=/var/lib/postgresql/19/docker copy=/var/lib/postgresql/backup
    c="$(cname)"; v="$(volume)"
    start "$c" -e POSTGRES_PASSWORD="$PW" -v "$v":/var/lib/postgresql -- postgres -c shared_preload_libraries=pg_tde
    if ! wait_ready "$c"; then not_ok "wal: server starts with pg_tde"; return; fi
    sql "$c" 'create extension pg_tde' >/dev/null
    sql "$c" "select pg_tde_add_database_key_provider_file('file-provider', '/var/lib/postgresql/tde-keyring.per'); select pg_tde_create_key_using_database_key_provider('db-key', 'file-provider'); select pg_tde_set_key_using_database_key_provider('db-key', 'file-provider')" >/dev/null
    expect "wal: pg_tde.wal_encrypt is off by default" "off" sql "$c" 'show pg_tde.wal_encrypt'
    sql "$c" "create table hidden (v text) using tde_heap; insert into hidden values ('WAL-OFF-MARKER-0123456789'); checkpoint" >/dev/null
    check "wal: with wal_encrypt off, a row of an encrypted table is readable in pg_wal" wal_has "$c" "$data/pg_wal" WAL-OFF-MARKER-0123456789

    check "wal: a server key from a global provider, then wal_encrypt = on" sql "$c" "select pg_tde_add_global_key_provider_file('wal-provider', '/var/lib/postgresql/wal-keyring.per'); select pg_tde_create_key_using_global_key_provider('wal-key', 'wal-provider'); select pg_tde_set_server_key_using_global_key_provider('wal-key', 'wal-provider')"
    sql "$c" 'alter system set pg_tde.wal_encrypt = on' >/dev/null
    if ! restart "$c"; then not_ok "wal: server restarts with wal_encrypt = on"; return; fi
    expect "wal: pg_tde.wal_encrypt is on after the restart" "on" sql "$c" 'show pg_tde.wal_encrypt'
    sql "$c" "create table shown (v text); insert into hidden values ('WAL-ON-MARKER-0123456789'); insert into shown values ('WAL-ON-MARKER-0123456789'); checkpoint" >/dev/null
    check "wal: the server wrote the rows (the plain table's file has the marker)" docker exec "$c" sh -c 'grep -aq WAL-ON-MARKER-0123456789 "$PGDATA/$(psql -XtAq -U postgres -c "select pg_relation_filepath('"'shown'"')")"'
    check "wal: with wal_encrypt on, rows written since are not readable in pg_wal" bash -c \
        "docker exec '$c' sh -c 'grep -aqr WAL-ON-MARKER-0123456789 $data/pg_wal; [ \$? = 1 ]'"

    # The backup the README documents: the pg_tde directory goes into the target first, then
    # pg_tde_basebackup -E writes encrypted WAL next to it.
    check "wal: pg_tde_basebackup -E takes a backup" docker exec -u postgres "$c" sh -c \
        "mkdir -m 700 $copy && cp -a $data/pg_tde $copy/ && pg_tde_basebackup -D $copy -E"
    check "wal: the backup's WAL does not show the rows either" bash -c \
        "docker exec '$c' sh -c 'grep -aqr WAL-ON-MARKER-0123456789 $copy/pg_wal; [ \$? = 1 ]'"
    local r; r="$(cname)"
    start "$r" -e PGDATA="$copy" -v "$v":/var/lib/postgresql -- postgres -c shared_preload_libraries=pg_tde
    if ! wait_ready "$r"; then not_ok "wal: a server starts on the backup"; return; fi
    ok "wal: a server starts on the backup"
    expect "wal: the backup holds the encrypted table's rows" "2|on" \
        sql "$r" "select count(*) || '|' || current_setting('pg_tde.wal_encrypt') from hidden"
}

# ---- hardened runs ----
# What the README documents: a tmpfs on /var/run/postgresql and the data directory on a volume.
t_readonly() {
    local v c; v="$(volume)"; c="$(cname)"
    start "$c" --user 999:999 --read-only --cap-drop ALL --security-opt no-new-privileges --pids-limit 200 \
        --tmpfs /var/run/postgresql:rw,nosuid,nodev,noexec,uid=999,gid=999,mode=3777 \
        -v "$v":/var/lib/postgresql -e POSTGRES_PASSWORD="$PW" --
    if ! wait_ready "$c"; then not_ok "read-only: --user 999:999 --read-only --cap-drop ALL starts, no capability added"; return; fi
    ok "read-only: --user 999:999 --read-only --cap-drop ALL starts, no capability added"
    expect "read-only: the root filesystem is read-only" "1" bash -c "docker exec '$c' sh -c 'touch /etc/x' 2>/dev/null; echo \$?"
    expect "read-only: queries and writes work" "7" sql "$c" 'create table ro (v int); insert into ro values (7); select v from ro'
    check "read-only: a restart works" restart "$c"
    expect "read-only: the data survives the restart" "7" sql "$c" 'select v from ro'
    if [ "$TESTS" = smoke ]; then return; fi
    # Started as root, as most compose files do: the entrypoint chowns the data directory and
    # drops to postgres with gosu: CHOWN for the first start, DAC_READ_SEARCH to walk a data
    # directory it does not own, SETUID and SETGID for gosu.
    local v2 c2; v2="$(volume)"; c2="$(cname)"
    start "$c2" --read-only --cap-drop ALL --cap-add CHOWN --cap-add DAC_READ_SEARCH --cap-add SETUID --cap-add SETGID \
        --security-opt no-new-privileges --pids-limit 200 \
        --tmpfs /var/run/postgresql:rw,nosuid,nodev,noexec,uid=999,gid=999,mode=3777 \
        -v "$v2":/var/lib/postgresql -e POSTGRES_PASSWORD="$PW" --
    if ! wait_ready "$c2"; then not_ok "read-only: a root start with the four documented capabilities"; return; fi
    ok "read-only: a root start with the four documented capabilities"
    expect "read-only: the server runs as UID 999 after gosu" "999" docker exec "$c2" stat -c %u /proc/1
    check "read-only: a root restart with the four capabilities" restart "$c2"
}

# ---- the README's pg_upgrade block stops before it changes or starts anything ----
# upgrade_refused <label> <expected message> <OLD> <stop target> <old volume> <new volume>
upgrade_refused() {
    local what="$1" message="$2" old="$3" stop="$4" from="$5" to="$6" new steps out rc=0
    new="$(cname)"
    steps="$(readme_block 'docker stop -t 120 old-db &&' | sed \
        -e "s/ old-db / $stop /" -e "s/-e OLD=18 /--label $LABEL -e OLD=$old /" -e "s/-v pgdata:/-v $from:/" \
        -e "s/volume create pg19_new /volume create $to /" -e "s/-v pg19_new:/-v $to:/g" \
        -e "s|postgres:19 bash |$OFFICIAL_IMAGE bash |" \
        -e "s|--name db |--name $new --label $LABEL |" -e "s|lotuswebagency/postgres:19\$|$IMAGE|")"
    out="$(timeout -k 10 120 bash -c "$steps" 2>&1)" || rc=$?
    if [ "$rc" != 0 ] && [ "$rc" != 124 ] && grep -qF "$message" <<<"$out" &&
        ! docker container inspect "$new" >/dev/null 2>&1; then
        ok "$what"
    else
        not_ok "$what"; echo "  exit $rc: $(tail -n 5 <<<"$out")" >&2
    fi
}
t_upgrade_guards() {
    if ! docker image inspect "$OFFICIAL_IMAGE" >/dev/null 2>&1; then
        not_ok "upgrade: $OFFICIAL_IMAGE is not available"
        return
    fi
    local from to stopped
    stopped="$(cname)"
    docker create --name "$stopped" --label "$LABEL" --entrypoint true "$IMAGE" >/dev/null
    from="$(volume)"; to="$(volume)"
    seed "$from" 18/docker 18
    upgrade_refused "upgrade: a failed docker stop ends the block" "No such container" 18 "$(cname)" "$from" "$to"
    upgrade_refused "upgrade: a wrong OLD is refused" "no PostgreSQL 16 data in the old volume" 16 "$stopped" "$from" "$to"
    upgrade_refused "upgrade: an empty old volume is refused" "no PostgreSQL 18 data in the old volume" 18 "$stopped" "$(volume)" "$to"
    docker run --rm --network none --label "$LABEL" -v "$from":/w --entrypoint sh "$IMAGE" -c 'echo 1 > /w/18/docker/postmaster.pid'
    upgrade_refused "upgrade: a running or uncleanly stopped old server is refused" "the old server is running" 18 "$stopped" "$from" "$to"
    expect "upgrade: nothing was written to the new volume" "" \
        docker run --rm --network none --label "$LABEL" -v "$to":/w --entrypoint sh "$IMAGE" -c 'find /w -name PG_VERSION'
    from="$(volume)"
    seed "$from" 18/docker 18
    seed "$to" 19/docker 19
    upgrade_refused "upgrade: a rerun on a non-empty new volume is refused" "the new volume is not empty" 18 "$stopped" "$from" "$to"
}

# ---- a data directory created by the official image ----
t_official() {
    # The floating official tag comes from Docker Hub: retry with backoff before failing.
    if ! docker image inspect "$OFFICIAL_IMAGE" >/dev/null 2>&1; then
        local attempt pulled=""
        for attempt in 1 2 3; do
            if docker pull -q "$OFFICIAL_IMAGE" >/dev/null 2>&1; then pulled=1; break; fi
            [ "$attempt" -eq 3 ] || sleep $((attempt * 10))
        done
        if [ -z "$pulled" ]; then
            not_ok "official: Hub pull failed for $OFFICIAL_IMAGE after 3 attempts (rate limit or outage; not an image defect)"
            return
        fi
    fi
    local v c; v="$(volume)"; c="$(cname)"
    docker run -d --name "$c" --label "$LABEL" --label claude.adhoc=1 --network none -v "$v":/var/lib/postgresql -e POSTGRES_PASSWORD="$PW" "$OFFICIAL_IMAGE" >/dev/null
    if ! wait_ready "$c"; then not_ok "official: $OFFICIAL_IMAGE initializes the volume"; return; fi
    ok "official: $OFFICIAL_IMAGE initializes the volume"
    # Text columns on the database default, on an explicit libc collation and on ICU collations.
    docker exec "$c" psql -XtAq -v ON_ERROR_STOP=1 -U postgres -c "create extension pg_trgm; create table words (w text, l text collate \"en_US.utf8\", i text collate \"en-US-x-icu\"); insert into words select t, t, t from (select chr(97 + i % 26) || (i % 97) as t from generate_series(1, 2000) i) s; create index on words (w); create index on words (l); create index on words (i); create index on words using gin (w gin_trgm_ops); create table official (v text); insert into official values ('from-official')" -c 'create database appdb' >/dev/null
    docker stop -t 30 "$c" >/dev/null
    echo "  official image: $OFFICIAL_IMAGE, $(docker run --rm --network none --label "$LABEL" --entrypoint postgres "$OFFICIAL_IMAGE" --version)"
    local n; n="$(cname)"
    NET=bridge start "$n" -v "$v":/var/lib/postgresql --
    if ! wait_ready "$n"; then not_ok "official: the new image starts on the official data directory"; return; fi
    ok "official: the new image starts on the official data directory"
    check "official: the entrypoint recognized the existing database" bash -c "docker logs '$n' 2>&1 | grep -q 'Skipping initialization'"
    expect "official: data written by the official image reads back" "from-official" sql "$n" 'select v from official'
    pw_check "$n" postgres postgres "$PW" "official: the password set by the official image"
    expect "official: the b-tree and pg_trgm GIN indexes answer queries" "t" \
        sql "$n" "begin; set local enable_seqscan = off; select count(*) > 0 from words where w = 'b1' or w % 'b1'; commit"
    # The official image is Debian (its glibc and ICU), this one Wolfi, and both float: the server
    # warns only when a version recorded in the data directory differs from what this image
    # provides, so assert the warnings in that case and skip them when the two images agree.
    local warn mism
    mism="$(sql "$n" "select count(*) from pg_database where datallowconn and datcollversion is distinct from pg_database_collation_actual_version(oid)")"
    warn="$(docker exec "$n" psql -XtAq -U postgres -c 'select 1' 2>&1 >/dev/null || true)"
    if [ "$mism" -gt 0 ]; then
        check "official: connecting warns about the collation version mismatch" grep -q 'collation version mismatch' <<<"$warn"
        check "official: CREATE DATABASE fails while template1 is outdated" bash -c \
            "docker exec '$n' psql -XtAq -U postgres -c 'create database early' 2>&1 | grep -q 'template database \"template1\" has a collation version mismatch'"
    else
        echo "skip - official: this image and $OFFICIAL_IMAGE report the same collation version; no warning to assert"
        check "official: no collation warning when the versions agree" test "${warn#*collation version mismatch}" = "$warn"
    fi
    # The README's procedure, as written there. First with a unique index that cannot be rebuilt:
    # duplicates that got in behind the index's back (the catalog update stands in for an index the
    # new sort order no longer matches). Nothing may be recorded then.
    local steps recorded="select string_agg(datname || ' ' || datcollversion, ',' order by datname) from pg_database"
    steps="$(readme_block 'docker exec db reindexdb -U postgres --all &&' |
        sed -e "s/docker exec db /docker exec $n /" -e "s/docker exec -i db /docker exec -i $n /")"
    sql "$n" "create table dup (k text primary key); insert into dup values ('a'); update pg_index set indisready = false, indisvalid = false where indexrelid = 'dup_pkey'::regclass" -d appdb >/dev/null
    sql "$n" "insert into dup values ('a'); update pg_index set indisready = true, indisvalid = true where indexrelid = 'dup_pkey'::regclass" -d appdb >/dev/null
    local before; before="$(sql "$n" "$recorded")"
    check "official: the documented steps fail on a unique index that cannot be rebuilt" bash -c \
        '! bash -c "$1"' sh "$steps"
    expect "official: and record no new collation version" "$before" sql "$n" "$recorded"
    sql "$n" "set enable_indexscan = off; set enable_indexonlyscan = off; set enable_bitmapscan = off; delete from dup a using dup b where a.k = b.k and a.ctid > b.ctid" -d appdb >/dev/null
    check "official: the documented steps succeed once the duplicates are gone" bash -c "$steps"
    expect "official: no database records an outdated version" "0" \
        sql "$n" "select count(*) from pg_database where datallowconn and datcollversion is distinct from pg_database_collation_actual_version(oid)"
    local db
    for db in postgres template1 appdb; do
        expect "official: no collation in $db records an outdated version" "0" \
            sql "$n" "select count(*) from pg_collation where collversion <> pg_collation_actual_version(oid)" -d "$db"
    done
    expect "official: queries on the explicit and ICU collations run without a warning" "" bash -c \
        "docker exec '$n' psql -XtAq -U postgres -c \"select 1 from words where l = 'b1' and i = 'b1' limit 0\" 2>&1"
    check "official: CREATE DATABASE works" sql "$n" 'create database later'
    expect "official: the data is intact after the reindex" "2000" sql "$n" 'select count(*) from words'
}

contract
t_init
t_extensions
t_readonly
if [ "$TESTS" = all ]; then
    t_options
    t_features
    t_secrets
    t_initdb_d
    t_old_layouts
    t_ensure_initdb
    t_pg_cron
    t_percona
    t_wal_encryption
    t_official
    t_upgrade_guards
fi
finish
