# postgres

PostgreSQL 19 built from source on [Percona Server for PostgreSQL](https://github.com/percona/postgres)
19 and [Wolfi](https://github.com/wolfi-dev), as a drop-in for the official
[`postgres:19`](https://hub.docker.com/_/postgres) image: the same environment variables, the same
`/docker-entrypoint-initdb.d`, the same data directory and the same UID. It adds
[pgvector](https://github.com/pgvector/pgvector), [pg_cron](https://github.com/citusdata/pg_cron),
Percona's [pg_tde](https://github.com/percona/pg_tde) and
[pg_stat_monitor](https://github.com/percona/pg_stat_monitor), [pgaudit](https://github.com/pgaudit/pgaudit),
[pg_repack](https://github.com/reorg/pg_repack) and [wal2json](https://github.com/eulerto/wal2json),
ships the contrib extensions, and is signed and rebuilt weekly. Not affiliated with or endorsed by
Percona.

Docker Hub: [`lotuswebagency/postgres`](https://hub.docker.com/r/lotuswebagency/postgres).
Source: [github.com/LotusWebAgency/docker-images-postgres](https://github.com/LotusWebAgency/docker-images-postgres).

```sh
docker run -d --name db \
  -e POSTGRES_PASSWORD=change-me \
  -v pgdata:/var/lib/postgresql \
  -p 127.0.0.1:5432:5432 \
  --shm-size=1g --stop-timeout=120 \
  lotuswebagency/postgres:19
```

```sh
docker exec -it db psql -U postgres -c 'CREATE EXTENSION vector'
```

- `--shm-size` (compose: `shm_size`): parallel workers exchange data in `/dev/shm`, which Docker limits
  to 64 MB. A parallel HNSW index build allocates about `maintenance_work_mem` there, and fails with
  `could not resize shared memory segment ... No space left on device` once that is larger. Keep the
  limit above `maintenance_work_mem`.
- `--stop-timeout` (compose: `stop_grace_period`): `docker stop` kills the server after 10 seconds by
  default. A busy server's shutdown checkpoint can take longer, and the next start then runs crash
  recovery.

## Tags

| Tag | Contents |
|---|---|
| `latest`, `19` | PostgreSQL 19. Moves on every merge to `main` and on the weekly rebuild. |
| `19.0.1` | That exact Percona Server for PostgreSQL release (an example: the tag follows the server in the image), republished in place while it is current. |
| `latest-v3`, `19-v3`, `19.0.1-v3` | The same builds compiled for x86-64-v3 (amd64) or armv9-a (arm64). |

There is no `-alpine` or `-trixie` variant and no other major. PostgreSQL 19 only.

**The `-v3` tags are for newer CPUs only.** On amd64 they need x86-64-v3 (AVX2, BMI1/2, FMA; Intel
Haswell and AMD Excavator or newer). On a CPU without it every server and client executable exits
with status 127 and a message instead of crashing at a random instruction. On arm64 they need
armv9-a (Neoverse N2/V2 or newer: Graviton4, Axion, Cobalt 100, Grace); there is no gate on arm64, so
an older core fails with `SIGILL`. When in doubt, use the baseline tags (x86-64-v2, armv8-a).

Version tags are read out of the built image (`postgres --version`) after the tests and the Trivy
gate, never from the Dockerfile, so a tag cannot claim a version the image does not run.

The server, contrib and every extension are compiled from sha256-pinned sources (the Dockerfile
`ARG`s), so a version changes only in a commit here. The weekly rebuild refreshes the Wolfi runtime
libraries (OpenSSL, ICU, libxml2 and so on) and glibc. The Wolfi base is pinned by digest and refreshed
by hand in release passes. Pin the version tag or a digest if you need fixed bytes:

```dockerfile
FROM lotuswebagency/postgres:19.0.1@sha256:...
```

Platforms: `linux/amd64` (built with PGO, see [What is inside](#what-is-inside)) and `linux/arm64`
(without), one multi-arch tag. The full `tests.sh` runs against the
amd64 build; arm64 gets a reduced run of the same script under QEMU emulation, not on native hardware.
Every published digest carries an SBOM, max-mode SLSA provenance and a keyless Cosign signature. See
[SECURITY.md](SECURITY.md).

## What is inside

- **Wolfi** base (`cgr.dev/chainguard/wolfi-base`), pinned by digest, with glibc and no apt.
- **PostgreSQL 19** built from the source of Percona Server for PostgreSQL 19.0.1 (the `PSP-19.0.1`
  tag of [percona/postgres](https://github.com/percona/postgres), sha256-pinned), with the kit's
  hardening flags. `SELECT version()` reports `PostgreSQL 19.0 - Percona Server for PostgreSQL 19.0.1`.
  Configured with ICU, OpenSSL, LZ4, Zstandard, libxml2, libxslt, LDAP, GSSAPI (Kerberos), PAM,
  liburing, libcurl (OAuth), libnuma, `uuid-ossp` (e2fs), readline and the system tzdata; no LLVM JIT,
  no NLS, no systemd, SELinux or DTrace, and no PL languages besides PL/pgSQL, as in the official
  image. `io_method=io_uring` works where the container's seccomp profile allows io_uring (Docker's
  default profile does not, for this image and the official one). Includes the client tools (`psql`, `pg_dump`,
  `pg_basebackup`, `pg_upgrade` and the rest) and the contrib extensions (`pg_trgm`, `pgcrypto`,
  `hstore`, `pg_stat_statements`, `postgres_fdw` and about forty more).
- **Profile-guided optimization (PGO) on amd64.** The amd64 build trains an instrumented server on the
  core regression suite and `pgbench` (scale 50, read-only and TPC-B, 16 clients) during the build, then
  compiles the server and contrib with that profile. libpq and the client tools (`psql`, `pg_dump`,
  `pgbench` and the rest) come from the same source tree and carry the profile too; the extensions are
  built plain. The arm64 build has no PGO: a profile has to be trained natively, and the arm64 image is
  built under QEMU. The image says which it is in the label `com.lotuswebagency.pgo` (`on` or `off`).
  In `tests/bench.sh` runs (three physical cores for the server, data on tmpfs, so CPU-bound, 16
  clients), the baseline PGO build did 31% more transactions per second than the plain baseline build
  on pgbench select-only and 9.7% more on sysbench read-write. pgbench is part of the PGO training
  workload, so the first figure is a best case; sysbench is not. The `-v3` build added little on top
  of either. Results depend on the workload and the CPU; the method is the script's header.
  `--build-arg PGO=auto|on|off` selects it (default `auto`: on for amd64, off for arm64; `on` fails an
  arm64 build, `off` skips the training).
- **Extensions** compiled from sha256-pinned upstream release tarballs: pgvector 1.0.0, pg_cron 1.6.8,
  pg_tde 2.3.0, pg_stat_monitor 2.4.1, pgaudit 19.0, pg_repack 1.5.3 (with the `pg_repack` client) and
  wal2json 2.7. See [Extensions](#extensions); none is preloaded by default.
- The official `docker-entrypoint.sh` and `docker-ensure-initdb.sh`, forked from
  [docker-library/postgres](https://github.com/docker-library/postgres) (MIT) with `gosu`, `bash`,
  `xz` and `zstd` for `*.sql.xz` / `*.sql.zst` init scripts.
- The `en_US.UTF-8` glibc locale and `LANG=en_US.utf8`, as upstream ([other locales](#locales)).
- No setuid or setgid files, and the busybox applets with no job in a database image (`nc`, `wget`,
  `mount`, `login` and similar) removed.

## Configuration

The contract is the official image's.

| Variable | Meaning |
|---|---|
| `POSTGRES_PASSWORD` | Superuser password. Required on first start unless `POSTGRES_HOST_AUTH_METHOD=trust`. |
| `POSTGRES_USER` | Superuser name (default `postgres`). |
| `POSTGRES_DB` | Database created on first start (default: `POSTGRES_USER`). |
| `POSTGRES_INITDB_ARGS` | Extra arguments for `initdb`. |
| `POSTGRES_INITDB_WALDIR` | WAL directory for `initdb`. |
| `POSTGRES_HOST_AUTH_METHOD` | Method of the `host all all all` line in `pg_hba.conf` (default: the `password_encryption` setting, `scram-sha-256`). |
| `*_FILE` | `POSTGRES_PASSWORD_FILE`, `POSTGRES_USER_FILE`, `POSTGRES_DB_FILE` and `POSTGRES_INITDB_ARGS_FILE` read the value from a file, for Docker secrets. A variable and its `_FILE` together are an error. |

- `PG_MAJOR` is `19` and `PG_VERSION` the PostgreSQL release the server is built on (`19.0`), for
  scripts written for the official image.
- `PGDATA` is `/var/lib/postgresql/19/docker`, and the image declares `VOLUME /var/lib/postgresql`.
  Mount your volume at `/var/lib/postgresql`, not at `.../data`.
- Scripts in `/docker-entrypoint-initdb.d` run once, in name order, when the data directory is empty:
  `*.sql`, `*.sql.gz`, `*.sql.xz`, `*.sql.zst`, and `*.sh` (executed when executable, sourced
  otherwise). Other files are ignored. A failing script stops the initialization.
- **A failed first start leaves a half-initialized data directory.** If an init script fails, or the
  container is killed during initialization, the next start (a restart policy does this by itself)
  finds the directory, skips initialization and serves whatever got that far; the remaining scripts
  never run. This is the official entrypoint's behavior. Remove the volume, fix the cause and start
  again.
- Port 5432, `STOPSIGNAL SIGINT` (fast shutdown), `CMD ["postgres"]`. Anything after the image name is
  passed to `postgres`: `... lotuswebagency/postgres:19 -c max_connections=200`.
- `listen_addresses = '*'` is set in the sample configuration that `initdb` copies into new data
  directories, as upstream does. The sample is also at `/usr/share/postgresql/postgresql.conf.sample`
  (`docker run --rm lotuswebagency/postgres:19 cat /usr/share/postgresql/postgresql.conf.sample`).
- `docker-ensure-initdb.sh` and `docker-enforce-initdb.sh` are in `/usr/local/bin`, for init
  containers and CI, as upstream.
- The versioned bin directory `/usr/lib/postgresql/19/bin` exists and is on `PATH`, for
  `pg_upgrade --new-bindir` and scripts written for the Debian image.

For a healthcheck, ask over TCP:

```yaml
healthcheck:
  test: ["CMD", "pg_isready", "-h", "127.0.0.1", "-U", "postgres"]
  interval: 10s
```

The temporary server that runs the init scripts listens on the unix socket only, so without `-h` the
container reports healthy before initialization has finished.

### Locales

The image carries the English glibc locales (`en_US.UTF-8` among them), `C.UTF-8` and the ICU
collations (`de-DE-x-icu` and so on), which need no package. For another glibc locale, add Wolfi's package in a child image:

```dockerfile
FROM lotuswebagency/postgres:19
RUN apk add --no-cache glibc-locale-de
```

A new cluster then takes `POSTGRES_INITDB_ARGS=--locale=de_DE.UTF-8`. An existing one lists the new
collations after `SELECT pg_import_system_collations('pg_catalog');` in each database.

A new cluster that does not need language-specific ordering can use PostgreSQL's builtin provider:
`POSTGRES_INITDB_ARGS='--locale-provider=builtin --locale=C.UTF-8'`. It sorts by code point (`Z` before
`a`), and its collation version does not move with glibc or ICU, so the
[collation warning](#after-a-collation-change) does not apply to the database default.

The server's socket directory is `/var/run/postgresql`, compiled in as in the Debian image, so `psql`
and the other client tools reach it with no `PGHOST` set. The image's entrypoint is the official one,
unchanged: like upstream it clears `PGHOST` for the first-start `psql`, so a `PGHOST` from a shared
env file (the application's database host) does not stop the initialization. The first-start `psql`
looks in `/var/run/postgresql`, so keep the socket directory there.

## Extensions

| Extension | Version | `CREATE EXTENSION` | Needs a preload | Version rule |
|---|---|---|---|---|
| [pgvector](https://github.com/pgvector/pgvector) | 1.0.0 | `vector` | no | newest upstream release (see below) |
| [pg_cron](https://github.com/citusdata/pg_cron) | 1.6.8 | `pg_cron` | yes | newest upstream release; same as Percona's |
| [pg_tde](https://github.com/percona/pg_tde) | 2.3.0 | `pg_tde` | yes | the version Percona ships with 19.0.1 |
| [pg_stat_monitor](https://github.com/percona/pg_stat_monitor) | 2.4.1 | `pg_stat_monitor` | yes | the version Percona ships with 19.0.1 |
| [pgaudit](https://github.com/pgaudit/pgaudit) | 19.0 | `pgaudit` | yes | newest upstream release for 19; same as Percona's |
| [pg_repack](https://github.com/reorg/pg_repack) | 1.5.3 | `pg_repack` (plus the `pg_repack` client) | no | newest upstream release; same as Percona's |
| [wal2json](https://github.com/eulerto/wal2json) | 2.7 | none: a logical decoding output plugin | no | newest upstream release; same as Percona's |

plus the contrib extensions of the server (`pg_trgm`, `pgcrypto`, `hstore`, `pg_stat_statements` and
about forty more).

**pgvector is newer than Percona's package.** Percona's packages for PostgreSQL 19.0.1 carry pgvector
0.8.7; this image ships 1.0.0, the newest upstream release, which builds against 19. A database that
has run `CREATE EXTENSION vector` or `ALTER EXTENSION vector UPDATE` on 1.0.0 cannot go back to an
image with 0.8.7, so keep the version tag you started on when you move between images.

```sql
CREATE EXTENSION vector;
CREATE EXTENSION pg_trgm;
SELECT name, default_version FROM pg_available_extensions ORDER BY name;
```

### Preloading

Nothing is preloaded by default (`shared_preload_libraries` is empty, as in the official image).
pg_cron, pg_stat_monitor, pgaudit and pg_tde load at server start, so enable the ones you want with
one comma-separated `-c shared_preload_libraries=...` and restart:

```sh
docker run -d --name db -e POSTGRES_PASSWORD=change-me -v pgdata:/var/lib/postgresql \
  lotuswebagency/postgres:19 \
  -c shared_preload_libraries=pg_cron,pg_stat_monitor,pgaudit,pg_tde \
  -c cron.database_name=postgres \
  -c cron.use_background_workers=on
```

Run `CREATE EXTENSION` in each database that uses one.

### pg_tde

pg_tde encrypts tables created `USING tde_heap`. It needs a key provider and a key before the first
encrypted table; a file provider is enough to try it, and
[Percona's pg_tde documentation](https://docs.percona.com/pg-tde/) covers Vault, KMIP and the other
providers, WAL encryption and key rotation:

```sql
CREATE EXTENSION pg_tde;
SELECT pg_tde_add_database_key_provider_file('file-provider', '/var/lib/postgresql/tde-keyring.per');
SELECT pg_tde_create_key_using_database_key_provider('db-key', 'file-provider');
SELECT pg_tde_set_key_using_database_key_provider('db-key', 'file-provider');
CREATE TABLE secrets (v text) USING tde_heap;
```

A key file next to the data is for trying it out: keep production keys in an external key provider,
since anyone who can read the data directory can read the key file.

**WAL is not encrypted by default.** While `pg_tde.wal_encrypt` is `off`, the WAL carries the rows of
`tde_heap` tables in plaintext: in `pg_wal`, in archives and in backups. To encrypt it, set a server
key from a global key provider and turn the setting on (it encrypts WAL on disk, not the replication
connection: use TLS there):

```sql
SELECT pg_tde_add_global_key_provider_file('wal-provider', '/var/lib/postgresql/wal-keyring.per');
SELECT pg_tde_create_key_using_global_key_provider('wal-key', 'wal-provider');
SELECT pg_tde_set_server_key_using_global_key_provider('wal-key', 'wal-provider');
ALTER SYSTEM SET pg_tde.wal_encrypt = on;
```

Then `docker restart db`. WAL written before the restart stays as it was.

From then on every start needs `pg_tde` in `shared_preload_libraries`. Without it the server stops with
`could not locate a valid checkpoint record`. The data is intact and starts again once the preload is
back: do not run `pg_resetwal`, which discards WAL the server still needs.

With WAL encryption on, back up with `pg_tde_basebackup`, not `pg_basebackup`. Copy the server's
`pg_tde` directory into the empty target first; `-E` encrypts the backup's WAL and works with the
plain format only:

```sh
docker exec -u postgres db sh -c 'mkdir -m 700 /var/lib/postgresql/backup &&
  cp -a "$PGDATA/pg_tde" /var/lib/postgresql/backup/ &&
  pg_tde_basebackup -D /var/lib/postgresql/backup -E'
```

A restore needs the key provider too (with the file provider, the key files at the same paths), so
keep the keys, and do not rotate them while a backup runs. WAL archiving needs
`pg_tde_archive_decrypt` in `archive_command` and `pg_tde_restore_encrypt` in `restore_command`. Some
tools do not work with encrypted WAL (`pg_receivewal`, Barman among them): see
[Percona's limitations](https://docs.percona.com/pg-tde/index/tde-limitations.html).

### pgaudit, pg_stat_monitor and pg_repack

```sql
ALTER SYSTEM SET pgaudit.log = 'read, write';   -- AUDIT lines in the server log; then SELECT pg_reload_conf()
SELECT query, calls FROM pg_stat_monitor ORDER BY calls DESC LIMIT 5;
```

```sh
docker exec db pg_repack -U postgres -d postgres -t my_table    # the table needs a primary key
```

### wal2json

PostgreSQL 19 only lets logical decoding use output plugins that are listed in
`output_plugin_libraries`, and logical decoding needs `wal_level=logical`:

```sh
docker run -d --name db -e POSTGRES_PASSWORD=change-me -v pgdata:/var/lib/postgresql \
  lotuswebagency/postgres:19 -c wal_level=logical -c output_plugin_libraries=wal2json
```

```sql
SELECT pg_create_logical_replication_slot('my_slot', 'wal2json');
SELECT data FROM pg_logical_slot_get_changes('my_slot', NULL, NULL);
```

### pg_cron

pg_cron has to be loaded at server start, so it needs `shared_preload_libraries`. Nothing is
preloaded by default, as in the official image, and `CREATE EXTENSION pg_cron` without the preload
fails with `unrecognized configuration parameter "cron.database_name"`.

```sh
docker run -d --name db -e POSTGRES_PASSWORD=change-me -v pgdata:/var/lib/postgresql \
  lotuswebagency/postgres:19 \
  -c shared_preload_libraries=pg_cron \
  -c cron.database_name=postgres \
  -c cron.use_background_workers=on
```

```sql
CREATE EXTENSION pg_cron;                       -- only in cron.database_name
SELECT cron.schedule('nightly-vacuum', '0 3 * * *', 'VACUUM');
SELECT cron.schedule('tick', '30 seconds', 'SELECT 1');   -- pg_cron 1.5 and later
SELECT * FROM cron.job_run_details ORDER BY start_time DESC LIMIT 5;
```

- `cron.database_name` is the one database that holds the job table; create the extension there.
- `cron.use_background_workers=on` runs jobs in background workers, so pg_cron never connects over
  libpq and needs no password or `.pgpass`. Without it, pg_cron connects to `cron.host`
  (`localhost` by default) as the job owner. Background workers count against
  `max_worker_processes`.
- To preload several libraries, list them: `shared_preload_libraries=pg_cron,pg_stat_statements`.

## Coming from `postgres:19`

Point your compose file or `docker run` at `lotuswebagency/postgres:19`. Environment variables,
init scripts, the volume at `/var/lib/postgresql`, port 5432 and the stop signal behave the same.

| | `postgres:19` (Debian, default tag) | `lotuswebagency/postgres:19` |
|---|---|---|
| UID:GID of `postgres` | 999:999 | 999:999 |
| Base | Debian 13, glibc 2.41 | Wolfi, currently glibc 2.44 |
| Server | PostgreSQL from the PGDG packages | Percona Server for PostgreSQL 19, built from source |
| `postgres:19-alpine` | UID 70, musl | see below |

### Reusing an existing data directory

A data directory made by the official Debian image, same major, starts as it is. `tests.sh` does
exactly this: it initializes a volume with `postgres:19`, then starts this image on it, reads the data
back and runs the collation steps below.

- **Do not start this image on an `-alpine` data directory: [dump and restore](#dump-and-restore)
  into a new volume.** Alpine's musl libc sorts text by code point (`Z` before `a`), unlike glibc's
  `en_US.utf8`, and records no collation version, so nothing warns you. Indexes, range partitions,
  constraints and materialized views stop matching the data, and a unique key can be stored twice.
- **The collation-version warning.** The official image is Debian 13 with glibc 2.41. This image
  currently has glibc 2.44, and ICU versions differ too. PostgreSQL records the version each database and
  collation was created with. On the first connection to a moved database you may see:

  ```text
  WARNING:  database "postgres" has a collation version mismatch
  DETAIL:  The database was created using collation version 2.41, but the operating system provides version 2.44.
  HINT:  Rebuild all objects in this database that use the default collation and run ALTER DATABASE postgres REFRESH COLLATION VERSION, or build PostgreSQL with the right library version.
  ```

  Until `template1` is refreshed, `CREATE DATABASE` fails with
  `template database "template1" has a collation version mismatch`. Follow
  [After a collation change](#after-a-collation-change).
- **Other majors and old layouts.** With a data directory of another major version (17, 18), or a
  volume mounted at `/var/lib/postgresql/data`, the entrypoint refuses to start, as the official image
  does. See [Major upgrades](#major-upgrades).

### After a collation change

A newer glibc or ICU can sort text differently, in columns on the database's default collation and in
columns with an explicit libc or ICU collation. This applies to a data directory moved from the official
image, and again whenever a rebuild of this image moves glibc or ICU. Keep the application stopped until
you are done.

Rebuild the indexes, and record the new versions only if that succeeded, because recording them
silences the warning:

```sh
docker exec db reindexdb -U postgres --all &&
docker exec db psql -U postgres -XtAc 'SELECT datname FROM pg_database WHERE datallowconn' |
while IFS= read -r name; do
  docker exec -i db psql -U postgres -X -q -v ON_ERROR_STOP=1 -d "$name" <<'SQL' || break
SET client_min_messages = warning;
SELECT format('ALTER COLLATION %s REFRESH VERSION', oid::regcollation)
  FROM pg_collation WHERE collversion <> pg_collation_actual_version(oid) \gexec
SELECT format('ALTER DATABASE %I REFRESH COLLATION VERSION', current_database()) \gexec
SQL
done
```

If `reindexdb` stops with `could not create unique index`, the table holds duplicates that the outdated
index let in, and no version was recorded. Find them with index scans off, delete or change the extra
rows, and run the block again:

```sql
SET enable_indexscan = off; SET enable_indexonlyscan = off; SET enable_bitmapscan = off;
SELECT k, count(*) FROM my_table GROUP BY k HAVING count(*) > 1;    -- k: the columns of the index
```

`reindexdb` locks tables while it works. With `--concurrently` it skips exclusion-constraint indexes:
rebuild those with `REINDEX INDEX`, without `CONCURRENTLY`
(`SELECT indexrelid::regclass FROM pg_index WHERE indisexclusion;` lists them).

**Rebuilding indexes does not fix other things that depend on the sort order.** Check every database:

```sql
-- rows that are now in the wrong partition (range partitions on text)
SELECT format('SELECT %L AS partition, count(*) FROM ONLY %s WHERE NOT (%s)',
              oid::regclass, oid::regclass, pg_get_partition_constraintdef(oid))
  FROM pg_class
 WHERE relispartition AND relkind = 'r' AND pg_get_partition_constraintdef(oid) IS NOT NULL \gexec
-- rows that no longer satisfy a CHECK constraint
SELECT format('SELECT %L AS constraint, count(*) FROM %s WHERE NOT (%s)',
              conname, conrelid::regclass, pg_get_expr(conbin, conrelid))
  FROM pg_constraint WHERE contype = 'c' AND conrelid <> 0 \gexec
```

- A partitioned table with misplaced rows has to be reloaded, here for a table `my_table`. If a
  statement fails (a foreign key that references the table, generated or identity columns, duplicate
  keys), nothing changes; read the error.

  ```sql
  BEGIN;
  CREATE TEMP TABLE reload ON COMMIT DROP AS SELECT * FROM my_table;
  TRUNCATE my_table;
  INSERT INTO my_table SELECT * FROM reload;
  COMMIT;
  ```

- Rows that fail a `CHECK` have to be corrected.
- In columns of your own range types over text, look for values with `lower(r) > upper(r)`.
- `REFRESH MATERIALIZED VIEW` every materialized view that sorts or compares text.

### Differences

- **Extra extensions.** `vector`, `pg_cron`, `pg_tde`, `pg_stat_monitor`, `pgaudit`, `pg_repack` and
  `wal2json` are installed. The official image has none of them.
- **No LLVM JIT.** The server is built without JIT and the image carries no LLVM, so
  `pg_jit_available()` is false. `jit` is off by default in PostgreSQL 19, in the official image too;
  turning it on has no effect here.
- **Percona's patches.** The server is Percona Server for PostgreSQL, which is PostgreSQL plus
  Percona's patch set, which pg_tde needs ([pg_tde documentation](https://docs.percona.com/pg-tde/)).
  Behavior of an ordinary database is PostgreSQL's.
- **First start needs a real UID.** `initdb` looks the running user up in `/etc/passwd`. The official
  image fakes one with `nss_wrapper` for arbitrary `--user` values; Wolfi has no such package, so this
  image does not. Use `--user 999:999` (or leave the default and let `gosu` drop to `postgres`). An
  unknown UID fails with `initdb: could not look up effective user ID`.
- **No NLS.** The server is built without `--enable-nls`: messages are English only and `lc_messages`
  does not translate them. The official Debian build has NLS.
- **No systemd, SELinux or DTrace support, no LLVM** (see JIT above). The official Debian build enables
  `--with-systemd`, `--with-selinux` and `--enable-dtrace`; none applies to a container. GSSAPI, PAM,
  liburing, libcurl, libnuma, ICU, LDAP, LZ4, Zstandard, libxml2, libxslt, OpenSSL, `uuid-ossp` and the
  system tzdata are built in, as in the official image. This image ships no PAM service file: to use
  `pam` in `pg_hba.conf`, mount your own `/etc/pam.d/postgresql`.
- **Smaller userland.** No apt, no `dpkg`, no `gnupg`; busybox instead of GNU coreutils. A
  `FROM postgres` Dockerfile that runs `apt-get install postgresql-19-<something>` does not port, and
  neither does `apk add` of a Wolfi PostgreSQL extension: those packages install under Wolfi's own
  PostgreSQL prefix, not this image's. The image ships no headers or PGXS, so it cannot compile an
  extension either. To add one, put its build block into a copy of this repository's Dockerfile, before
  the "install tree" step (where `pg_config` and PGXS still exist), or open an issue to have it added.
- **One major.** `19` only. For `17` or `18` stay on the official image.
- **Size.** About 130 MB, against about 480 MB for `postgres:19`.

## Major upgrades

This image carries PostgreSQL 19 only, and PostgreSQL does not read a data directory of an older
major. Take a backup first, and keep the application stopped until the move is finished.

### Dump and restore

The simple path, and the only one for an `-alpine` data directory (of any major, 19 included). Leave
`old-db` running and restore into a new, empty volume:

```sh
docker run -d --name new-db -e POSTGRES_PASSWORD=change-me -v pg19_new:/var/lib/postgresql lotuswebagency/postgres:19 &&
until docker exec new-db pg_isready -h 127.0.0.1 -q; do sleep 1; done &&
docker exec old-db pg_dumpall -U postgres --load-via-partition-root > all.sql &&
docker exec -i new-db psql -X -q -U postgres < all.sql > /dev/null 2> restore.log
grep -A1 ERROR restore.log
```

- `role "postgres" already exists` is expected. Read every other error: the restore goes on after
  one. A value that was valid under the old sort order (a text range, a `CHECK`) can be refused, and
  then its table stays empty; correct it on the old server and start over with an empty volume.
- `--load-via-partition-root` lets the new server pick the partition of each row. Without it, rows
  that sort into another partition under the new collation are refused.
- The extensions the old databases use have to exist in this image.
- Role passwords travel in the dump. A password stored as MD5 does not work with the new cluster's
  `scram-sha-256` rule in `pg_hba.conf`: set it again with `ALTER ROLE name PASSWORD '...'`.
  `SELECT rolname FROM pg_authid WHERE rolpassword LIKE 'md5%';` lists these roles.

### pg_upgrade

For Debian data directories. `pg_upgrade` needs the old and the new binaries side by side. This image
has no apt and its binaries do not run on Debian, so upgrade with Debian's binaries in the official
`postgres:19` image, then start this image on the result. The data is copied: the old volume stays as
it is, and the new one needs as much space again.

Every extension installed in the old cluster has to exist in this image
(`SELECT extname FROM pg_extension;` in each database): drop the others first. The upgrade would
succeed with Debian's packages, and this image would then fail on them with `could not access file`.

For a `postgres:18` volume named `pgdata`:

```sh
docker stop -t 120 old-db &&
docker volume create pg19_new &&
docker run --rm -i -e OLD=18 -v pgdata:/old -v pg19_new:/var/lib/postgresql postgres:19 bash -s <<'EOF' &&
{
set -euo pipefail
old=/old/$OLD/docker
[ ! -f /old/PG_VERSION ] || old=/old    # a postgres:17 volume has the data at its root
[ "$(cat "$old/PG_VERSION" 2>/dev/null)" = "$OLD" ] ||
  { echo "no PostgreSQL $OLD data in the old volume: check OLD and the volume name" >&2; exit 1; }
[ ! -e "$old/postmaster.pid" ] ||
  { echo "the old server is running or was not shut down cleanly: start it and stop it again" >&2; exit 1; }
[ ! -e "$PGDATA/PG_VERSION" ] ||
  { echo "the new volume is not empty: remove it and run again" >&2; exit 1; }
apt-get update
# For each non-contrib extension in use, add its package for both versions (postgresql-18-pgvector
# postgresql-19-pgvector).
apt-get install -y --no-install-recommends postgresql-$OLD
opts=
[ "$(/usr/lib/postgresql/$OLD/bin/pg_controldata "$old" | awk '/checksum version/ {print $NF}')" != 0 ] ||
  opts=--no-data-checksums
install -d -o postgres -g postgres -m 700 "$PGDATA"
cd /tmp
gosu postgres initdb -D "$PGDATA" -U postgres $opts
gosu postgres pg_upgrade -b /usr/lib/postgresql/$OLD/bin -B /usr/lib/postgresql/19/bin \
  -d "$old" -D "$PGDATA" -U postgres
cp "$old/pg_hba.conf" "$PGDATA/"
} < /dev/null
EOF
docker run -d --name db -v pg19_new:/var/lib/postgresql lotuswebagency/postgres:19
```

- For `postgres:17` (volume mounted at `/var/lib/postgresql/data`), set `OLD=17`.
- `-U postgres` is the old cluster's superuser: use your `POSTGRES_USER` if you set one.
- **If a step fails, nothing is started.** Before you run the block again, remove the new volume, and
  only that one: `docker volume rm pg19_new`. `pgdata` is your data.
- After a kill or a crash the old directory still has its `postmaster.pid` and is refused: start the
  old server, then stop it with `docker stop -t 120`.
- Settings in `postgresql.conf` and from `ALTER SYSTEM` are not carried over; apply them again.

Before the application connects, follow [After a collation change](#after-a-collation-change) (the
data was last indexed with Debian's glibc), then rebuild the statistics:

```sh
docker exec db vacuumdb -U postgres --all --analyze-in-stages --missing-stats-only
docker exec db vacuumdb -U postgres --all --analyze-only
```

For pgvector, run `ALTER EXTENSION vector UPDATE` in each database that has it.

## Hardened runs

`tests.sh` starts the image with `--read-only --cap-drop ALL`, which needs two writable paths, as the
official image does: the data volume and a tmpfs at `/var/run/postgresql`.

```sh
docker run -d --name db --user 999:999 \
  --read-only --cap-drop ALL --security-opt no-new-privileges \
  --tmpfs /var/run/postgresql:rw,nosuid,nodev,noexec,uid=999,gid=999,mode=3777 \
  --shm-size=1g --stop-timeout=120 \
  -v pgdata:/var/lib/postgresql \
  -e POSTGRES_PASSWORD=change-me \
  lotuswebagency/postgres:19
```

- `--user 999:999` needs no capabilities. The volume must be writable by 999: a fresh named volume is
  (the image's `/var/lib/postgresql` is `1777` and `postgres`-owned); a bind mount needs `chown 999:999`.
- Started as root, the default, the entrypoint fixes ownership and drops to `postgres` with `gosu`. With
  `--cap-drop ALL` add exactly `CHOWN`, `DAC_READ_SEARCH`, `SETUID` and `SETGID`. `CHOWN` is for the
  first start, `DAC_READ_SEARCH` to walk a data directory it does not own, the other two for `gosu`.
  Without them the container exits at start.

```yaml
services:
  db:
    image: lotuswebagency/postgres:19
    read_only: true
    user: "999:999"
    cap_drop: [ALL]
    security_opt: ["no-new-privileges:true"]
    shm_size: 1gb
    stop_grace_period: 2m
    healthcheck:
      test: ["CMD", "pg_isready", "-h", "127.0.0.1", "-U", "postgres"]
      interval: 10s
    tmpfs:
      - /var/run/postgresql:rw,nosuid,nodev,noexec,uid=999,gid=999,mode=3777
    volumes:
      - pgdata:/var/lib/postgresql
    environment:
      POSTGRES_PASSWORD_FILE: /run/secrets/pg_password
    secrets: [pg_password]
volumes:
  pgdata:
secrets:
  pg_password:
    file: ./pg_password.txt
```

Secret files must be readable by UID 999 (mode `0444` or owned by 999).

## Tests

`tests.sh` takes the image under test in `IMAGE` and never builds one. It runs on a Docker host with
`jq`:

```sh
docker buildx build --load --build-arg KIT_REF="$(cat kit/KIT_REF)" -t postgres:test .
IMAGE=postgres:test ./tests.sh
```

`TESTS=smoke` runs the reduced list that CI uses for arm64 under QEMU. `OFFICIAL_IMAGE` (default
`postgres:19`) is the image whose data directory the compatibility test reuses.

It checks:

- the image contract: `PGDATA`, `VOLUME`, `STOPSIGNAL`, port, UID 999, directory modes, no setuid
  files, `PG_VERSION`, labels (including `com.lotuswebagency.kit-ref` against `kit/KIT_REF` and
  `com.lotuswebagency.pgo`, which must be `on` for amd64 and `off` for arm64);
- PGO itself: in an `on` build, more than 700 backend objects were compiled with the training profile
  (the count is in `/usr/share/postgresql/19/pgo-profile`), and `pg_config` reports no profile flags;
- the component list in `/usr/share/sbom/postgres.cdx.json` against the Dockerfile pins;
- the build: `postgres --version` and `SELECT version()` name Percona Server for PostgreSQL at the
  pinned version, `pg_config --configure` has the options above, pgvector at the pinned
  version, and the x86-64-v3 gate in every executable of a `-v3` image (`UARCH=v3`) and in none of a
  baseline one;
- first start with `POSTGRES_PASSWORD`, `POSTGRES_USER`, `POSTGRES_DB`, `POSTGRES_INITDB_ARGS` and the
  `*_FILE` variants, SCRAM password verification, locale and collation import, `PGDATA` ownership;
- `/docker-entrypoint-initdb.d` scripts (`.sql`, `.sh` executable and sourced, `.sql.gz`, `.sql.xz`,
  `.sql.zst`), a failing script, the restart after it and the fresh start that fixes it,
  `docker-ensure-initdb.sh`;
- the refusal of old layouts: a volume at `/var/lib/postgresql/data` and another major's directory;
- `docker stop` (SIGINT, exit 0), restart and recreate on the same volume;
- `CREATE EXTENSION` for `vector`, `pg_trgm` and every other extension in the image, the pgvector
  version, an HNSW index, pg_cron without and with the preload, and a job that runs;
- one container with the four preloads: `CREATE EXTENSION` for pg_cron, pg_stat_monitor, pgaudit,
  pg_tde and pg_repack at the pinned versions; an encrypted `tde_heap` table with a file key provider
  whose plaintext is absent from its relation file; a query in `pg_stat_monitor`; the pgaudit `AUDIT`
  line; `pg_repack -t`; and a wal2json logical slot returning JSON;
- pg_tde WAL encryption: an encrypted table's rows are readable in `pg_wal` while
  `pg_tde.wal_encrypt` is off and not once it is on, and a `pg_tde_basebackup -E` backup starts;
- the read-only runs above, as UID 999 with no capability and as root with the four;
- a data directory initialized by `postgres:19` with text on the default, libc and ICU collations:
  the warning and the failing `CREATE DATABASE` (asserted when the two images' versions differ), and
  the documented fix;
- first start with `PGHOST` set in the environment, `POSTGRES_HOST_AUTH_METHOD=trust`,
  `POSTGRES_INITDB_WALDIR`, `--locale=C.UTF-8` and the builtin provider;
- `gss` and `pam` lines in `pg_hba.conf`, and a server started with `io_method=io_uring` (skipped on a
  host without io_uring and under emulation);
- named time zones from the system tzdata.

Password checks connect over TCP to the container's own address, where `pg_hba.conf` asks for the
password (the loopback is trust, as in the official image), and assert that a wrong password is
refused. The ELF audit of `kit/elf-audit.sh` (which also fails on any RPATH) and the gate refusal of `kit/uarch.sh` (a `-v3` image must refuse an
emulated Nehalem CPU, a baseline image must run) are their own CI steps, not part of `tests.sh`.

## Maintainer and license

Built and maintained by [Vasilii Dementev](https://vasiliidementev.com) at
[Lotus Web Agency](https://lotuswebagency.com). Issues and pull requests:
[github.com/LotusWebAgency/docker-images-postgres](https://github.com/LotusWebAgency/docker-images-postgres).
Security reports: [SECURITY.md](SECURITY.md). Tag lifecycle and rebuild cadence:
[SUPPORT.md](SUPPORT.md).

Packaging in this repository is MIT licensed, see [LICENSE](LICENSE). `docker-entrypoint.sh` and
`docker-ensure-initdb.sh` are forked from [docker-library/postgres](https://github.com/docker-library/postgres)
at commit `5f4fd2610c1a678ef1bc7ec2962e39f32d895387` (`19/trixie`, identical to `19/alpine3.25`), also MIT,
see [LICENSE.docker-postgres](LICENSE.docker-postgres); they are unchanged apart from their header.
PostgreSQL, Percona Server for PostgreSQL (PostgreSQL License), pgvector, pg_cron, pg_tde and the other bundled
software keep their own upstream licenses; their texts are in `/usr/share/licenses/` in the image, and this
repository's own license is `/usr/share/licenses/lotuswebagency-postgres/LICENSE`.
"Percona" is a trademark of Percona LLC, used here only to name the upstream source.

## Related images

The Lotus Web Agency image family on Docker Hub:

| Image | What it does |
|---|---|
| [`lotuswebagency/php`](https://hub.docker.com/r/lotuswebagency/php) — [source](https://github.com/LotusWebAgency/docker-images-php) | PHP 7.0 to 8.5 compiled from source on Wolfi, hardened and signed |
| [`lotuswebagency/mysql-percona`](https://hub.docker.com/r/lotuswebagency/mysql-percona) — [source](https://github.com/LotusWebAgency/docker-images-mysql-percona) | Percona Server for MySQL 8.4 and 9.7 LTS with XtraBackup, compiled from source with PGO and hardened |
| [`lotuswebagency/nginx-nodejs`](https://hub.docker.com/r/lotuswebagency/nginx-nodejs) — [source](https://github.com/LotusWebAgency/docker-images-nginx-nodejs) | Rootless Node.js runtime behind Nginx, with sanitized logs and optional Loki delivery |
| [`lotuswebagency/angie`](https://hub.docker.com/r/lotuswebagency/angie) — [source](https://github.com/LotusWebAgency/docker-images-angie) | Public-facing reverse proxy and TLS terminator: Angie, the nginx fork, with brotli, zstd and cache-purge |
| [`lotuswebagency/nginx`](https://hub.docker.com/r/lotuswebagency/nginx) — [source](https://github.com/LotusWebAgency/docker-images-nginx) | nginx mainline for static sites and SPAs behind that proxy |
| [`lotuswebagency/adminer`](https://hub.docker.com/r/lotuswebagency/adminer) — [source](https://github.com/LotusWebAgency/docker-images-adminer) | Adminer 6 with ten database drivers and native dumps and restores, for reaching the databases above |
| [`lotuswebagency/deploy`](https://hub.docker.com/r/lotuswebagency/deploy) — [source](https://github.com/LotusWebAgency/docker-images-deploy) | Docker CLI, buildx, compose, ssh, rsync and friends for CI and deploy jobs, with an sshd sidecar mode |
| [`lotuswebagency/postgres`](https://hub.docker.com/r/lotuswebagency/postgres) — [source](https://github.com/LotusWebAgency/docker-images-postgres) | Percona Server for PostgreSQL 19 compiled from source on Wolfi, with pgvector, pg_cron and pg_tde, a drop-in for the official image |

Built by [Lotus Web Agency](https://lotuswebagency.com) and [Vasilii Dementev](https://vasiliidementev.com).
