#!/usr/bin/env bash
# Backup, loss, restore in place; then restore from the restic repository on a
# different, clean machine.
source "$(dirname "$0")/../lib.sh"
A=$M; B=${M}b
full "$A" RESTIC_REPOSITORY=/srv/restic
RA=$(mroot "$A")
s1=$(uniq_subject before-backup); s2=$(uniq_subject after-backup)
need "mail S1 delivered before the backup" send_in "$A" "$s1"
need "S1 is in the mailbox" imap_find "$A" "$s1" 40
mctl "$A" user add "bob@$DOMAIN" > "$W/bob.pw" 2> "$W/bob.err"; eq "user add bob exits 0" $? 0
zoneA=$(mctl "$A" dns show 2>/dev/null | grep -v '^;' | grep -v ' IN TLSA ')

need "backup exits 0" mctl "$A" backup
lst=$(mctl "$A" backup list 2>/dev/null); echo "$lst"
has "backup list shows a bundle" "$lst" "backup-"
b=$(ls -d "$RA"/var/backups/mailctl/backup-* 2>/dev/null | tail -n 1)
for p in db etc meta.json; do [ -e "$b/$p" ] && ok "local bundle has $p" || bad "local bundle has $p" "$(ls "$b" 2>&1)"; done
t "meta.json is valid JSON" jq -e . "$b/meta.json"
[ -e "$RA/srv/restic/config" ] && [ -n "$(ls "$RA/srv/restic/snapshots" 2>/dev/null)" ] && ok "the restic repository has a snapshot" || bad "the restic repository has a snapshot"
hasnt "the restic repository is encrypted (S1's subject is not readable in it)" "$(grep -rlF -- "$s1" "$RA/srv/restic" 2>/dev/null)" restic

# --- loss after the backup, then restore in place
need "mail S2 delivered after the backup" send_in "$A" "$s2"
need "S2 is in the mailbox" imap_find "$A" "$s2" 40
t "S1 deleted by the user over IMAP" ext "$A" mailc.py --ca "$(root_ca "$A")" --user "$(cred "$A" USER_LOGIN)" --password-file "$(pwfile "$A" USER_PASSWORD)" delete --subject "$s1"
tn "S1 is gone" imap_find "$A" "$s1" 3
mctl "$A" restore latest > "$W/restore-noyes.log" 2>&1; eq "restore without a terminal and without --yes exits 2" $? 2
t "S2 still there: the refused restore changed nothing" imap_find "$A" "$s2" 10
need "restore latest --yes exits 0" mctl "$A" restore latest --yes
t "after restore S1 is back" imap_find "$A" "$s1" 60
tn "after restore S2 (newer than the backup) is gone" imap_find "$A" "$s2" 3
t "no recovery administrator remains after restore" no_recovery_admin "$A"
t "the trusted certificate is still served after restore" tls_ok "$A" 993
eq "ports after restore" "$(open_ports "$A" | tr -d ' ')" "[22,25,443,465,993]"

# --- a different clean machine, only the restic repository and its password
need "B: boot a clean machine with its own internet" boot "$B"
RB=$(mroot "$B")
# In the real world both machines see the same certificate authority. Each lab machine has its own,
# so B is told to trust A's: the certificate restored from A is still valid and must simply keep working.
# (The server orders no new certificate while the restored one is valid, so a new order on B is not tested.)
install -m 0644 "$(inet ca "$A")" "$RB/root/lab-ca.pem"
mkdir -p "$RB/srv"; cp -a "$RA/srv/restic" "$RB/srv/restic"
( umask 077; { echo "RESTIC_REPOSITORY=/srv/restic"; echo "RESTIC_PASSWORD=$(cat "$RA/etc/mailctl/restic-password")"; } > "$RB/root/restore.env" )
( umask 077; { echo "RESTIC_REPOSITORY=/srv/restic"; echo "RESTIC_PASSWORD=not-the-password"; } > "$RB/root/wrong.env" )
tn "B: restore with a wrong repository password fails" mctl0 "$B" restore --from-restic --config /root/wrong.env --yes --download-dir "$DL"
[ -e "$RB/var/lib/stalwart" ] && [ -n "$(ls -A "$RB/var/lib/stalwart" 2>/dev/null)" ] && bad "B: the failed restore left no data behind" || ok "B: the failed restore left no data behind"
mctl0 "$B" restore --from-restic --config /root/restore.env --yes --download-dir "$DL" > "$W/$B-restore.log" 2>&1; rc=$?
tail -n 15 "$W/$B-restore.log"
eq "B: restore --from-restic on the clean machine exits 0" $rc 0
[ $rc = 0 ] || finish
machine_facts "$B" > "$W/factsB"; cat "$W/factsB"
eq "B: stalwart.service is active" "$(fact "$W/factsB" stalwart_active)" active
eq "B: stalwart.service is enabled" "$(fact "$W/factsB" stalwart_enabled)" enabled
eq "B: mailctl is installed" "$(fact "$W/factsB" mailctl_installed)" yes
for u in mailctl-activate.timer mailctl-backup.timer mailctl-doctor.timer; do eq "B: $u is active and enabled" "$(fact "$W/factsB" "$u")" active/enabled; done
eq "B: same server version as A" "$(fact "$W/factsB" current)" "$(basename "$(readlink "$RA/opt/stalwart/current")" | sed 's|^|releases/|')"
t "B: no recovery administrator remains" no_recovery_admin "$B"
eq "B: only the mail ports and SSH are reachable" "$(open_ports "$B" | tr -d ' ')" "[22,25,443,465,993]"
# A's credentials must work on B (B has no credentials file of its own)
t "B: alice logs in with her password from A" ext "$B" mailc.py --insecure --user "$(cred "$A" USER_LOGIN)" --password-file "$(pwfile "$A" USER_PASSWORD)" login
t "B: S1 is in alice's mailbox" ext "$B" mailc.py --insecure --user "$(cred "$A" USER_LOGIN)" --password-file "$(pwfile "$A" USER_PASSWORD)" find --subject "$s1" --wait 30
has "B: bob exists" "$(mctl "$B" user list 2>/dev/null)" "bob@$DOMAIN"
eq "B: dns show is identical to A's (same DKIM keys, same policy)" "$(mctl "$B" dns show 2>/dev/null | grep -v '^;' | grep -v ' IN TLSA ')" "$zoneA"
for f in /etc/mailctl/config /etc/mailctl/api-token /etc/mailctl/restic-password; do eq "B: $f is root 0600" "$(fact "$W/factsB" "mode:$f")" "600 root"; done
# B's own internet: publish DNS, get a certificate from B's ACME CA
cp "$W/$A-zone.txt" "$W/$B-zone.txt"
t "B: zone published in B's DNS" publish_dns "$B"
t "B: activate exits 0 with the certificate restored from A" activate "$B"
t "B: 993 serves the restored certificate, trusted by the same CA as on A" ext "$B" tlscheck.py --host "$M4" --port 993 --name "$MAILHOST" --ca "$(root_ca "$A")"
eq "B: the activate timer is off once the certificate is trusted" "$(msh "$B" <<< 'systemctl is-enabled mailctl-activate.timer 2>/dev/null')" disabled
s3=$(uniq_subject on-b)
t "B: new inbound mail is accepted" send_in "$B" "$s3"
t "B: and delivered" ext "$B" mailc.py --insecure --user "$(cred "$A" USER_LOGIN)" --password-file "$(pwfile "$A" USER_PASSWORD)" find --subject "$s3" --wait 30
t "B: a backup can be taken on the restored machine" mctl "$B" backup
finish
