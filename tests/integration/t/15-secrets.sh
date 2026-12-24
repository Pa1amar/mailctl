#!/usr/bin/env bash
# Secrets never appear in process arguments, the journal or files that other
# users can read. A sampler records every command line on the machine during
# install and during the commands that handle passwords.
source "$(dirname "$0")/../lib.sh"
need "boot" boot "$M"
R=$(mroot "$M")
SH_PW=$(ienv "$M" SMARTHOST_PASSWORD); TSIG=$(ienv "$M" TSIG_SECRET)
ALERT_TOKEN="alert-topic-$RANDOM$RANDOM-aX"; BEAT_TOKEN="beat-id-$RANDOM$RANDOM-bY"
RESTIC_PW="Restic-Lab-Secret-$RANDOM$RANDOM-zQ"; STDIN_PW="Stdin-Lab-Secret-$RANDOM$RANDOM-kV"
( umask 077; inet tsig-json "$M" > "$R/root/dns-provider.json" )
conf "$M" SMARTHOST_HOST=relay.other.test SMARTHOST_PORT=587 SMARTHOST_USER=relayuser "SMARTHOST_PASSWORD=$SH_PW" \
  DNS_PROVIDER_FILE=/root/dns-provider.json RESTIC_REPOSITORY=/srv/restic "RESTIC_PASSWORD=$RESTIC_PW" \
  "ALERT_URL=http://203.0.113.99/$ALERT_TOKEN" "HEARTBEAT_URL=http://203.0.113.99/$BEAT_TOKEN" # nobody lives at .99: curl hangs long enough to be sampled
install -m 0755 "$TOOLS/pssample.py" "$R/root/pssample.py"
msh "$M" <<< 'systemd-run --quiet --unit=lab-ps python3 /root/pssample.py /root/ps.txt'
need "install with smarthost, TSIG provider and restic password exits 0" do_install "$M"
activate "$M" > /dev/null 2>&1; log "activate: exit $?"
msh "$M" <<E > "$W/ops.log" 2>&1
printf '%s\n' '$STDIN_PW' | $MC user add carol@$DOMAIN --password-stdin
$MC user add bob@$DOMAIN > /root/bob.pw
$MC user passwd bob@$DOMAIN > /root/bob2.pw
printf '%s\n' '$STDIN_PW' | $MC user passwd bob@$DOMAIN --password-stdin
$MC backup; $MC backup list; $MC doctor; $MC dns check; $MC dkim rotate; $MC restore latest --yes; $MC upgrade --yes --download-dir $DL
$MC install --config /root/mail.env --yes --download-dir $DL
$MC doctor --notify; systemctl stop stalwart; $MC doctor --notify; systemctl start stalwart
chmod 600 /root/bob.pw /root/bob2.pw
systemctl kill --signal=TERM lab-ps; sleep 1
E
tail -n 5 "$W/ops.log"
[ -s "$R/root/ps.txt" ] && ok "control: the sampler recorded $(wc -l < "$R/root/ps.txt") distinct command lines" || { bad "control: the sampler recorded command lines"; finish; }
grep -q 'mailctl' "$R/root/ps.txt" && grep -q 'stalwart' "$R/root/ps.txt" && ok "control: mailctl and stalwart command lines are among them" || bad "control: mailctl and stalwart command lines are among them"

# every secret we know of
declare -A S=(
  [admin-password]=$(cred "$M" ADMIN_PASSWORD) [user-password]=$(cred "$M" USER_PASSWORD)
  [api-token]=$(cat "$R/etc/mailctl/api-token" 2>/dev/null) [restic-password]=$RESTIC_PW
  [smarthost-password]=$SH_PW [tsig-secret]=$TSIG [stdin-password]=$STDIN_PW [alert-url]=$ALERT_TOKEN [heartbeat-url]=$BEAT_TOKEN
  [generated-user-password]=$(cat "$R/root/bob.pw" 2>/dev/null) [second-generated-password]=$(cat "$R/root/bob2.pw" 2>/dev/null)
)
( umask 077; for k in "${!S[@]}"; do [ -n "${S[$k]}" ] && printf '%s\t%s\n' "$k" "${S[$k]}"; done > "$R/root/secrets.tsv" )
eq "control: eleven secrets are known to the test" "$(wc -l < "$R/root/secrets.tsv")" 11
grep -q 'curl' "$R/root/ps.txt" && ok "control: the sampler saw curl run for doctor --notify" || bad "control: the sampler saw curl run for doctor --notify"
scan() { msh "$M" <<'E'
# prints "<where> <secret name>" for every leak
while IFS=$'\t' read -r name val; do
  [ ${#val} -ge 8 ] || { echo "short $name"; continue; }
  grep -qF -- "$val" /root/ps.txt && echo "argv $name"
  journalctl --no-pager -o cat 2>/dev/null | grep -qF -- "$val" && echo "journal $name"
  grep -rlF -- "$val" /var/log 2>/dev/null | head -n 3 | sed "s/^/logfile:/; s/\$/ $name/"
  grep -rlF -- "$val" /etc /opt /usr/local /var /root /srv /run /tmp /home 2>/dev/null | grep -v '^/root/secrets.tsv$' | while read -r f; do
    runuser -u nobody -- test -r "$f" 2>/dev/null && echo "world-readable:$f $name"
  done
done < /root/secrets.tsv
exit 0
E
}
leaks=$(scan); echo "leaks: ${leaks:-none}"
eq "no secret in process arguments" "$(grep '^argv' <<< "$leaks")" ""
eq "no secret in the journal" "$(grep '^journal' <<< "$leaks")" ""
eq "no secret in a log file under /var/log" "$(grep '^logfile' <<< "$leaks")" ""
eq "no secret in a file that other users can read" "$(grep '^world-readable' <<< "$leaks")" ""
hasnt "no secret in the install output: admin password" "$(cat "$W/$M-install.log")" "${S[admin-password]}"
hasnt "no secret in the install output: restic password" "$(cat "$W/$M-install.log")" "$RESTIC_PW"
hasnt "no secret in the install output: TSIG secret" "$(cat "$W/$M-install.log")" "$TSIG"
for f in /etc/mailctl/config /etc/mailctl/api-token /etc/mailctl/restic-password /root/mailctl-credentials; do
  eq "$f is root 0600" "$(msh "$M" "$f" <<< 'stat -c "%a %U" "$1"')" "600 root"; done
others=$(msh "$M" <<< 'find /etc/mailctl /var/backups/mailctl /var/lib/stalwart -perm /o+rw ! -path "*/etc/stalwart" ! -path "*/etc/stalwart/config.json" 2>/dev/null | head -n 5')
# /var/backups/mailctl itself is 711 so that the server can reach its spool; the copy of /etc/stalwart holds only the database path
eq "nothing under /etc/mailctl, /var/backups/mailctl and /var/lib/stalwart can be read or written by other users" "$others" ""
eq "the stalwart environment has no secret another user could read from /proc" "$(msh "$M" <<< 'runuser -u nobody -- cat /proc/$(pgrep -x stalwart | head -n 1)/environ 2>/dev/null | wc -c')" 0

# MUTATION: plant the admin password in argv, the journal and a readable file; all three must be caught
msh "$M" <<'E'
v=$(sed -n 's/^ADMIN_PASSWORD=//p' /root/mailctl-credentials)
python3 /root/pssample.py /root/ps.txt & sp=$!
sleep 0.5; sh -c 'sleep 2' lab-leak "$v" & wait $!
kill -TERM $sp; wait $sp
logger -t lab-mutation "leak $v"
echo "$v" > /tmp/lab-leak; chmod 644 /tmp/lab-leak
sleep 1
E
leaks=$(scan); echo "after mutation: $leaks"
has "MUTATION: a secret passed as an argument is caught" "$leaks" "argv admin-password"
has "MUTATION: a secret written to the journal is caught" "$leaks" "journal admin-password"
has "MUTATION: a secret in a world-readable file is caught" "$leaks" "world-readable:/tmp/lab-leak admin-password"
finish
