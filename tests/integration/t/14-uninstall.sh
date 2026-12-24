#!/usr/bin/env bash
# uninstall keeps the data unless --purge; unrelated services stay.
source "$(dirname "$0")/../lib.sh"
unrelated() { msh "$1" <<'E'
cat > /etc/systemd/system/lab-unrelated.service <<U
[Service]
ExecStart=/usr/bin/python3 -m http.server 8444 --bind 127.0.0.1
[Install]
WantedBy=multi-user.target
U
systemctl daemon-reload; systemctl enable --now lab-unrelated.service
echo '# lab' > /etc/cron.d/lab-unrelated
E
}
gone() { msh "$1" <<'E'
r=0
pgrep -x stalwart >/dev/null && { echo "stalwart still runs"; r=1; }
for u in stalwart.service mailctl-activate.timer mailctl-backup.timer mailctl-doctor.timer; do
  [ "$(systemctl is-active $u 2>/dev/null)" = active ] && { echo "$u still active"; r=1; }
  [ "$(systemctl is-enabled $u 2>/dev/null)" = enabled ] && { echo "$u still enabled"; r=1; }
done
exit $r
E
}
still_unrelated() { msh "$1" <<'E'
[ "$(systemctl is-active lab-unrelated)" = active ] && [ "$(systemctl is-enabled lab-unrelated)" = enabled ] && [ -e /etc/cron.d/lab-unrelated ] && systemctl is-active -q ssh.socket
E
}
keep() {
  local m=${M}a p="keep data:" s
  boot "$m" || { bad "$p boot"; return; }
  conf "$m"; unrelated "$m"
  do_install "$m" || { bad "$p install"; return; }
  s=$(uniq_subject keep); send_in "$m" "$s" > /dev/null; imap_find_insecure "$m" "$s" 40 > /dev/null || { bad "$p mail before uninstall"; return; }
  cp "$(mroot "$m")/root/mailctl-credentials" "$W/$m-cred"
  mctl "$m" uninstall > /dev/null 2>&1; eq "$p uninstall without a terminal and without --yes exits 2" $? 2
  eq "$p and the server keeps running" "$(msh "$m" <<< 'systemctl is-active stalwart')" active
  t "$p uninstall --yes exits 0" mctl "$m" uninstall --yes
  t "$p server and timers are stopped and disabled" gone "$m"
  [ -n "$(ls -A "$(mroot "$m")/var/lib/stalwart" 2>/dev/null)" ] && ok "$p /var/lib/stalwart is kept" || bad "$p /var/lib/stalwart is kept"
  eq "$p mail ports are closed, SSH still open" "$(open_ports "$m" | tr -d ' ')" "[22]"
  t "$p the unrelated service, cron file and ssh.socket are untouched" still_unrelated "$m"
  # the kept data is usable: install again and find the old mail with the old password
  if do_install "$m"; then ok "$p install on top of the kept data exits 0"; else bad "$p install on top of the kept data exits 0" "$(tail -n 6 "$W/$m-install.log")"; return; fi
  cp "$W/$m-cred" "$W/$m-old.cred"; sed -n 's/^USER_PASSWORD=//p' "$W/$m-cred" > "$W/$m-old.pw"
  t "$p the old password works after the reinstall" login_insecure "$m" "alice@$DOMAIN" "$W/$m-old.pw"
  t "$p the old mail is there after the reinstall" imap_as "$m" "alice@$DOMAIN" "$W/$m-old.pw" "$s" 30
  t "$p no recovery administrator remains" no_recovery_admin "$m"
}
purge() {
  local m=${M}b p="purge:" left
  boot "$m" || { bad "$p boot"; return; }
  conf "$m" RESTIC_REPOSITORY=/srv/restic; unrelated "$m"
  do_install "$m" || { bad "$p install"; return; }
  mctl "$m" backup > /dev/null 2>&1
  t "$p uninstall --purge --yes exits 0" mctl "$m" uninstall --purge --yes
  t "$p server and timers are stopped and disabled" gone "$m"
  left=$(msh "$m" <<< 'ls -d /var/lib/stalwart /etc/stalwart /etc/mailctl /opt/stalwart /var/backups/mailctl /usr/local/sbin/mailctl /root/mailctl-credentials 2>/dev/null; systemctl cat stalwart.service mailctl-backup.timer 2>/dev/null | head -n 2; exit 0')
  eq "$p data, configuration, binaries, backups, credentials and units are gone" "$left" ""
  [ -e "$(mroot "$m")/srv/restic/config" ] && ok "$p the off-site repository is not touched" || bad "$p the off-site repository is not touched"
  eq "$p mail ports are closed, SSH still open" "$(open_ports "$m" | tr -d ' ')" "[22]"
  t "$p the unrelated service, cron file and ssh.socket are untouched" still_unrelated "$m"
  t "$p a fresh install works afterwards" do_install "$m"
}
keep > "$W/a.log" 2>&1 & purge > "$W/b.log" 2>&1 &
wait; cat "$W/a.log" "$W/b.log"
finish
