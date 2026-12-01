#!/bin/sh
# 1. the pane with the Nextcloud test account (added with the engine), 2. the sign-in sheet
cd ~/ppc/davbridge
E="$HOME/Library/Application Support/davbridge/davbridge"
C=~/.config/ppc/dav-nextcloud.conf
URL=$(sed -n 's/^url=//p' $C); USER_=$(sed -n 's/^user=//p' $C); case "$URL" in https://*) ;; *) URL="https://$URL";; esac
export DAVBRIDGE_TEST_SECRETS_DIR=$HOME/.config/ppc/davbridge-test-secrets
osascript -e 'tell application "System Preferences" to quit' >/dev/null 2>&1; sleep 2
rm -rf ~/Library/PreferencePanes/"DAV Bridge.prefPane"; cp -R "build/pane/DAV Bridge.prefPane" ~/Library/PreferencePanes/
defaults delete org.ppc.davbridge.prefpane DBTestSignIn 2>/dev/null
open -a "System Preferences"; sleep 5
osascript -e 'tell application "System Preferences" to set current pane to pane id "org.ppc.davbridge.prefpane"' >/dev/null 2>&1; sleep 4
sed -n 's/^password=//p' $C | "$E" add-password "$URL" "$USER_" --no-contacts >/dev/null 2>&1
sleep 8; screencapture -x build/shots/pane-account.png
osascript -e 'tell application "System Preferences" to quit' >/dev/null 2>&1; sleep 2
defaults write org.ppc.davbridge.prefpane DBTestSignIn "$URL"
open -a "System Preferences"; sleep 5
osascript -e 'tell application "System Preferences" to set current pane to pane id "org.ppc.davbridge.prefpane"' >/dev/null 2>&1; sleep 14
screencapture -x build/shots/pane-signin.png
defaults delete org.ppc.davbridge.prefpane DBTestSignIn
osascript -e 'tell application "System Preferences" to quit' >/dev/null 2>&1; sleep 2
for id in $("$E" list 2>/dev/null | awk '/^[a-z]+-[0-9]+ / {print $1}'); do "$E" remove $id >/dev/null 2>&1; done
"$E" list | head -1
