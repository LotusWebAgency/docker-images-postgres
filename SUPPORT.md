# Support and lifecycle

Image: [`lotuswebagency/postgres`](https://hub.docker.com/r/lotuswebagency/postgres).
Platforms: `linux/amd64`, `linux/arm64`. Usage and configuration are in [README.md](README.md).

## Tags

| Tag | Contents |
|---|---|
| `latest`, `19` | PostgreSQL 19. Moves on every merge to `main` and on the weekly rebuild. |
| `19.0.1` | That exact Percona Server for PostgreSQL release (an example), republished in place, with a new digest and the same tag, while that version is current. |
| `latest-v3`, `19-v3`, `19.0.1-v3` | The same builds compiled for x86-64-v3 (amd64) or armv9-a (arm64), for newer CPUs only (see the [README](README.md#tags)). |

Version tags are read out of the built image (`postgres --version`) after the tests and the Trivy
gate. A tag cannot claim a version the image does not run. There is no `-alpine` or other-major tag.

## PostgreSQL 19

| PostgreSQL | First release | Upstream final release |
|---|---|---|
| 19 | 2026-11-19 | 2031-11-19 |

Dates are from the [PostgreSQL versioning policy](https://www.postgresql.org/support/versioning/).
The image does not extend them: plan to move to a newer major before the final release of the one you run.

The image is built from the source of Percona Server for PostgreSQL 19, at the release pinned in the
Dockerfile. It is not affiliated with or endorsed by Percona. PostgreSQL 19 only is built here: for 17 or 18 use
the official image. When a PostgreSQL 20 image is added, `latest` will move to it, so name `19` in
production.

## What "supported" means

A tag is supported while it is being rebuilt. `latest`, `19` and the version tag of the Percona
Server for PostgreSQL release pinned in the Dockerfile are rebuilt weekly (Mondays, about 05:20 UTC) and
on every merge to `main`. Once a commit here pins a newer release, the tag of the old release stops
moving. It stays pullable but gets no further rebuilds or CVE fixes.

There is no long-term support line and no security patch deadline beyond that: the image follows the
Percona release that a release pass pinned, whatever its upstream status.

## Floating packages

The server, contrib and the extensions are compiled from pinned sources and change only in a commit
here. The Wolfi runtime libraries (OpenSSL, ICU, libxml2, glibc and the rest) are unversioned, and the
Wolfi base digest moves whenever a release pass refreshes it. A weekly rebuild takes whatever Wolfi
currently ships, so a tag can pick up new library versions, or move glibc, without a change in this
repository. Nothing publishes unless `tests.sh` and the Trivy gates pass first, but that is a check on
the new build, not a promise of compatibility with your databases. A glibc move can trigger the
collation-version warning described in the
[README](README.md#reusing-an-existing-data-directory).

To stay on one release, pin the version tag. To get the exact bytes you tested, pin the digest:

```dockerfile
FROM lotuswebagency/postgres:19.0.1@sha256:...
```

## Forked entrypoint

`docker-entrypoint.sh` and `docker-ensure-initdb.sh` are forks of the official image's scripts at the
commit recorded in the README. They differ from upstream in their header only. A new upstream commit is
merged by hand in a release pass; until then the image behaves as the fork does.

## Platforms

`linux/amd64` and `linux/arm64` are built from the same Dockerfile and published under the same
tags. The CI gate (`tests.sh`, Trivy) runs against the amd64 build. `linux/arm64` runs a reduced
`tests.sh` (`TESTS=smoke`: contract, first start, pgvector and pg_trgm, the read-only run) under QEMU
emulation, not on native hardware, and Trivy scans amd64 only.

## Patch cadence

| Trigger | What happens |
|---|---|
| Pull request | Build (baseline and `-v3`), `tests.sh`, ELF audit, gate check, Trivy gate. Nothing is published. |
| Merge to `main` | The same, then publish, SBOM, provenance, Cosign signature, and the Docker Hub description sync. |
| Weekly rebuild | The same pipeline with no source change, to pick up new Wolfi libraries. |
| Fixable CRITICAL or HIGH finding | The build fails and nothing is published until it is fixed or accepted with a reason in `.trivyignore`. |

## What is tested

`tests.sh` gates every pull request. The list of checks is in the [README](README.md#tests).

Not covered by automated tests, and so not claimed as verified:

- `linux/arm64` on native hardware, and any arm64 scan in CI.
- Starting on a data directory initialized by any image other than `postgres:19` (the Debian tag).
- A complete [major upgrade](README.md#major-upgrades) from 17 or 18 and the dump-and-restore steps:
  run by hand, not on every build (the refusals of the `pg_upgrade` block are tested).
- Starting on an `-alpine` data directory: not supported, see the [README](README.md#reusing-an-existing-data-directory).
- pg_cron with `cron.use_background_workers=off`.

## Breaking changes

These are public interface: the environment variables in the [README](README.md#configuration),
`PGDATA` and the volume path, port 5432, UID 999, the socket directory `/var/run/postgresql`, the
`/docker-entrypoint-initdb.d` contract and the exit codes of the entrypoint. Changes to them are
called out in the pull request and covered by `tests.sh`.

## Getting help

Open an issue at
[github.com/LotusWebAgency/docker-images-postgres/issues](https://github.com/LotusWebAgency/docker-images-postgres/issues).
Security reports go through [SECURITY.md](SECURITY.md) instead.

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
