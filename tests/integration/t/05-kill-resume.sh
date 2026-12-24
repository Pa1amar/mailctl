#!/usr/bin/env bash
# kill -9 of every process of `mailctl install` at seven different moments,
# then the same command again must finish the job. One machine per moment.
source "$(dirname "$0")/../lib.sh"
# name | shell condition inside the machine that triggers the kill
POINTS=(
  "apt|pgrep -x dpkg >/dev/null || pgrep -x apt-get >/dev/null"
  "release|[ -d /opt/stalwart/releases ]"
  "config|[ -e /etc/stalwart/config.json ]"
  "firstrun|pgrep -x stalwart >/dev/null"
  "token|[ -e /etc/mailctl/api-token ]"
  "service|systemctl is-active -q stalwart.service"
  "creds|[ -e /root/mailctl-credentials ]"
)
one() {
  local i=$1 name=${2%%|*} cond=${2#*|} m=$M$1 p="kill at '${2%%|*}':"
  boot "$m" || { bad "$p boot"; return; }
  conf "$m"
  msh "$m" "$cond" <<E > "$W/$m-kill.log" 2>&1
systemd-run --quiet --unit=lab-install --collect /bin/bash /root/mailctl install --config /root/mail.env --yes --download-dir $DL
for i in \$(seq 12000); do
  if eval "\$1"; then systemctl kill --signal=KILL lab-install; echo "killed after \$i polls"; exit 0; fi
  systemctl is-active -q lab-install || { echo "install ended before the trigger fired"; exit 9; }
  sleep 0.02
done
exit 8
E
  local krc=$?; sed "s/^/$p /" "$W/$m-kill.log"
  if [ $krc != 0 ]; then bad "$p the install was killed with SIGKILL at this point" "trigger did not fire (exit $krc)"; return; fi
  ok "$p the install was killed with SIGKILL at this point"
  sleep 1
  if do_install "$m"; then ok "$p running install again exits 0"; else bad "$p running install again exits 0" "$(tail -n 8 "$W/$m-install.log")"; return; fi
  machine_facts "$m" > "$W/$m-facts"
  eq "$p server active after resume" "$(fact "$W/$m-facts" stalwart_active)" active
  eq "$p server enabled after resume" "$(fact "$W/$m-facts" stalwart_enabled)" enabled
  eq "$p activation timer active after resume" "$(fact "$W/$m-facts" mailctl-activate.timer)" active/enabled
  eq "$p api-token present, 0600" "$(fact "$W/$m-facts" mode:/etc/mailctl/api-token)" "600 root"
  local k; for k in ADMIN_LOGIN ADMIN_PASSWORD USER_LOGIN USER_PASSWORD; do [ -n "$(cred "$m" $k)" ] || { bad "$p credentials file is complete" "no $k"; k=bad; break; }; done
  [ "$k" != bad ] && ok "$p credentials file is complete"
  t "$p the first user can log in with the password from the file" login_insecure "$m" "$(cred "$m" USER_LOGIN)" "$(pwfile "$m" USER_PASSWORD)"
  t "$p the administrator can log in with the password from the file" login_insecure "$m" "$(cred "$m" ADMIN_LOGIN)" "$(pwfile "$m" ADMIN_PASSWORD)" || true
  local s; s=$(uniq_subject "k$i")
  t "$p inbound mail is accepted" send_in "$m" "$s"
  t "$p and delivered" imap_find_insecure "$m" "$s" 40
  t "$p no recovery administrator remains" no_recovery_admin "$m"
  eq "$p ports as promised" "$(open_ports "$m" | tr -d ' ')" "[22,25,443,465,993]"
  has "$p dns show prints both DKIM keys" "$(mctl "$m" dns show 2>/dev/null | grep -c _domainkey)" 2
}
i=0
for pt in "${POINTS[@]}"; do i=$((i + 1)); one "$i" "$pt" > "$W/k$i.log" 2>&1 & done
wait
cat "$W"/k*.log
finish
