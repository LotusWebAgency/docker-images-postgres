# lotuswebagency/postgres

**PostgreSQL 19 built from Percona Server for PostgreSQL source on Wolfi, a drop-in for the official
`postgres:19` image, with pgvector, pg_tde, pgaudit and more.** Not affiliated with or endorsed by Percona.

Same environment variables, same `/docker-entrypoint-initdb.d`, same data directory, same UID 999,
same stop signal. Swap the image name and keep the rest of your compose file. A data directory made
by `postgres:19` starts as it is, and the tests prove it on every build.

- **Drop-in.** `POSTGRES_*` and `*_FILE`, `PGDATA=/var/lib/postgresql/19/docker`,
  `VOLUME /var/lib/postgresql`, port 5432, `STOPSIGNAL SIGINT`. The entrypoint is the official one,
  forked (MIT).
- **From source.** Percona Server for PostgreSQL 19.0.1 compiled here from a sha256-pinned source
  tarball with the kit's hardening flags, plus contrib and the extensions below.
  `SELECT version()` reports `PostgreSQL 19.0 - Percona Server for PostgreSQL 19.0.1`.
- **PGO on amd64.** The server, contrib, libpq and the client tools are compiled with a profile
  trained during the build on the core regression suite and `pgbench`; extensions are not profiled.
  arm64 is built without PGO. In the repository's `tests/bench.sh` runs (16 clients, CPU-bound) the
  baseline PGO build did 31% more transactions per second than the plain one on pgbench select-only,
  a workload the training repeats, and 9.7% more on sysbench read-write, which it does not; `-v3`
  added little. The label `com.lotuswebagency.pgo` says `on` or `off`.
- **Extensions.** Compiled from sha256-pinned sources, none preloaded by default, as upstream:

  | Extension | Version | Preload |
  |---|---|---|
  | pgvector | 1.0.0 (newer than Percona's packaged 0.8.7: newest upstream release) | no |
  | pg_cron | 1.6.8 | yes |
  | pg_tde | 2.3.0 | yes, and a key provider |
  | pg_stat_monitor | 2.4.1 | yes |
  | pgaudit | 19.0 | yes |
  | pg_repack | 1.5.3, with the `pg_repack` client | no |
  | wal2json | 2.7 (`output_plugin_libraries`) | no |

  Plus about forty contrib extensions (`pg_trgm`, `pgcrypto`, `hstore`, `pg_stat_statements`,
  `postgres_fdw`).
- **Hardened.** No setuid or setgid files, no apt, a smaller userland. Tested with `--read-only` and
  `--cap-drop ALL`, as UID 999 with no capability, or as root with four.
- **Verifiable.** Cosign-signed, with an SBOM and SLSA provenance. Trivy gates publishing on fixable
  HIGH and CRITICAL findings in the Wolfi packages only: it cannot see the server or the extensions
  compiled here (their versions are in the SBOM and their advisories are followed by hand, see
  [SECURITY.md](https://github.com/LotusWebAgency/docker-images-postgres/blob/main/SECURITY.md)).
  Rebuilt weekly on a digest-pinned Wolfi base. `linux/amd64` and `linux/arm64`.
- **Smaller.** About 130 MB, against about 480 MB for the Debian image.

[GitHub](https://github.com/LotusWebAgency/docker-images-postgres) ·
[Full documentation](https://github.com/LotusWebAgency/docker-images-postgres#readme) ·
[Lotus Web Agency](https://lotuswebagency.com/)

## Quick start

```sh
docker run -d --name db \
  -e POSTGRES_PASSWORD=change-me \
  -v pgdata:/var/lib/postgresql \
  -p 127.0.0.1:5432:5432 \
  --shm-size=1g --stop-timeout=120 \
  lotuswebagency/postgres:19

docker exec -it db psql -U postgres -c 'CREATE EXTENSION vector'
```

Mount the volume at `/var/lib/postgresql`, not at `.../data`: the data lives in
`/var/lib/postgresql/19/docker`, as in the official image since 18.

Docker's 64 MB `/dev/shm` is too small for a parallel HNSW index build with a larger
`maintenance_work_mem` (`--shm-size`), and its 10-second stop timeout can cut off a shutdown checkpoint
(`--stop-timeout`). If an init script fails or the first start is killed, the next start serves the
half-initialized data: remove the volume and start again. Healthchecks use
`pg_isready -h 127.0.0.1`, so that the init-time server does not count as ready.

## Tags

| Tag | Contents |
|---|---|
| `latest`, `19` | PostgreSQL 19. Moves on every merge to `main` and on the weekly rebuild. |
| `19.0.1` | That exact Percona Server for PostgreSQL release (an example), republished in place while it is current. |
| `latest-v3`, `19-v3`, `19.0.1-v3` | The same builds compiled for x86-64-v3 (amd64) or armv9-a (arm64). |

PostgreSQL 19 only; there is no `-alpine` or `-trixie` variant. Version tags are read out of the built
image after the tests and the Trivy gate. Pin the version tag or a digest for fixed bytes.

**The `-v3` tags are for newer CPUs only.** On amd64 they need x86-64-v3 (AVX2, BMI1/2, FMA); on an
older CPU every executable exits with status 127 and a message. On arm64 they need armv9-a (Neoverse
N2/V2 or newer) and an older core fails with `SIGILL`. When in doubt, use the baseline tags.

## Preloading extensions

pg_cron, pg_stat_monitor, pgaudit and pg_tde load at server start, so they are off until you ask:

```sh
docker run -d --name db -e POSTGRES_PASSWORD=change-me -v pgdata:/var/lib/postgresql \
  lotuswebagency/postgres:19 \
  -c shared_preload_libraries=pg_cron,pg_stat_monitor,pgaudit,pg_tde \
  -c cron.database_name=postgres \
  -c cron.use_background_workers=on
```

```sql
CREATE EXTENSION pg_cron;
SELECT cron.schedule('nightly-vacuum', '0 3 * * *', 'VACUUM');
```

pg_tde also needs a key provider before its first encrypted table (`USING tde_heap`), and leaves the
WAL in plaintext until `pg_tde.wal_encrypt` is on: see
[pg_tde](https://github.com/LotusWebAgency/docker-images-postgres#pg_tde). wal2json needs
`-c wal_level=logical -c output_plugin_libraries=wal2json`. The
[full documentation](https://github.com/LotusWebAgency/docker-images-postgres#extensions) has examples for each.

## Coming from `postgres:19`

- **Same UID 999** as the Debian tags. The `-alpine` tags use UID 70: started as root, the entrypoint
  chowns an Alpine data directory for you; with `--user 999:999` or without the `CHOWN` capability,
  `chown -R 999:999` it first. Alpine's musl sorts text differently from glibc, so `REINDEX` after
  moving.
- **Collation-version warning.** `postgres:19` is Debian 13 (glibc 2.41); this image currently has
  glibc 2.44, and ICU differs too. On a database moved from the official image you may see
  `database "..." has a collation version mismatch`, and `CREATE DATABASE` fails until `template1` is
  refreshed. Rebuild the indexes first (`docker exec db reindexdb -U postgres --all`), then in every
  database including `template1` run `ALTER COLLATION ... REFRESH VERSION` for each outdated libc or
  ICU collation and `ALTER DATABASE ... REFRESH COLLATION VERSION`: the
  [script is in the README](https://github.com/LotusWebAgency/docker-images-postgres#reusing-an-existing-data-directory).
  A later rebuild that moves glibc or ICU can bring the warning back.
- **No LLVM JIT** (the server is built without it, `jit` is off), **no NLS** (messages are English
  only), no systemd, SELinux or DTrace support, **no `nss_wrapper`** (use `--user 999:999`, not an
  arbitrary UID, for the first start), and no apt: a `FROM postgres` Dockerfile that runs
  `apt-get install` does not port, and neither does `apk add` of a Wolfi extension (it installs under
  Wolfi's PostgreSQL prefix). GSSAPI, PAM, liburing, libcurl, libnuma, ICU, LDAP and the system tzdata
  are built in, as in the official image; `io_method=io_uring` needs a seccomp profile that allows
  io_uring (Docker's default blocks it).
- **Major upgrades** (from 17 or 18) are dump and restore (`pg_dumpall | psql`), or `pg_upgrade` with
  Debian's binaries in the `postgres:19` image and then this image on the result
  ([steps](https://github.com/LotusWebAgency/docker-images-postgres#major-upgrades)).

The full list of differences and the upgrade steps are in the
[README](https://github.com/LotusWebAgency/docker-images-postgres#coming-from-postgres19).

## Hardened run

```sh
docker run -d --name db --user 999:999 \
  --read-only --cap-drop ALL --security-opt no-new-privileges \
  --tmpfs /var/run/postgresql:rw,nosuid,nodev,noexec,uid=999,gid=999,mode=3777 \
  -v pgdata:/var/lib/postgresql \
  -e POSTGRES_PASSWORD=change-me \
  lotuswebagency/postgres:19
```

Started as root instead, add `CHOWN`, `DAC_READ_SEARCH`, `SETUID` and `SETGID`. The writable paths are
the data volume and a tmpfs at `/var/run/postgresql`.

Issues and pull requests: [GitHub](https://github.com/LotusWebAgency/docker-images-postgres). Security reports:
[SECURITY.md](https://github.com/LotusWebAgency/docker-images-postgres/blob/main/SECURITY.md). Packaging is MIT
licensed; PostgreSQL, pgvector, pg_cron and the entrypoint scripts forked from
[docker-library/postgres](https://github.com/docker-library/postgres) keep their own licenses.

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
