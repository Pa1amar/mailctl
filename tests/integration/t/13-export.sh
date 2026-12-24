#!/usr/bin/env bash
# `export DIR`: every mailbox as Maildir, readable by a standard Maildir reader.
source "$(dirname "$0")/../lib.sh"
need "boot" boot "$M"; conf "$M"
need "install exits 0" do_install "$M"
mctl "$M" user add "bob@$DOMAIN" > "$W/bob.pw" 2>/dev/null
sa=$(uniq_subject alice); sb=$(uniq_subject bob)
need "mail for alice delivered" send_in "$M" "$sa"; need "alice has it" imap_find_insecure "$M" "$sa" 40
need "mail for bob delivered" send_in "$M" "$sb" "bob@$DOMAIN"; need "bob has it" imap_as "$M" "bob@$DOMAIN" "$W/bob.pw" "$sb" 40
mctl "$M" export > /dev/null 2>&1; eq "export without a directory exits 2" $? 2
t "export /root/export exits 0" mctl "$M" export /root/export
E=$(mroot "$M")/root/export
( cd "$E" 2>/dev/null && find . -maxdepth 4 | head -n 60 )
t "a standard Maildir reader finds each message under its owner, and only there" python3 - "$E" "$sa" "$sb" <<'P'
import mailbox, os, sys
root, sa, sb = sys.argv[1:]
found = {}
for d, dirs, files in os.walk(root):
    if {"cur", "new", "tmp"} <= set(dirs):
        for msg in mailbox.Maildir(d, create=False):
            found.setdefault(str(msg.get("Subject", "")).strip(), []).append(os.path.relpath(d, root))
ok = True
for subj, owner in ((sa, "alice"), (sb, "bob")):
    where = found.get(subj, [])
    print(owner, "->", where)
    if not where or any(owner not in w for w in where):
        ok = False
other = {"alice": "bob", "bob": "alice"}
for subj, owner in ((sa, "alice"), (sb, "bob")):
    if any(other[owner] + "@" in w for w in found.get(subj, [])):
        ok = False
sys.exit(0 if ok else 1)
P
t "MUTATION: the reader fails for a subject that was never sent" bash -c "! python3 - '$E' <<'P'
import mailbox, os, sys
for d, dirs, files in os.walk(sys.argv[1]):
    if {'cur','new','tmp'} <= set(dirs):
        for m in mailbox.Maildir(d, create=False):
            if 'never-sent-subject' in str(m.get('Subject','')): sys.exit(0)
sys.exit(1)
P"
w=$(msh "$M" <<< 'find /root/export -perm /o+r -type f | head -n 3; stat -c "%a" /root/export')
log "export permissions (not in the contract, for information): $w"
t "the server still runs after export" login_insecure "$M" "$(cred "$M" USER_LOGIN)" "$(pwfile "$M" USER_PASSWORD)"
t "no recovery administrator remains after export" no_recovery_admin "$M"
finish
