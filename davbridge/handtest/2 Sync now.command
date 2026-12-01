#!/bin/sh
. "$(dirname "$0")/common.sh"
stamp "sync now"
./davbridge sync 2>&1 | tee -a "$R"
./davbridge list 2>&1 | grep "last sync" >> "$R"
echo; echo "Done. You can close this window."
