#!/usr/bin/env bash
# Mailboxes, passwords, aliases, domains.
source "$(dirname "$0")/../lib.sh"
need "boot" boot "$M"; conf "$M"
need "install exits 0" do_install "$M"
login() { login_insecure "$M" "$1" "$2"; }
mctl "$M" user add "bob@$DOMAIN" > "$W/bob.pw" 2> "$W/bob.err"; eq "user add exits 0" $? 0
eq "user add prints exactly one line (the generated password) on stdout" "$(wc -l < "$W/bob.pw")" 1
[ "$(wc -c < "$W/bob.pw")" -ge 13 ] && ok "the generated password has at least 12 characters" || bad "the generated password has at least 12 characters"
t "bob logs in with the generated password" login "bob@$DOMAIN" "$W/bob.pw"
echo 'Carol-Stdin-Pw-7391!x' > "$W/carol.pw"
msh "$M" <<E > "$W/carol.out" 2>&1
printf '%s\n' '$(cat "$W/carol.pw")' | $MC user add carol@$DOMAIN --password-stdin
E
eq "user add --password-stdin exits 0" $? 0
hasnt "--password-stdin does not echo the password" "$(cat "$W/carol.out")" "$(cat "$W/carol.pw")"
t "carol logs in with the password given on stdin" login "carol@$DOMAIN" "$W/carol.pw"
lst=$(mctl "$M" user list 2>/dev/null); echo "$lst"
for u in alice bob carol; do has "user list shows $u" "$lst" "$u@$DOMAIN"; done
tn "adding an existing address fails" mctl "$M" user add "bob@$DOMAIN"
tn "adding an address in a domain the server does not host fails" mctl "$M" user add "x@not-hosted.test"
mctl "$M" user add > /dev/null 2>&1; eq "user add without an address exits 2" $? 2
mctl "$M" user frobnicate > /dev/null 2>&1; eq "an unknown user subcommand exits 2" $? 2
# passwd
cp "$W/bob.pw" "$W/bob-old.pw"
mctl "$M" user passwd "bob@$DOMAIN" > "$W/bob.pw" 2>/dev/null; eq "user passwd exits 0" $? 0
[ -s "$W/bob.pw" ] && ! cmp -s "$W/bob.pw" "$W/bob-old.pw" && ok "user passwd prints a new password" || bad "user passwd prints a new password"
t "bob logs in with the new password" login "bob@$DOMAIN" "$W/bob.pw"
tn "bob's old password is refused" login "bob@$DOMAIN" "$W/bob-old.pw"
# alias
t "user alias exits 0" mctl "$M" user alias "bob@$DOMAIN" "sales@$DOMAIN"
s=$(uniq_subject alias); t "mail to the alias is accepted" send_in "$M" "$s" "sales@$DOMAIN"
t "and lands in bob's mailbox" imap_as "$M" "bob@$DOMAIN" "$W/bob.pw" "$s" 40
s=$(uniq_subject direct); t "mail to bob is accepted" send_in "$M" "$s" "bob@$DOMAIN"
tn "control: carol cannot see bob's mail" imap_as "$M" "carol@$DOMAIN" "$W/carol.pw" "$s" 4
# delete
mctl "$M" user del "carol@$DOMAIN" > /dev/null 2>&1; eq "user del without a terminal and without --yes exits 2" $? 2
t "carol still exists after the refused delete" login "carol@$DOMAIN" "$W/carol.pw"
t "user del --yes exits 0" mctl "$M" user del "carol@$DOMAIN" --yes
tn "carol can no longer log in" login "carol@$DOMAIN" "$W/carol.pw"
tn "mail to carol is refused" send_in "$M" "$(uniq_subject gone)" "carol@$DOMAIN"
hasnt "user list no longer shows carol" "$(mctl "$M" user list 2>/dev/null)" "carol@$DOMAIN"
# second domain
t "domain add exits 0" mctl "$M" domain add second.test
dl=$(mctl "$M" domain list 2>/dev/null); has "domain list shows the first domain" "$dl" "$DOMAIN"; has "domain list shows the new domain" "$dl" second.test
mctl "$M" user add dave@second.test > "$W/dave.pw" 2>/dev/null; eq "user add in the second domain exits 0" $? 0
s=$(uniq_subject second); t "mail to the second domain is accepted" send_in "$M" "$s" dave@second.test
t "and delivered" imap_as "$M" dave@second.test "$W/dave.pw" "$s" 40
has "dkim rotate / dns show know the second domain" "$(mctl "$M" dns show 2>/dev/null)" "second.test"
finish
