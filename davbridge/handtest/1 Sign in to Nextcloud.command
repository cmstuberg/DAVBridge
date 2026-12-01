#!/bin/sh
. "$(dirname "$0")/common.sh"
stamp "sign in"
printf "Nextcloud server address (e.g. cloud.example.org): "; read S
printf "Address book to use [Contacts]: "; read AB; [ -n "$AB" ] || AB=Contacts
OUT=/tmp/davbridge-signin.$$
# the link and the server address are shown here only (not written to the results file)
./davbridge add-nextcloud "$S" "$AB" 2>&1 | while IFS= read -r l; do
  echo "$l"; echo "$l" >> "$OUT"
  case "$l" in "  https"*) ;; *) echo "$l" | sed "s#https://[^ ]*#<server>#g; s#$S#<server>#g" >> "$R";; esac
done
WHO=$(sed -n 's/^Signed in as \(.*\)\.$/\1/p' "$OUT"); rm -f "$OUT"
if [ -n "$WHO" ] && [ "$WHO" != "$TEST_USER" ]; then
  echo "WRONG ACCOUNT: signed in as someone other than $TEST_USER; signing out again" >> "$R"
  for id in $(./davbridge list 2>/dev/null | awk '/^[a-z]+-[0-9]+ / {print $1}'); do ./davbridge remove "$id" >/dev/null 2>&1; done
  echo
  echo "STOP: that was the account \"$WHO\", not the test account \"$TEST_USER\"."
  echo "Nothing was synced, and that sign-in was revoked again."
  echo "On the phone, open the link in a PRIVATE tab (so you're not already signed in),"
  echo "sign in as $TEST_USER, and run this again."
fi
echo; echo "Done. You can close this window."
