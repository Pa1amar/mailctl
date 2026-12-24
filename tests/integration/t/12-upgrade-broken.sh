#!/usr/bin/env bash
# Upgrades that go wrong must roll back without losing mail:
#   a  new binary exits 1 at once
#   b  new binary is the real one with its tail cut off
#   c  new binary starts and never becomes healthy
#   d  kill -9 of `mailctl upgrade` (1.1.1 -> pinned) in the middle, then run it again
source "$(dirname "$0")/../lib.sh"

fake_release() { # MACHINE KIND -> /root/dl with a "9.9.9" server release and /root/bad.pins
  msh "$1" "$2" <<'E'
set -e
mkdir -p /root/dl/stalwart-9.9.9 /root/fake && cd /root/fake
case $1 in
  exit1) printf '#!/bin/sh\necho "lab: broken release" >&2\nexit 1\n' > stalwart ;;
  hang)  printf '#!/bin/sh\nexec sleep infinity\n' > stalwart ;;
  cut)   tar -xzf /lab/dl/stalwart-x86_64-unknown-linux-gnu.tar.gz stalwart; truncate -s 60% stalwart 2>/dev/null || truncate -s $(( $(stat -c %s stalwart) * 6 / 10 )) stalwart ;;
esac
chmod 755 stalwart
tar -czf /root/dl/stalwart-9.9.9/stalwart-x86_64-unknown-linux-gnu.tar.gz stalwart
for f in /lab/dl/*; do [ -f "$f" ] && ln -sf "$f" /root/dl/ ; done
printf 'STALWART_VERSION=9.9.9\nSTALWART_SHA256_X86_64=%s\n' "$(sha256sum /root/dl/stalwart-9.9.9/stalwart-x86_64-unknown-linux-gnu.tar.gz | cut -d' ' -f1)" > /root/bad.pins
E
}

broken() { # LETTER KIND
  local m=$M$1 kind=$2 p="$1 ($2):" s1 rc pp cur0
  boot "$m" || { bad "$p boot"; return; }
  conf "$m"
  do_install "$m" || { bad "$p install"; tail -n 15 "$W/$m-install.log"; return; }
  s1=$(uniq_subject "pre-$1")
  send_in "$m" "$s1" >/dev/null && imap_find_insecure "$m" "$s1" 40 >/dev/null || { bad "$p mail before the upgrade"; return; }
  fake_release "$m" "$kind" || { bad "$p building the broken release"; return; }
  cur0=$(msh "$m" <<< 'readlink /opt/stalwart/current')
  pump "$m" "$W/pump-$1" & pp=$!
  sleep 2
  MT=900 mctl "$m" upgrade --yes --pins /root/bad.pins --download-dir /root/dl > "$W/$m-upgrade.log" 2>&1; rc=$?
  sleep 3; pump_stop "$W/pump-$1" $pp
  tail -n 12 "$W/$m-upgrade.log" | sed "s/^/$p /"
  eq "$p the broken upgrade exits 1" $rc 1
  eq "$p current points at the old release again" "$(msh "$m" <<< 'readlink /opt/stalwart/current')" "$cur0"
  eq "$p the old server is running" "$(msh "$m" <<< 'systemctl is-active stalwart')" active
  has "$p the running binary is the old one" "$(msh "$m" <<< 'readlink -f /proc/$(pgrep -x stalwart | head -n 1)/exe')" "${cur0#releases/}"
  t "$p mail from before the upgrade is still there" imap_find_insecure "$m" "$s1" 60
  log "$p pump: $(wc -l < "$W/pump-$1") accepted, $(wc -l < "$W/pump-$1.refused") refused"
  t "$p every message accepted around the failed upgrade is in the mailbox" all_present "$m" "$W/pump-$1" 60
  eq "$p ports are open again after the rollback" "$(open_ports "$m" | tr -d ' ')" "[22,25,443,465,993]"
  t "$p no recovery administrator remains after the failed upgrade" no_recovery_admin "$m"
  local s2; s2=$(uniq_subject "post-$1")
  t "$p inbound mail works after the rollback" send_in "$m" "$s2"
  t "$p and is delivered" imap_find_insecure "$m" "$s2" 40
  t "$p a later good upgrade run (same version) still exits 0" mctl "$m" upgrade --yes --download-dir "$DL"
}

killed() {
  local m=${M}d p="d (kill -9):" s1 pp
  boot "$m" || { bad "$p boot"; return; }
  printf 'STALWART_VERSION=1.1.1\nSTALWART_SHA256_X86_64=e15ac79fbc9a80828bc6563bd1576245fcef66497ed5636d466a7f0c79912a19\nWEBUI_VERSION=2.0.6\nWEBUI_SHA256=33ad8fafba8a9f566c765f40339c1ddd411afe3a31c9a908073dfb2c178eb7f3\n' > "$(mroot "$m")/root/old.pins"
  conf "$m"
  MCTL0=/root/mailctl-111 INSTALL_ARGS="--pins /root/old.pins" do_install "$m" || { bad "$p install of 1.1.1"; tail -n 15 "$W/$m-install.log"; return; }
  s1=$(uniq_subject pre-d)
  send_in "$m" "$s1" >/dev/null && imap_find_insecure "$m" "$s1" 40 >/dev/null || { bad "$p mail before the upgrade"; return; }
  pump "$m" "$W/pump-d" & pp=$!
  sleep 2
  # run the upgrade as a unit and kill every process of it the moment the old server stops
  msh "$m" <<E > "$W/$m-kill.log" 2>&1
systemd-run --quiet --unit=lab-upgrade --collect /bin/bash /root/mailctl upgrade --yes --download-dir $DL
for i in \$(seq 6000); do
  systemctl is-active -q stalwart || break
  systemctl is-active -q lab-upgrade || { echo "the upgrade ended before the server ever stopped"; exit 9; }
  sleep 0.05
done
systemctl kill --signal=KILL lab-upgrade; echo "killed after \$i polls; stalwart: \$(systemctl is-active stalwart); current: \$(readlink /opt/stalwart/current)"
E
  local krc=$?; cat "$W/$m-kill.log"
  [ $krc = 0 ] && ok "$p the upgrade was killed with SIGKILL while the server was down" || { bad "$p the upgrade was killed with SIGKILL while the server was down"; }
  t "$p no recovery administrator is left by the killed upgrade" no_recovery_admin "$m"
  MT=900 mctl0 "$m" upgrade --yes --download-dir "$DL" > "$W/$m-upgrade2.log" 2>&1; local rc=$?
  sleep 3; pump_stop "$W/pump-d" $pp
  tail -n 12 "$W/$m-upgrade2.log" | sed "s/^/$p /"
  eq "$p running upgrade again exits 0" $rc 0
  local cur; cur=$(msh "$m" <<< 'readlink /opt/stalwart/current')
  [ "$cur" != releases/1.1.1 ] && ok "$p the server is on the pinned release ($cur)" || bad "$p the server is on the pinned release" "$cur"
  eq "$p the server is running" "$(msh "$m" <<< 'systemctl is-active stalwart')" active
  t "$p mail from before the upgrade is still there" imap_find_insecure "$m" "$s1" 60
  log "$p pump: $(wc -l < "$W/pump-d") accepted, $(wc -l < "$W/pump-d.refused") refused"
  t "$p every message accepted around the killed upgrade is in the mailbox" all_present "$m" "$W/pump-d" 60
  eq "$p ports are open again" "$(open_ports "$m" | tr -d ' ')" "[22,25,443,465,993]"
  t "$p no recovery administrator remains" no_recovery_admin "$m"
}
broken a exit1 > "$W/a.log" 2>&1 &
broken b cut > "$W/b.log" 2>&1 &
broken c hang > "$W/c.log" 2>&1 &
killed > "$W/d.log" 2>&1 &
wait
cat "$W"/[abcd].log
finish
