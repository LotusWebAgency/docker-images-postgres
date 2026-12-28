#!/bin/sh
# server.sh MODE: configure, compile and install Percona Server for PostgreSQL and contrib from
# /src/postgres into /usr/lib/postgresql/$PG_MAJOR. One script builds all three variants, so the
# profile-generate and profile-use builds can only differ in the profile flags:
#   off       the plain build
#   generate  instrumented: counters go to /pgo, atomic because the server runs parallel processes
#   use       compiled with the profile in /pgo; code the training never ran is optimized normally
# The profile flags go in through COPT, which the PostgreSQL makefiles add to the compiler and
# linker flags. src/common records those flags for pg_config, so COPT is filtered out there: pg_config
# (and every extension built from it) never sees the profile flags.
# In use mode the number of backend objects gcc found a profile for is written to
# /usr/share/postgresql/$PG_MAJOR/pgo-profile; too few of them, or a compiler that never saw the
# profile flags, fail the build.
# Every executable links the amd64 v3 gate through LDFLAGS_EX; shared objects (LDFLAGS_SL) and the
# extensions never do. The time zone data is Wolfi's tzdata package, installed in the final stage.
# Needs UARCH and PG_MAJOR in the environment.
set -eux
mode="${1:?usage: server.sh off|generate|use}"
case "$mode" in
  off) ;;
  generate) COPT="-fprofile-generate=/pgo -fprofile-update=atomic" ;;
  use) COPT="-fprofile-use=/pgo -fprofile-partial-training -fprofile-correction" ;;
  *) echo "server.sh: mode must be off, generate or use, got $mode" >&2; exit 1 ;;
esac
LD="$(/kit/cflags.sh "$UARCH" ld)"
LD_EX="$LD"
if [ "$(/kit/arch.sh)" = amd64 ] && [ "$UARCH" = v3 ]; then
  # shellcheck disable=SC2046 # the flags are a word list
  gcc $(/kit/cflags.sh baseline c) -DISA_GATE_IMAGE='"postgres"' -c /kit/isa-gate-x86-64-v3.c -o /kit/isa-gate.o
  LD_EX="$LD /kit/isa-gate.o"
fi
cd /src/postgres
# The compiled-in socket directory is /var/run/postgresql, as in the Debian and Alpine images (their
# builds patch the same line), so the server, psql and the other client tools agree on it with no
# PGHOST and the official entrypoint runs unchanged.
sed -i 's@#define DEFAULT_PGSOCKET_DIR  "/tmp"@#define DEFAULT_PGSOCKET_DIR  "/var/run/postgresql"@' src/include/pg_config_manual.h
grep -F '#define DEFAULT_PGSOCKET_DIR  "/var/run/postgresql"' src/include/pg_config_manual.h
# Keep COPT out of what pg_config reports (see the header).
# shellcheck disable=SC2016 # make variables, not shell ones
sed -i -e 's@-DVAL_CFLAGS="\\"$(CFLAGS)\\""@-DVAL_CFLAGS="\\"$(filter-out $(COPT),$(CFLAGS))\\""@' \
  -e '/^STD_LDFLAGS :=/s@,$(LDFLAGS))@ $(COPT),$(LDFLAGS))@' src/common/Makefile
# shellcheck disable=SC2016
[ "$(grep -c 'filter-out.*$(COPT)' src/common/Makefile)" = 2 ]
CFLAGS="$(/kit/cflags.sh "$UARCH" c)" LDFLAGS_EX="$LD_EX" LDFLAGS_SL="${LD#-pie }" \
./configure --prefix="/usr/lib/postgresql/${PG_MAJOR}" --datadir="/usr/share/postgresql/${PG_MAJOR}" \
  --disable-rpath --with-icu --with-ssl=openssl --with-lz4 --with-zstd --with-libxml --with-libxslt \
  --with-uuid=e2fs --with-ldap --with-readline --with-gssapi --with-pam --with-liburing --with-libcurl \
  --with-libnuma --with-system-tzdata=/usr/share/zoneinfo
set -- -j"$(nproc)"
[ "$mode" = off ] || set -- "$@" "COPT=$COPT"
if [ "$mode" = generate ]; then
  # libpq's build rejects a library that references exit(), which the profile counters do. The
  # makefile skips that check for coverage builds; for this one the stamp is made by hand.
  make "$@" -C src/interfaces/libpq all-lib
  touch src/interfaces/libpq/libpq-refs-stamp
fi
if [ "$mode" = use ]; then
  # gcc warns once for each object it finds no profile (or a stale one) for: the backend objects
  # without that warning are the ones compiled with the training's counters.
  make "$@" world-bin 2>/tmp/make.err || { cat /tmp/make.err >&2; exit 1; }
  cat /tmp/make.err >&2
  # Some frontend programs never run in training, so a build that got the profile flags always warns
  # somewhere. No warning at all means COPT did not reach the compiler, and the count below would
  # take every object for profiled.
  grep -q -- '-Wmissing-profile' /tmp/make.err \
    || { echo "no -Wmissing-profile warning at all: the profile flags did not reach the compiler" >&2; exit 1; }
  objects="$(find src/backend -name '*.o' | wc -l)"
  unprofiled="$(grep -E -- '-W(missing-profile|coverage-mismatch)' /tmp/make.err | grep -c '#src#backend#')" || unprofiled=0
  profiled=$((objects - unprofiled))
  echo "backend objects compiled with a profile: $profiled of $objects"
  [ "$profiled" -gt 700 ]
else
  make "$@" world-bin
fi
[ "$mode" != generate ] || make "$@" -C src/test/regress all
make install-world-bin
[ "$mode" != use ] || echo "$profiled $objects" > "/usr/share/postgresql/${PG_MAJOR}/pgo-profile"
