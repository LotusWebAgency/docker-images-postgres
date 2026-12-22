#!/bin/sh
# pgo-train.sh: trains the instrumented server in /usr/lib/postgresql/$PG_MAJOR (built from
# /src/postgres by server.sh generate) on core regression (`make installcheck`) and pgbench, which
# write .gcda files to /pgo. Test failures don't matter, only coverage; the run fails when the
# server left too little profile data. Runs as root, drops to postgres for everything that
# touches the server. The cluster is in /pgdata (a tmpfs), the socket in /pgsock.
set -eu
PG="/usr/lib/postgresql/${PG_MAJOR}"
export PATH="$PG/bin:$PATH" PGHOST=/pgsock PGUSER=postgres
# The loader finds the libraries through ld.so.conf, as in the final image.
mkdir -p /etc/ld.so.conf.d
echo "$PG/lib" > /etc/ld.so.conf.d/postgresql.conf
ldconfig
adduser -S -D -H -h /pgdata -s /bin/sh postgres
install -d -o postgres -m 700 /pgdata /pgsock
# The regression suite generates its sql/ and expected/ files and results/ in the source tree.
chown -R postgres /src/postgres
# Every server process writes its own counters as the postgres user, into files the build (as
# root) already created.
chmod -R a+rwX /pgo
as_pg() { su -s /bin/sh postgres -c "export PATH='$PATH' PGHOST=$PGHOST PGUSER=$PGUSER; $1"; }
as_pg "initdb -D /pgdata/data -E UTF8 --locale=C.UTF-8 --auth=trust >/tmp/initdb.log"
# Close to what pgbench scale 50 wants (about 750 MB of data); fsync is off because /pgdata is RAM.
as_pg "pg_ctl -D /pgdata/data -l /tmp/server.log -w -t 120 -o \"-c listen_addresses='' -c unix_socket_directories=/pgsock -c shared_buffers=1GB -c max_wal_size=4GB -c fsync=off\" start"
as_pg "cd /src/postgres && make installcheck" > /tmp/installcheck.log 2>&1 || echo "installcheck exit $?"
grep -E '^(ok|not ok) ' /tmp/installcheck.log | sed -E 's/^(ok|not ok).*/\1/' | sort | uniq -c | sed 's/^/installcheck: /'
tail -n 3 /tmp/installcheck.log
as_pg "createdb bench && pgbench -i -s 50 bench"
as_pg "pgbench -S -c 16 -j 4 -T 60 bench"
as_pg "pgbench -c 16 -j 4 -T 60 bench"
# A fast shutdown lets every process exit normally and flush its counters; the server must be gone
# before /pgo is read.
as_pg "pg_ctl -D /pgdata/data -m fast -w -t 120 stop"
n="$(find /pgo -name '*.gcda' | wc -l)"
s="$(find /pgo -name '*.gcda' -path '*#src#backend#*' | wc -l)"
echo "gcda files: $n (src/backend: $s)"
# A complete run leaves about 1065 files (873 under src/backend); a server that exited without
# flushing leaves a fraction of that.
[ "$n" -gt 900 ] && [ "$s" -gt 700 ] || { tail -n 50 /tmp/server.log; exit 1; }
