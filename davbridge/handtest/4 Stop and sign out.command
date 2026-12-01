#!/bin/sh
. "$(dirname "$0")/common.sh"
stamp "stop and sign out"
./davbridge uninstall 2>&1 | tee -a "$R"
for id in $(./davbridge list 2>/dev/null | awk '/^[a-z]+-[0-9]+ / {print $1}'); do ./davbridge remove "$id" 2>&1 | tee -a "$R"; done
echo "--- last lines of the log ---" >> "$R"; tail -20 "$HOME/Library/Logs/davbridge.log" | sed 's#https://[^ ]*#<url>#g' >> "$R"
echo; echo "Done. Your contacts stay in Address Book. You can close this window."
