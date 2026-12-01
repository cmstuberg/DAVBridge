#!/bin/sh
# Fetch + verify + extract the pinned expat source into expat/src/.
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
SRC=$HERE/src; PATCHES=$HERE/patches
. "$HERE/versions.sh"
. "$HERE/../tools/fetch-src.sh"
fetch_get expat "$EXPAT_URL" "$EXPAT_SHA256" expat
fetch_prepare expat "expat-$EXPAT_VERSION" tar -xjf "$SRC/expat-$EXPAT_VERSION.tar.bz2" -C "$SRC"
