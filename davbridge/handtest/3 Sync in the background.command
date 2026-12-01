#!/bin/sh
. "$(dirname "$0")/common.sh"
stamp "install"
./davbridge install 2>&1 | tee -a "$R"
echo
echo "If a dialog asks whether davbridge may use its Keychain item, click Always Allow."
echo "Done. You can close this window."
