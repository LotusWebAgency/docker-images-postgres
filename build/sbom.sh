#!/bin/sh
# sbom.sh OUT: writes a CycloneDX list of everything compiled from source. No package database
# knows these, so without it they are missing from the image's SBOM attestation (the generator
# reads *.cdx.json files in the image). Versions and hashes are the Dockerfile's pins, read from
# the environment.
set -eu
out="${1:?usage: sbom.sh OUT}"
base="${PSP_VERSION%.*}"
# component TYPE NAME VERSION PURL CPE LICENSE URL SHA256
component() {
  cpe=
  [ -z "$5" ] || cpe="\"cpe\": \"$5\", "
  url=
  [ -z "$7" ] || url=", \"externalReferences\": [{\"type\": \"distribution\", \"url\": \"$7\", \"hashes\": [{\"alg\": \"SHA-256\", \"content\": \"$8\"}]}]"
  printf '    {"type": "%s", "name": "%s", "version": "%s", "purl": "%s", %s"licenses": [{"expression": "%s"}]%s}' \
    "$1" "$2" "$3" "$4" "$cpe" "$6" "$url"
}
github=https://github.com
mkdir -p "$(dirname "$out")"
{
  printf '{\n  "bomFormat": "CycloneDX",\n  "specVersion": "1.6",\n  "version": 1,\n  "components": [\n'
  component application postgresql "$base" "pkg:generic/postgresql@$base" \
    "cpe:2.3:a:postgresql:postgresql:$base:*:*:*:*:*:*:*" PostgreSQL "" ""
  printf ',\n'
  component application percona-server-postgresql "$PSP_VERSION" "pkg:github/percona/postgres@PSP-$PSP_VERSION" "" PostgreSQL \
    "https://codeload.github.com/percona/postgres/tar.gz/refs/tags/PSP-$PSP_VERSION" "$PSP_SHA256"
  printf ',\n'
  component library pgvector "$PGVECTOR_VERSION" "pkg:github/pgvector/pgvector@v$PGVECTOR_VERSION" "" PostgreSQL \
    "$github/pgvector/pgvector/archive/refs/tags/v$PGVECTOR_VERSION.tar.gz" "$PGVECTOR_SHA256"
  printf ',\n'
  component library pg_cron "$PG_CRON_VERSION" "pkg:github/citusdata/pg_cron@v$PG_CRON_VERSION" "" PostgreSQL \
    "$github/citusdata/pg_cron/archive/refs/tags/v$PG_CRON_VERSION.tar.gz" "$PG_CRON_SHA256"
  printf ',\n'
  component library pg_tde "$PG_TDE_VERSION" "pkg:github/percona/pg_tde@$PG_TDE_VERSION" "" PostgreSQL \
    "$github/percona/pg_tde/archive/refs/tags/$PG_TDE_VERSION.tar.gz" "$PG_TDE_SHA256"
  printf ',\n'
  component library libkmip "$LIBKMIP_COMMIT" "pkg:github/Percona-Lab/libkmip@$LIBKMIP_COMMIT" "" "Apache-2.0 OR BSD-3-Clause" \
    "$github/Percona-Lab/libkmip/archive/$LIBKMIP_COMMIT.tar.gz" "$LIBKMIP_SHA256"
  printf ',\n'
  component library pg_stat_monitor "$PG_STAT_MONITOR_VERSION" "pkg:github/percona/pg_stat_monitor@$PG_STAT_MONITOR_VERSION" "" PostgreSQL \
    "$github/percona/pg_stat_monitor/archive/refs/tags/$PG_STAT_MONITOR_VERSION.tar.gz" "$PG_STAT_MONITOR_SHA256"
  printf ',\n'
  component library pgaudit "$PGAUDIT_VERSION" "pkg:github/pgaudit/pgaudit@$PGAUDIT_VERSION" "" PostgreSQL \
    "$github/pgaudit/pgaudit/archive/refs/tags/$PGAUDIT_VERSION.tar.gz" "$PGAUDIT_SHA256"
  printf ',\n'
  component library pg_repack "$PG_REPACK_VERSION" "pkg:github/reorg/pg_repack@ver_$PG_REPACK_VERSION" "" BSD-3-Clause \
    "$github/reorg/pg_repack/archive/refs/tags/ver_$PG_REPACK_VERSION.tar.gz" "$PG_REPACK_SHA256"
  printf ',\n'
  wal2json_tag="wal2json_${WAL2JSON_VERSION%.*}_${WAL2JSON_VERSION#*.}"
  component library wal2json "$WAL2JSON_VERSION" "pkg:github/eulerto/wal2json@$wal2json_tag" "" BSD-3-Clause \
    "$github/eulerto/wal2json/archive/refs/tags/$wal2json_tag.tar.gz" "$WAL2JSON_SHA256"
  printf '\n  ]\n}\n'
} > "$out"
