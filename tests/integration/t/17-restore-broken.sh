#!/usr/bin/env bash
# Restores that go wrong must not lose the mail that was there:
#   a  the bundle is damaged -> restore exits 1, the previous data is back
#   b  kill -9 of `mailctl restore` after the old data was moved away -> doctor
#      reports it, the next restore puts things right
source "$(dirname "$0")/../lib.sh"
prep() { # MACHINE PREFIX -> sets s1 (in the backup) and s2 (after it)
  local m=$1 p=$2
  boot "$m" || { bad "$p boot"; return 1; }
  conf "$m"
  do_install "$m" || { bad "$p install"; tail -n 15 "$W/$m-install.log"; return 1; }
  s1=$(uniq_subject "in-backup"); s2=$(uniq_subject "after-backup")
  send_in "$m" "$s1" >/dev/null && imap_find_insecure "$m" "$s1" 40 >/dev/null || { bad "$p mail before the backup"; return 1; }
  mctl "$m" backup > "$W/$m-backup.log" 2>&1 || { bad "$p backup"; tail "$W/$m-backup.log"; return 1; }
  send_in "$m" "$s2" >/dev/null && imap_find_insecure "$m" "$s2" 40 >/dev/null || { bad "$p mail after the backup"; return 1; }
}
after() { # MACHINE PREFIX
  local m=$1 p=$2
  eq "$p the server is running" "$(msh "$m" <<< 'systemctl is-active stalwart')" active
  t "$p no recovery administrator remains" no_recovery_admin "$m"
  eq "$p ports are as before" "$(open_ports "$m" | tr -d ' ')" "[22,25,443,465,993]"
}
damaged() {
  local m=${M}a p="a (damaged bundle):" s1 s2 rc
  prep "$m" "$p" || return
  msh "$m" <<'E' > "$W/$m-damage.log" 2>&1
set -e
b=$(ls -d /var/backups/mailctl/backup-* | tail -n 1)
cp -a "$b" /root/bundle.ok
f=$(find "$b/db" -type f ! -name manifest.json -printf '%s %p\n' | sort -n | tail -n 1 | cut -d' ' -f2-)
echo "cutting $f ($(stat -c %s "$f") bytes)"
truncate -s $(( $(stat -c %s "$f") / 2 )) "$f"
E
  cat "$W/$m-damage.log"
  mctl "$m" restore latest --yes > "$W/$m-restore.log" 2>&1; rc=$?
  tail -n 8 "$W/$m-restore.log" | sed "s/^/$p /"
  eq "$p restore of the damaged bundle exits 1" $rc 1
  after "$m" "$p"
  t "$p mail received after the backup is still there (the previous data is back)" imap_find_insecure "$m" "$s2" 60
  t "$p mail from before the backup is still there" imap_find_insecure "$m" "$s1" 20
  mctl "$m" doctor > "$W/$m-doctor.log" 2>&1
  hasnt "$p doctor reports no interrupted restore afterwards" "$(cat "$W/$m-doctor.log")" "restore was interrupted"
  # control: the intact copy of the same bundle restores, so the failure above came from the damage
  msh "$m" <<'E'
b=$(ls -d /var/backups/mailctl/backup-* | tail -n 1); rm -rf "$b"; cp -a /root/bundle.ok "$b"
E
  t "$p control: the intact bundle restores" mctl "$m" restore latest --yes
  t "$p control: after it the mail from the backup is there" imap_find_insecure "$m" "$s1" 60
  tn "$p control: and the newer mail is gone" imap_find_insecure "$m" "$s2" 3
}
killed() {
  local m=${M}b p="b (kill -9):" s1 s2 rc krc
  prep "$m" "$p" || return
  msh "$m" <<'E' > "$W/$m-kill.log" 2>&1
systemd-run --quiet --unit=lab-restore --collect /usr/local/sbin/mailctl restore latest --yes
for i in $(seq 6000); do
  [ -e /var/backups/mailctl/pre-restore/data/CURRENT ] && break
  systemctl is-active -q lab-restore || { echo "the restore ended before the old data was moved"; exit 9; }
  sleep 0.02
done
systemctl kill --signal=KILL lab-restore; sleep 1
pkill -KILL -f -- '--restore-backup' && echo "also killed the restoring server process"
echo "killed after $i polls; stalwart: $(systemctl is-active stalwart); data: $(ls /var/lib/stalwart | wc -l) entries; aside: $(ls -A /var/backups/mailctl/pre-restore | tr '\n' ' ')"
E
  krc=$?; cat "$W/$m-kill.log"
  eq "$p the restore was killed after the old data had been moved away" $krc 0
  t "$p no recovery administrator is left by the killed restore" no_recovery_admin "$m"
  mctl "$m" doctor > "$W/$m-doctor.log" 2>&1; rc=$?
  eq "$p doctor exits 3 after the killed restore" $rc 3
  has "$p doctor says a restore was interrupted" "$(cat "$W/$m-doctor.log")" "restore"
  mctl "$m" restore latest --yes > "$W/$m-restore2.log" 2>&1; rc=$?
  tail -n 10 "$W/$m-restore2.log" | sed "s/^/$p /"
  eq "$p running restore again exits 0" $rc 0
  after "$m" "$p"
  t "$p the mail from the backup is there" imap_find_insecure "$m" "$s1" 60
  tn "$p the mail newer than the backup is gone from the mailbox (the restore was completed)" imap_find_insecure "$m" "$s2" 3
  [ -e "$(mroot "$m")/var/backups/mailctl/pre-restore/data/CURRENT" ] && ok "$p the data from before the restore (with the newer mail) is kept in pre-restore" || bad "$p the data from before the restore (with the newer mail) is kept in pre-restore" "$(ls -A "$(mroot "$m")/var/backups/mailctl/pre-restore" 2>&1)"
  mctl "$m" doctor > "$W/$m-doctor2.log" 2>&1
  hasnt "$p doctor no longer reports an interrupted restore" "$(cat "$W/$m-doctor2.log")" "restore was interrupted"
}
damaged > "$W/a.log" 2>&1 &
killed > "$W/b.log" 2>&1 &
wait
cat "$W"/[ab].log
finish
