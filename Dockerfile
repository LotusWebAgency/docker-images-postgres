# syntax=docker/dockerfile:1.29@sha256:572cebbc2b15e6f84c077742952674889cb63cd5e9b80abdffcbe587b6f19183
# Percona Server for PostgreSQL compiled from source on Wolfi, with contrib, pgvector, pg_cron, pg_tde,
# pg_stat_monitor, pgaudit, pg_repack and wal2json.
# The digest is the family-wide one from kit/wolfi-base.digest; CI verifies its Chainguard signature
# and kit-check fails a different pin. `apk upgrade` below still refreshes packages on every rebuild.
ARG WOLFI_IMAGE=cgr.dev/chainguard/wolfi-base:latest@sha256:dc17cfca41dcfd5aad6efab3e3c74708112ceef2f53f08fb09c9e5db8cb55127

# Sources compiled here; each sha256 is of the tarball at the URL in its build block. Update the
# version and the sha256 in one commit.
# Percona Server for PostgreSQL: the PSP-<version> tag of github.com/percona/postgres. Percona's
# apt Sources index carries no PostgreSQL source and the tarball has no downloads.percona.com URL.
ARG PG_MAJOR=19
ARG PSP_VERSION=19.0.1
ARG PSP_SHA256=0e40b991cb16116152cadc5713223051df1a6506b9d0612b98610d277cae058c
# pgvector is the newest upstream release (1.0.0), newer than the 0.8.7 Percona packages; the
# Percona-owned extensions (pg_tde, pg_stat_monitor) are the versions Percona ships with 19.0.1,
# and the other third-party ones are the newest upstream release that supports 19.
ARG PGVECTOR_VERSION=1.0.0
ARG PGVECTOR_SHA256=4c51677b5620bce4544f06b34e354805ce05662be58927ae6119ce54c4d15952
ARG PG_CRON_VERSION=1.6.8
ARG PG_CRON_SHA256=c19ab9bb35406c60fb51ecda993737c083850abe424acb6c1030439d00a1f8e4
ARG PG_TDE_VERSION=2.3.0
ARG PG_TDE_SHA256=37fb6fabf672a4b387e83e1775c5f56bff2ffeef119fb476da7d01fb6052949b
# pg_tde vendors libkmip as a git submodule, which GitHub's archive leaves empty: the commit is
# the one pg_tde 2.3.0 records for subprojects/libkmip.
ARG LIBKMIP_COMMIT=1bf36d7ecdb868bb28b70e282ac4e38e14fa98af
ARG LIBKMIP_SHA256=fb18ced99c5cf91298b825d520e3eb8ecfb331c5d426533681d6ae3bad4cc121
ARG PG_STAT_MONITOR_VERSION=2.4.1
ARG PG_STAT_MONITOR_SHA256=7241e6dfe10bb6e990ca768ffb955a7352301ec98b772c0b051a8e9297bf7d10
ARG PGAUDIT_VERSION=19.0
ARG PGAUDIT_SHA256=92a54b2c0b62d60f6dfc91fa5e99ca5b74dac327d5e4fee4b100624e9caff9bd
ARG PG_REPACK_VERSION=1.5.3
ARG PG_REPACK_SHA256=9439892c0b7c7575677f61133e5692f3e8cfd5c6688c5db4fb202320c668c745
ARG WAL2JSON_VERSION=2.7
ARG WAL2JSON_SHA256=e6c12d02dc32e4d610dce33ee52ea85a54e12a563e79c4844508b6c061ff07a1
# baseline: x86-64-v2 / armv8-a. v3: x86-64-v3 / armv9-a. Only amd64 v3 refuses to start on an
# older CPU (kit/isa-gate-x86-64-v3.c); arm64 v3 gets SIGILL below Neoverse N2/V2.
ARG UARCH=baseline
# PGO=on trains an instrumented server on core regression and pgbench and compiles the final server
# (and contrib) with that profile. Amd64 only: an arm64 profile would have to be trained under
# QEMU, which is not a valid profile and takes hours. auto (the default) is on for amd64 and off for
# arm64, so one multi-platform build gives each platform what it can have; on fails an arm64 build,
# off skips the training everywhere. Extensions are never profiled. Any other value stops the build
# with "pull access denied" for the image runtime-<value>-<arch>. The value is resolved per platform
# in the stage aliases below and shows up as the com.lotuswebagency.pgo label.
ARG PGO=auto

# --- toolchain ---
# The server installs into /usr/lib/postgresql/${PG_MAJOR} (binaries, libraries, extension modules)
# and /usr/share/postgresql/${PG_MAJOR} (sample config, extension scripts, timezone data): the
# official image's layout, and the only two trees the runtime stage copies. Each extension below is
# one block: fetch-source, then a PGXS `make install`, which picks the kit flags up from the
# server's pg_config.
FROM ${WOLFI_IMAGE} AS toolchain
ARG PG_MAJOR
# GCC_SPEC_FILE switches off Wolfi's default hardening so kit/cflags.sh decides every flag.
ENV GCC_SPEC_FILE=no-hardening.spec COMPILER=gcc \
    PATH=/usr/lib/postgresql/${PG_MAJOR}/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
RUN apk upgrade --no-cache \
    && apk add --no-cache build-base bash curl flex bison perl pkgconf linux-headers binutils file \
        icu-dev openssl-4.0-dev lz4-dev zstd-dev libxml2-dev libxslt-dev e2fsprogs-dev openldap-dev \
        readline-dev zlib-dev meson cmake samurai curl-dev krb5-dev linux-pam-dev liburing-dev numactl-dev \
        tzdata cmd:python3
# A profile only matches the compiler that wrote it.
RUN gcc -v 2>&1 | tail -n 1 > /etc/compiler-release
COPY kit/arch.sh kit/cflags.sh kit/isa-gate-x86-64-v3.c /kit/
COPY build/fetch-source.sh /usr/local/bin/fetch-source

# --- PGO profile ---
# Only the profile leaves the training stage. pgo-guard fails an arm64 build with PGO=on before
# anything compiles; BuildKit runs it in parallel with the training.
FROM ${WOLFI_IMAGE} AS pgo-guard
ARG TARGETARCH
RUN [ "$TARGETARCH" = amd64 ] \
    || { echo "PGO=on trains natively and is amd64 only, got TARGETARCH=$TARGETARCH" >&2; exit 1; }; \
    touch /amd64

# The instrumented build and the final build compile /src/postgres in the same directories, which
# is how gcc finds each object's counters in /pgo again.
FROM toolchain AS pgo-train
ARG PG_MAJOR
ARG PSP_VERSION
ARG PSP_SHA256
ARG UARCH
RUN --mount=type=bind,source=build/server.sh,target=/usr/local/lib/build/server.sh \
    set -eux; \
    [ "${PSP_VERSION%%.*}" = "$PG_MAJOR" ]; \
    fetch-source postgres "https://codeload.github.com/percona/postgres/tar.gz/refs/tags/PSP-${PSP_VERSION}" "$PSP_SHA256"; \
    mkdir /pgo; \
    sh /usr/local/lib/build/server.sh generate
RUN --network=none --mount=type=tmpfs,target=/pgdata,size=8g \
    --mount=type=bind,source=build/pgo-train.sh,target=/pgo-train.sh \
    sh /pgo-train.sh

FROM scratch AS pgo-profile
COPY --from=pgo-guard /amd64 /pgo/.amd64
COPY --from=pgo-train /pgo/ /pgo/
COPY --from=pgo-train /etc/compiler-release /pgo/.compiler-release
FROM ${WOLFI_IMAGE} AS pgo-none
RUN mkdir /pgo

# PGO and TARGETARCH pick the profile (or none) for each platform of a multi-platform build.
FROM pgo-profile AS pgo-on-amd64
FROM pgo-profile AS pgo-on-arm64
FROM pgo-none AS pgo-off-amd64
FROM pgo-none AS pgo-off-arm64
FROM pgo-profile AS pgo-auto-amd64
FROM pgo-none AS pgo-auto-arm64
FROM pgo-${PGO}-${TARGETARCH} AS pgo-data

# --- builder ---
FROM toolchain AS build
ARG PG_MAJOR
ARG PSP_VERSION
ARG PSP_SHA256
ARG PGVECTOR_VERSION
ARG PGVECTOR_SHA256
ARG PG_CRON_VERSION
ARG PG_CRON_SHA256
ARG PG_TDE_VERSION
ARG PG_TDE_SHA256
ARG LIBKMIP_COMMIT
ARG LIBKMIP_SHA256
ARG PG_STAT_MONITOR_VERSION
ARG PG_STAT_MONITOR_SHA256
ARG PGAUDIT_VERSION
ARG PGAUDIT_SHA256
ARG PG_REPACK_VERSION
ARG PG_REPACK_SHA256
ARG WAL2JSON_VERSION
ARG WAL2JSON_SHA256
ARG UARCH
COPY --from=pgo-data /pgo /pgo

# --- Percona Server for PostgreSQL and contrib ---
# build/server.sh does the configure, compile and install (see there for the flags). Shared
# libraries live under the prefix and the loader finds them through ld.so.conf (final stage), so no
# binary carries an RPATH. A profile in /pgo (the .amd64 marker, only the training stage's output
# has it) means the compile uses it.
RUN --mount=type=bind,source=build/server.sh,target=/usr/local/lib/build/server.sh \
    set -eux; \
    [ "${PSP_VERSION%%.*}" = "$PG_MAJOR" ]; \
    if [ -e /pgo/.amd64 ]; then \
      mode=use; \
      cmp -s /pgo/.compiler-release /etc/compiler-release \
        || { echo "PGO profile from another compiler: $(cat /pgo/.compiler-release) vs $(cat /etc/compiler-release)" >&2; exit 1; }; \
    else \
      mode=off; \
    fi; \
    fetch-source postgres "https://codeload.github.com/percona/postgres/tar.gz/refs/tags/PSP-${PSP_VERSION}" "$PSP_SHA256"; \
    sh /usr/local/lib/build/server.sh "$mode"; \
    install -D -m 644 /src/postgres/COPYRIGHT /out/licenses/postgresql/COPYRIGHT; \
    rm -rf /src/postgres; \
    mkdir -p /etc/ld.so.conf.d; echo "/usr/lib/postgresql/${PG_MAJOR}/lib" > /etc/ld.so.conf.d/postgresql.conf; ldconfig; \
    postgres --version

# --- pgvector ---
# OPTFLAGS is emptied because the Makefile defaults to -march=native.
RUN set -eux; \
    fetch-source pgvector "https://github.com/pgvector/pgvector/archive/refs/tags/v${PGVECTOR_VERSION}.tar.gz" "$PGVECTOR_SHA256"; \
    make -C /src/pgvector OPTFLAGS= -j"$(nproc)"; \
    make -C /src/pgvector OPTFLAGS= install; \
    install -D -m 644 /src/pgvector/LICENSE /out/licenses/pgvector/LICENSE; \
    rm -rf /src/pgvector

# --- pg_cron ---
RUN set -eux; \
    fetch-source pg_cron "https://github.com/citusdata/pg_cron/archive/refs/tags/v${PG_CRON_VERSION}.tar.gz" "$PG_CRON_SHA256"; \
    make -C /src/pg_cron -j"$(nproc)"; \
    make -C /src/pg_cron install; \
    install -D -m 644 /src/pg_cron/LICENSE /out/licenses/pg_cron/LICENSE; \
    rm -rf /src/pg_cron

# --- pg_tde ---
# Meson (its shsplit helper needs python3, hence cmd:python3), with libkmip built as a CMake
# subproject. The C and C++ flags come from the kit; the linker flags come from the server's
# pg_config (hardening, and the amd64 v3 gate in the nine pg_tde_* executables). Two of them set an
# RPATH to the libdir, which the ld.so.conf entry makes unnecessary, so those lines are dropped.
# At run time it needs libcurl (Vault and KMIP key providers) and libstdc++.
RUN set -eux; \
    fetch-source pg_tde "https://github.com/percona/pg_tde/archive/refs/tags/${PG_TDE_VERSION}.tar.gz" "$PG_TDE_SHA256"; \
    fetch-source pg_tde/subprojects/libkmip "https://github.com/Percona-Lab/libkmip/archive/${LIBKMIP_COMMIT}.tar.gz" "$LIBKMIP_SHA256"; \
    cd /src/pg_tde; \
    [ "$(grep -c 'install_rpath: libdir,' meson.build)" = 2 ]; \
    sed -i '/install_rpath: libdir,/d' meson.build; \
    CFLAGS="$(/kit/cflags.sh "$UARCH" c)" CXXFLAGS="$(/kit/cflags.sh "$UARCH" cxx)" \
    meson setup /tmp/pg_tde-build --buildtype=plain -Dpg_config=/usr/lib/postgresql/${PG_MAJOR}/bin/pg_config; \
    meson compile -C /tmp/pg_tde-build -j "$(nproc)"; \
    meson install -C /tmp/pg_tde-build; \
    install -D -m 644 /src/pg_tde/COPYRIGHT /out/licenses/pg_tde/COPYRIGHT; \
    install -D -m 644 /src/pg_tde/subprojects/libkmip/LICENSE /out/licenses/pg_tde/libkmip/LICENSE; \
    rm -rf /src/pg_tde /tmp/pg_tde-build

# --- pg_stat_monitor ---
RUN set -eux; \
    fetch-source pg_stat_monitor "https://github.com/percona/pg_stat_monitor/archive/refs/tags/${PG_STAT_MONITOR_VERSION}.tar.gz" "$PG_STAT_MONITOR_SHA256"; \
    make -C /src/pg_stat_monitor USE_PGXS=1 -j"$(nproc)"; \
    make -C /src/pg_stat_monitor USE_PGXS=1 install; \
    install -D -m 644 /src/pg_stat_monitor/LICENSE /out/licenses/pg_stat_monitor/LICENSE; \
    rm -rf /src/pg_stat_monitor

# --- pgaudit ---
RUN set -eux; \
    fetch-source pgaudit "https://github.com/pgaudit/pgaudit/archive/refs/tags/${PGAUDIT_VERSION}.tar.gz" "$PGAUDIT_SHA256"; \
    make -C /src/pgaudit USE_PGXS=1 -j"$(nproc)"; \
    make -C /src/pgaudit USE_PGXS=1 install; \
    install -D -m 644 /src/pgaudit/LICENSE /out/licenses/pgaudit/LICENSE; \
    rm -rf /src/pgaudit

# --- pg_repack ---
# The server extension and the pg_repack client; PGXS links the client with the server's
# LDFLAGS_EX, so the amd64 v3 gate is in it.
RUN set -eux; \
    fetch-source pg_repack "https://github.com/reorg/pg_repack/archive/refs/tags/ver_${PG_REPACK_VERSION}.tar.gz" "$PG_REPACK_SHA256"; \
    make -C /src/pg_repack -j"$(nproc)"; \
    make -C /src/pg_repack install; \
    install -D -m 644 /src/pg_repack/COPYRIGHT /out/licenses/pg_repack/COPYRIGHT; \
    rm -rf /src/pg_repack

# --- wal2json ---
RUN set -eux; \
    fetch-source wal2json "https://github.com/eulerto/wal2json/archive/refs/tags/wal2json_${WAL2JSON_VERSION%.*}_${WAL2JSON_VERSION#*.}.tar.gz" "$WAL2JSON_SHA256"; \
    make -C /src/wal2json -j"$(nproc)"; \
    make -C /src/wal2json install; \
    install -D -m 644 /src/wal2json/LICENSE /out/licenses/wal2json/LICENSE; \
    rm -rf /src/wal2json

# --- component list ---
# What was compiled here, for the SBOM attestation (build/sbom.sh).
RUN --mount=type=bind,source=build/sbom.sh,target=/usr/local/lib/build/sbom.sh \
    sh /usr/local/lib/build/sbom.sh /out/sbom/postgres.cdx.json

# --- install tree ---
# Headers, PGXS and static libraries are for building extensions, not for running them. runtime-dependencies
# lists every library the tree needs as `so:` names for `apk add`, minus the ones it ships itself.
RUN set -eux; \
    cd /usr/lib/postgresql/${PG_MAJOR}; \
    rm -rf include lib/pkgconfig lib/pgxs; \
    find . -name '*.a' -delete; \
    find . -type f -exec file '{}' + | sed -n 's/^\(.*\):[[:space:]]*ELF .*/\1/p' > /tmp/elf; \
    xargs strip --strip-unneeded < /tmp/elf; \
    xargs -n 50 readelf -d < /tmp/elf 2>/dev/null | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p' | sort -u > /tmp/needed; \
    ls lib | sort -u > /tmp/shipped; \
    mkdir -p /out; \
    grep -vxFf /tmp/shipped /tmp/needed | sed 's/^/so:/' > /out/runtime-dependencies; \
    cat /out/runtime-dependencies

FROM ${WOLFI_IMAGE} AS runtime
ARG WOLFI_IMAGE
ARG PG_MAJOR
ARG PSP_VERSION
ARG UARCH
LABEL org.opencontainers.image.title="postgres" \
      org.opencontainers.image.description="PostgreSQL 19 built from Percona Server for PostgreSQL source on Wolfi, with pgvector, pg_cron, pg_tde, pg_stat_monitor, pgaudit, pg_repack, wal2json and contrib; a drop-in for the official postgres image." \
      org.opencontainers.image.vendor="Lotus Web Agency" \
      org.opencontainers.image.licenses="MIT AND PostgreSQL AND BSD-3-Clause AND Apache-2.0" \
      org.opencontainers.image.base.name="${WOLFI_IMAGE%%@*}" \
      org.opencontainers.image.base.digest="${WOLFI_IMAGE##*@}" \
      com.lotuswebagency.uarch="${UARCH}"

# The libraries come from the builder's runtime-dependencies. posix-libc-utils-bin has `locale`,
# which initdb needs to import the libc collations into pg_collation (without it initdb warns "no
# usable system locales were found"), and `getent`, which the entrypoint calls. gosu drops root to
# postgres, as in the official image. xz and zstd serve *.sql.xz / *.sql.zst. tzdata is the server's
# time zone database (--with-system-tzdata): without it every named zone fails.
RUN --mount=type=bind,from=build,source=/out/runtime-dependencies,target=/run/runtime-dependencies \
    apk upgrade --no-cache \
    && apk add --no-cache $(cat /run/runtime-dependencies) \
        tzdata glibc-locale-en posix-libc-utils-bin \
        gosu bash xz zstd

# Same user and directories as the official Debian image (999:999; the -alpine one is 70).
RUN addgroup -g 999 -S postgres \
    && adduser -u 999 -S -D -G postgres -H -h /var/lib/postgresql -s /bin/bash postgres \
    && install -d -o postgres -g postgres -m 1777 /var/lib/postgresql \
    && install -d -o postgres -g postgres -m 3777 /run/postgresql \
    && mkdir /docker-entrypoint-initdb.d

# The server tree from the builder, at the official image's paths: the versioned bin directory
# (pg_upgrade --bindir) and the sample config that users copy out. The libraries sit under the
# prefix and are found through ld.so.conf, so no binary carries an RPATH. listen_addresses = '*'
# in the sample is what initdb copies into every new data directory.
COPY --from=build /usr/lib/postgresql/${PG_MAJOR} /usr/lib/postgresql/${PG_MAJOR}
COPY --from=build /usr/share/postgresql/${PG_MAJOR} /usr/share/postgresql/${PG_MAJOR}
COPY --from=build /out/licenses /usr/share/licenses
COPY --from=build /out/sbom /usr/share/sbom
RUN mkdir -p /etc/ld.so.conf.d \
    && echo "/usr/lib/postgresql/${PG_MAJOR}/lib" > /etc/ld.so.conf.d/postgresql.conf \
    && ldconfig \
    && sed -ri "s!^#?(listen_addresses)\s*=\s*\S+.*!\1 = '*'!" /usr/share/postgresql/${PG_MAJOR}/postgresql.conf.sample \
    && grep -F "listen_addresses = '*'" /usr/share/postgresql/${PG_MAJOR}/postgresql.conf.sample \
    && ln -s ${PG_MAJOR}/postgresql.conf.sample /usr/share/postgresql/postgresql.conf.sample

# The client tools the earlier Wolfi-package image had in /usr/bin (scripts that call /usr/bin/psql,
# pg_dump and so on), as links to the PG bindir; a name that already exists there is left alone.
RUN b=/usr/lib/postgresql/${PG_MAJOR}/bin; \
    for t in psql pg_dump pg_dumpall pg_restore pg_isready createdb dropdb createuser dropuser \
        vacuumdb reindexdb clusterdb pg_basebackup pgbench; do \
        test -x "$b/$t" || exit 1; \
        [ -e "/usr/bin/$t" ] || ln -s "$b/$t" "/usr/bin/$t"; \
    done

# PG_VERSION is the PostgreSQL release the server is built on, as the official -alpine images set it.
ENV LANG=en_US.utf8 \
    PG_MAJOR=19 \
    PG_VERSION=${PSP_VERSION%.*} \
    PGDATA=/var/lib/postgresql/19/docker \
    PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/usr/lib/postgresql/19/bin

COPY docker-entrypoint.sh docker-ensure-initdb.sh /usr/local/bin/
RUN ln -sT docker-ensure-initdb.sh /usr/local/bin/docker-enforce-initdb.sh \
    && postgres --version

COPY LICENSE.docker-postgres /usr/share/licenses/docker-postgres/LICENSE
COPY LICENSE /usr/share/licenses/lotuswebagency-postgres/LICENSE

# Last: strips setuid/setgid bits and the busybox applets this image has no use for.
RUN --mount=type=bind,source=kit/harden.sh,target=/run/harden.sh sh /run/harden.sh

# Last, so a kit bump does not bust the layers above. Passed by CI and by hand; tests.sh checks it
# against kit/KIT_REF.
ARG KIT_REF
LABEL com.lotuswebagency.kit-ref="${KIT_REF}"

VOLUME /var/lib/postgresql
ENTRYPOINT ["docker-entrypoint.sh"]
STOPSIGNAL SIGINT
EXPOSE 5432
CMD ["postgres"]

# The PGO label states what this platform's build used, so it needs the same per-platform choice as
# pgo-data; a label cannot take its value from another stage. The last stage is the image.
FROM runtime AS runtime-pgo-on
LABEL com.lotuswebagency.pgo="on"
FROM runtime AS runtime-pgo-off
LABEL com.lotuswebagency.pgo="off"

FROM runtime-pgo-on AS runtime-on-amd64
FROM runtime-pgo-on AS runtime-on-arm64
FROM runtime-pgo-off AS runtime-off-amd64
FROM runtime-pgo-off AS runtime-off-arm64
FROM runtime-pgo-on AS runtime-auto-amd64
FROM runtime-pgo-off AS runtime-auto-arm64
FROM runtime-${PGO}-${TARGETARCH}
