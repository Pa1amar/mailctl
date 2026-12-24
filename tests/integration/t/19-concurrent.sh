#!/usr/bin/env bash
# Two runs of the same command at once must not damage anything: the second
# waits for the first and then finds nothing left to undo.
#   a  two `upgrade` (1.1.1 -> pinned) started 3 s apart
#   b  two `restore latest` , the second started while the first is working
source "$(dirname "$0")/../lib.sh"
wait_units() { # MACHINE UNIT... ; prints "unit=result/exitcode" for each
  msh "$1" "${@:2}" <<'E'
for u in "$@"; do
  for i in $(seq 1800); do case $(systemctl show -P SubState "$u") in exited|failed|dead) break;; esac; sleep 0.5; done
  echo "$u=$(systemctl show -P Result "$u")/$(systemctl show -P ExecMainStatus "$u")"
  journalctl -u "$u" -o cat --no-pager | tail -n 8 | sed "s/^/   $u: /"
done
E
}
upgrades() {
  local m=${M}a p="a (two upgrades):" s1 s2 out
  boot "$m" || { bad "$p boot"; return; }
  printf 'STALWART_VERSION=1.1.1\nSTALWART_SHA256_X86_64=e15ac79fbc9a80828bc6563bd1576245fcef66497ed5636d466a7f0c79912a19\nWEBUI_VERSION=2.0.6\nWEBUI_SHA256=33ad8fafba8a9f566c765f40339c1ddd411afe3a31c9a908073dfb2c178eb7f3\n' > "$(mroot "$m")/root/old.pins"
  conf "$m"
  MCTL0=/root/mailctl-111 INSTALL_ARGS="--pins /root/old.pins" do_install "$m" || { bad "$p install of 1.1.1"; tail -n 15 "$W/$m-install.log"; return; }
  s1=$(uniq_subject pre-a)
  send_in "$m" "$s1" >/dev/null && imap_find_insecure "$m" "$s1" 40 >/dev/null || { bad "$p mail before the upgrade"; return; }
  msh "$m" <<E
systemd-run --quiet --unit=lab-up1 --remain-after-exit /bin/bash /root/mailctl upgrade --yes --download-dir $DL
sleep 3
systemd-run --quiet --unit=lab-up2 --remain-after-exit /bin/bash /root/mailctl upgrade --yes --download-dir $DL
E
  out=$(wait_units "$m" lab-up1 lab-up2); echo "$out"
  has "$p the first upgrade exits 0" "$out" "lab-up1=success/0"
  has "$p the second upgrade exits 0" "$out" "lab-up2=success/0"
  local cur; cur=$(msh "$m" <<< 'readlink /opt/stalwart/current')
  [ -n "$cur" ] && [ "$cur" != releases/1.1.1 ] && [ "$cur" != releases/ ] && ok "$p the server is on the pinned release ($cur)" || bad "$p the server is on the pinned release" "current -> '$cur'"
  eq "$p the server is running" "$(msh "$m" <<< 'systemctl is-active stalwart')" active
  t "$p mail from before the upgrade is still there" imap_find_insecure "$m" "$s1" 60
  s2=$(uniq_subject post-a); t "$p inbound mail works afterwards" send_in "$m" "$s2"; t "$p and is delivered" imap_find_insecure "$m" "$s2" 40
  eq "$p ports" "$(open_ports "$m" | tr -d ' ')" "[22,25,443,465,993]"
}
restores() {
  local m=${M}b p="b (two restores):" s1 out
  boot "$m" || { bad "$p boot"; return; }
  conf "$m"
  do_install "$m" || { bad "$p install"; tail -n 15 "$W/$m-install.log"; return; }
  s1=$(uniq_subject pre-b)
  send_in "$m" "$s1" >/dev/null && imap_find_insecure "$m" "$s1" 40 >/dev/null || { bad "$p mail before the backup"; return; }
  mctl "$m" backup > "$W/$m-backup.log" 2>&1 || { bad "$p backup"; return; }
  msh "$m" <<'E'
systemd-run --quiet --unit=lab-re1 --remain-after-exit /usr/local/sbin/mailctl restore latest --yes
for i in $(seq 3000); do [ -e /var/backups/mailctl/pre-restore/.active ] && break; sleep 0.02; done
systemd-run --quiet --unit=lab-re2 --remain-after-exit /usr/local/sbin/mailctl restore latest --yes
E
  out=$(wait_units "$m" lab-re1 lab-re2); echo "$out"
  has "$p the first restore exits 0" "$out" "lab-re1=success/0"
  has "$p the second restore exits 0" "$out" "lab-re2=success/0"
  eq "$p the server is running" "$(msh "$m" <<< 'systemctl is-active stalwart')" active
  t "$p the mail from the backup is there" imap_find_insecure "$m" "$s1" 60
  t "$p no recovery administrator remains" no_recovery_admin "$m"
  eq "$p ports" "$(open_ports "$m" | tr -d ' ')" "[22,25,443,465,993]"
}
upgrades > "$W/a.log" 2>&1 &
restores > "$W/b.log" 2>&1 &
wait
cat "$W"/[ab].log
finish
