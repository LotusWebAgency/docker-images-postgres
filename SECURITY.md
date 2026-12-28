# Security policy

## Reporting a vulnerability

Report privately, not in a public issue, to `security@lotuswebagency.com`.

Useful in a report: the tag or digest, the CVE or a reproduction, and what an attacker gets.
If you have a fix, a pull request is welcome, but send the report first.

No response-time guarantee is made. A fix ships as a rebuild of the current tags, so
`docker pull` is the upgrade path. Tag lifecycle and rebuild cadence: [SUPPORT.md](SUPPORT.md).

## What is automated

Every build (pull request, merge to `main`, weekly rebuild) runs the shared pipeline in
[LotusWebAgency/docker-images-workflows](https://github.com/LotusWebAgency/docker-images-workflows):

- `tests.sh` runs against the built image. Publishing waits for it.
- A Trivy scan fails the build on any fixable CRITICAL or HIGH finding in the image's Wolfi
  packages before an image can be published (see [Boundaries](#boundaries) for what it cannot see).
  Two further gates fail on any finding in CISA's Known Exploited Vulnerabilities catalog, fixable or
  not, and on AGPL-licensed packages. Findings accepted rather than fixed are recorded in a root
  `.trivyignore` with a reason and an expiry date. None are accepted at the moment.
- `kit/elf-audit.sh` audits every ELF file in the image: the server, the client tools and the
  extensions must be PIE with full RELRO, BIND_NOW, a non-executable stack and CET (and BTI or PAC on
  arm64), with no RPATH; it also fails on setuid or setgid files.
- `kit/uarch.sh` checks that a `-v3` image refuses to run on a CPU without x86-64-v3 and that a
  baseline image runs.
- Before the build, a `verify-base` job checks the Cosign signature of the pinned Wolfi base
  digest against Chainguard's release workflow identity. A kit check fails the build when the
  vendored build kit differs from the commit in `kit/KIT_REF`.
- Pull requests build, test and scan without publishing. Only a merge to `main` publishes.
- Published digests carry an SBOM, max-mode SLSA provenance and a keyless Cosign signature.

Verify what you pulled:

```sh
# The signing identity is the shared build workflow; the other flags tie it to this repo's main branch.
cosign verify \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  --certificate-identity-regexp '^https://github\.com/LotusWebAgency/docker-images-workflows/\.github/workflows/build-image\.yml@' \
  --certificate-github-workflow-repository LotusWebAgency/docker-images-postgres \
  --certificate-github-workflow-ref refs/heads/main \
  lotuswebagency/postgres:latest
```

The Wolfi base is pinned by digest and refreshed by hand in release passes. The server, contrib
and the extensions (pgvector, pg_cron, pg_tde, pg_stat_monitor, pgaudit, pg_repack, wal2json) are
compiled from sha256-pinned sources and change only in a commit here. The weekly rebuild runs
`apk upgrade` and picks up new Wolfi runtime libraries (OpenSSL, ICU, libxml2 and so on) and glibc,
which float within their majors. Pin the version tag or a digest if you need fixed bytes.

## Controls in the image

- The server runs as UID and GID 999 (`postgres`). The entrypoint starts as root only to fix
  ownership and drops with `gosu`; started with `--user 999:999` it never holds a privilege.
- No setuid or setgid files; the tests and the ELF audit check it.
- A read-only root filesystem is supported with a tmpfs at `/var/run/postgresql` and the data on a
  volume. The tests run with `--read-only --cap-drop ALL`, `no-new-privileges` and a PID limit, as
  UID 999 with no capability and as root with `CHOWN`, `DAC_READ_SEARCH`, `SETUID` and `SETGID`.
  [Hardened runs](README.md#hardened-runs) has the settings.
- New data directories use SCRAM-SHA-256 for password connections from outside the container, as the
  official image does. Connections over the loopback and the unix socket inside the container are
  `trust` in the `pg_hba.conf` that `initdb` writes, exactly as in the official image: anyone who can
  run a command in the container can open a superuser session.
- Busybox applets with no job in a database image (`nc`, `wget`, `telnet`, `mount`, `login`,
  `passwd` and similar) are removed. The binary still contains them, so this is defense in depth,
  not a boundary.
- Nothing is preloaded: pg_cron (runs SQL on a schedule), pg_stat_monitor, pgaudit and pg_tde are off
  until you set `shared_preload_libraries`.

## Boundaries

- **Trivy does not see what is compiled here.** It matches package databases, so it covers the Wolfi
  apk packages only, not the server and contrib, pgvector, pg_cron, pg_tde, libkmip, pg_stat_monitor,
  pgaudit, pg_repack or wal2json: a green scan says nothing about them. We follow their advisories by
  hand in release passes ([PostgreSQL security releases](https://www.postgresql.org/support/security/),
  [Percona's release notes](https://docs.percona.com/postgresql/) and each extension's upstream
  releases) and ship a fix as a new pin. Their versions and source hashes are listed in
  `/usr/share/sbom/postgres.cdx.json`, which the published SBOM includes.
- **The server is built from Percona's source, not from a distribution package.** Percona Server for
  PostgreSQL 19.0.1 (the `PSP-19.0.1` tag of `percona/postgres`), contrib and the extensions are
  compiled here with the kit's flags; the libraries they link (OpenSSL, ICU, libxml2, LDAP and so on)
  and `gosu` come from Wolfi packages with Wolfi's flags. The ELF audit fails on any finding in the
  compiled files and only reports those in Wolfi-packaged ones (the statically linked `gosu` is not
  PIE).
- **The source pin is a GitHub tag tarball.** Percona's apt `Sources` index carries no PostgreSQL
  source, so the tarball is the GitHub archive of the `PSP-19.0.1` tag, verified by sha256 at build
  time. A moved tag changes the archive and fails the build. The hash is also that of GitHub's
  generated archive: if GitHub regenerates it, the build fails the hash check (it fails closed) and
  the pin has to be re-verified against the tag's commit before the new hash is accepted.
- **No LLVM JIT.** The server is built without it and the image has no LLVM.
- **`trust` on `127.0.0.1`.** See above. With `--network host` the loopback is the host's, so any
  local user of the host can open a superuser session, as with the official image.
  Do not publish port 5432 on a public interface; publish it on `127.0.0.1` or keep it on a private
  network.
- **Not covered by automated tests:** `linux/arm64` on native hardware, and pg_cron with
  `cron.use_background_workers=off`.
- **The entrypoint scripts are a fork.** They follow
  [docker-library/postgres](https://github.com/docker-library/postgres) at one commit (see the README)
  and are not updated automatically; upstream changes are merged by hand in release passes.

## Scope

In scope: anything shipped from this repository and anything in a published
`lotuswebagency/postgres` image.

Out of scope:

- Vulnerabilities in upstream projects that are only built here (PostgreSQL and Percona's patches,
  pgvector, pg_cron, pg_tde, pg_stat_monitor, pgaudit, pg_repack, wal2json, Wolfi packages). Report those upstream, and tell us so we can pin or patch around them.
- Findings that need an already-compromised host or Docker daemon.
- Your own schema, queries, extensions and `pg_hba.conf` changes.
- Exposing port 5432 to the internet.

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
