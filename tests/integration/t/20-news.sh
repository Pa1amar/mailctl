#!/usr/bin/env bash
# doctor tells about a newer Stalwart: one line, and one message two weeks after the release.
source "$(dirname "$0")/../lib.sh"
need "boot" boot "$M"; conf "$M"
need "install exits 0" do_install "$M"
URL=https://api.github.com/repos/stalwartlabs/stalwart/releases/latest
eq "the script asks GitHub for the current release in one place" "$(grep -cF "$URL" "$MAILCTL_SRC")" 1
sed "s#$URL#file:///root/latest.json#" "$MAILCTL_SRC" > "$(mroot "$M")/root/mailctl-news"
OLD=$(sed -nE 's/^  \[STALWART_VERSION\]=(.*)$/\1/p' "$MAILCTL_SRC"); NEXT=${OLD%.*}.$((${OLD##*.} + 10))

# doc FILE [--notify]: exit code in $rc, output in $out
doc() { out=$(MCTL0=/root/mailctl-news mctl0 "$M" doctor "$@" 2>&1); rc=$?; }
latest() { printf '{"tag_name":"%s","published_at":"%sT08:00:00Z","body":"%s"}\n' "$1" "$(date -u -d "$2 days ago" +%F)" "${3:-notes}" > "$(mroot "$M")/root/latest.json"; }
# number of messages in alice's (postmaster's) Inbox with this subject
mails() { msh "$M" "$1" <<'I'
. /root/mailctl-credentials
printf 'user = "%s:%s"\n' "$USER_LOGIN" "$USER_PASSWORD" | curl -sk -K - 'imaps://127.0.0.1/INBOX' -X "SEARCH SUBJECT \"$1\"" | tr -d '\r' | sed -n 's/^\* SEARCH//p' | wc -w
I
}
wait_mails() { local i; for i in $(seq 20); do [ "$(mails "$1")" -ge "$2" ] && break; sleep 1; done; mails "$1"; }

eq "control: the Inbox search answers" "$(mails 'is available')" 0
latest "v$OLD" 30; doc; base=$rc; hasnt "the installed version is no news" "$out" "is out since"
latest "v$NEXT" 3; doc --notify; has "a newer release is shown (compared as numbers: $NEXT > $OLD)" "$out" "Stalwart $NEXT is out since"
eq "news does not change the exit code" "$rc" "$base"
latest "v$NEXT" 30 "This release has been withdrawn."; doc --notify; hasnt "a withdrawn release is not shown" "$out" "is out since"
latest v0.9.9 30; doc --notify; hasnt "an older release is not shown" "$out" "is out since"
latest 'v9.9.9$(touch /root/pwned)' 30; doc --notify; hasnt "a malformed version is not shown" "$out" "is out since"
echo '<html>rate limit</html>' > "$(mroot "$M")/root/latest.json"; doc --notify; hasnt "a broken answer is ignored" "$out" "is out since"
eq "a broken answer does not change the exit code" "$rc" "$base"
tn "nothing from the answer was executed" test -e "$(mroot "$M")/root/pwned"
latest "v$NEXT" 13; doc --notify
sleep 5; eq "no message in the first two weeks" "$(mails 'is available')" 0
latest "v$NEXT" 14; doc --notify; eq "one message after two weeks" "$(wait_mails "Stalwart $NEXT is available" 1)" 1
doc --notify; sleep 5; eq "the same release is announced once" "$(mails 'is available')" 1
latest "v${NEXT}1" 20; doc; eq "without --notify nothing is sent" "$(sleep 5; mails 'is available')" 1
doc --notify; eq "the next release is announced" "$(wait_mails 'is available' 2)" 2
finish
