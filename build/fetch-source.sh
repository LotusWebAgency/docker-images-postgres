#!/bin/sh
# fetch-source NAME URL SHA256: download a gzip tarball, verify its sha256 and unpack it into
# /src/NAME with the top-level directory stripped.
set -eu
name="${1:?usage: fetch-source NAME URL SHA256}"
url="${2:?usage: fetch-source NAME URL SHA256}"
sha="${3:?usage: fetch-source NAME URL SHA256}"
tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT
curl -fsSL --retry 5 --retry-all-errors -o "$tmp" "$url"
echo "$sha  $tmp" | sha256sum -c -
mkdir -p "/src/$name"
tar -xzf "$tmp" -C "/src/$name" --strip-components=1
