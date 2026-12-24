#!/usr/bin/env bash
# A wrong checksum stops the install before anything of the server is installed.
source "$(dirname "$0")/../lib.sh"
ZERO=0000000000000000000000000000000000000000000000000000000000000000
nothing_installed() { # MACHINE
  msh "$1" <<'E'
r=0
[ -e /opt/stalwart/current ] && { echo "/opt/stalwart/current exists"; r=1; }
ls /opt/stalwart/releases/*/stalwart 2>/dev/null | grep . && { echo "a server binary was unpacked"; r=1; }
ls /opt/stalwart/share/* 2>/dev/null | grep . && { echo "WebUI or spam rules were installed"; r=1; }
systemctl cat stalwart.service >/dev/null 2>&1 && { echo "stalwart.service exists"; r=1; }
pgrep -x stalwart >/dev/null && { echo "stalwart is running"; r=1; }
[ -e /etc/mailctl/api-token ] && { echo "api-token exists"; r=1; }
[ -e /root/mailctl-credentials ] && { echo "credentials were written"; r=1; }
exit $r
E
}
pin() { # LETTER KEY
  local m=$M$1 p="wrong $2:"
  boot "$m" || { bad "$p boot"; return; }
  conf "$m"; echo "$2=$ZERO" > "$(mroot "$m")/root/bad.pins"
  if do_install "$m" --pins /root/bad.pins; then bad "$p install fails"; else ok "$p install fails (exit $?)"; fi
  tail -n 4 "$W/$m-install.log" | sed "s/^/$p /"
  grep -qi 'checksum\|sha-\?256\|mismatch' "$W/$m-install.log" && ok "$p the message names the checksum" || bad "$p the message names the checksum"
  t "$p nothing of the server was installed" nothing_installed "$m"
}
tampered() {
  local m=${M}e p="tampered file, right pins:"
  boot "$m" || { bad "$p boot"; return; }
  conf "$m"
  msh "$m" <<'E'
mkdir -p /root/dl; cp /lab/dl/*.* /root/dl/ 2>/dev/null
f=/root/dl/stalwart-x86_64-unknown-linux-gnu.tar.gz
printf '\x00' | dd of=$f bs=1 seek=$(( $(stat -c %s $f) / 2 )) conv=notrunc 2>/dev/null
E
  if DL=/root/dl do_install "$m"; then bad "$p install fails"; else ok "$p install fails (exit $?)"; fi
  tail -n 4 "$W/$m-install.log" | sed "s/^/$p /"
  t "$p nothing of the server was installed" nothing_installed "$m"
  t "$p control: the same machine installs fine from the untouched files" do_install "$m"
  tn "$p control: after the good install the 'nothing installed' check fails" nothing_installed "$m"
}
pin a STALWART_SHA256_X86_64 > "$W/a.log" 2>&1 &
pin b WEBUI_SHA256 > "$W/b.log" 2>&1 &
pin c CLI_SHA256_X86_64 > "$W/c.log" 2>&1 &
pin d SPAM_RULES_SHA256 > "$W/d.log" 2>&1 &
tampered > "$W/e.log" 2>&1 &
wait; cat "$W"/[abcde].log
finish
