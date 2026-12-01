#!/bin/sh
# install the pane for the claude test user, open it in System Preferences, screenshot it
cd ~/ppc/davbridge
osascript -e 'tell application "System Preferences" to quit' >/dev/null 2>&1; sleep 2
mkdir -p ~/Library/PreferencePanes; rm -rf ~/Library/PreferencePanes/"DAV Bridge.prefPane"
cp -R "build/pane/DAV Bridge.prefPane" ~/Library/PreferencePanes/
open -a "System Preferences"; sleep 6
osascript -e 'tell application "System Preferences" to set current pane to pane id "org.ppc.davbridge.prefpane"' 2>&1; sleep 6
osascript -e 'tell application "System Events" to tell process "System Preferences" to get {position, size} of window 1' 2>&1
mkdir -p build/shots; screencapture -x build/shots/pane-main.png
ls -l build/shots/pane-main.png
