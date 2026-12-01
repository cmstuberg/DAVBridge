# shared by the .command files: run davbridge from this folder, log to the Desktop
cd "$(dirname "$0")"
R="$HOME/Desktop/DAVBridge-results.txt"
stamp() { echo "== $(date '+%Y-%m-%d %H:%M:%S') $1 ($(sw_vers -productVersion), $(machine)) ==" >> "$R"; }
TEST_USER=claude            # the Nextcloud test account; the sign-in step refuses any other
