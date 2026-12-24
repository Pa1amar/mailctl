#!/usr/bin/env bash
# A machine that already uses UFW: the user's rules and services survive
# install and uninstall.
source "$(dirname "$0")/../lib.sh"
need "boot" boot "$M"; conf "$M"
msh "$M" <<'E' > "$W/ufw-setup.log" 2>&1
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq; apt-get install -y -qq ufw
ufw allow 22/tcp; ufw allow 8443/tcp; ufw deny from 198.51.100.7; ufw limit 2222/tcp
ufw --force enable
systemd-run --quiet --unit=lab-web python3 -m http.server 8443 --bind ::
ufw status verbose
E
st0=$(msh "$M" <<< 'ufw status | grep -c "^Status: active"')
if [ "$st0" != 1 ]; then tail -n 20 "$W/ufw-setup.log"; bad "lab: UFW could be enabled in the machine before install"; finish; fi
ok "lab: UFW is active with the user's rules before install"
rules() { msh "$M" <<< 'ufw show added | grep -E "22/tcp|8443/tcp|198.51.100.7|2222/tcp" | sort'; }
r0=$(rules); echo "$r0"
eq "control: four user rules are present before install" "$(wc -l <<< "$r0")" 4
t "before install the user's port 8443 is reachable from outside" port_open "$M" 8443
need "install exits 0 on a machine with UFW" do_install "$M"
eq "the user's UFW rules are all still there" "$(rules)" "$r0"
eq "UFW is still active" "$(msh "$M" <<< 'ufw status | grep -c "^Status: active"')" 1
eq "exactly SSH, the mail ports and the user's 8443 are reachable" "$(open_ports "$M" | tr -d ' ')" "[22,25,443,465,993,8443]"
eq "the same over IPv6" "$(open_ports "$M" "$M6" | tr -d ' ')" "[22,25,443,465,993,8443]"
eq "the user's service still runs" "$(msh "$M" <<< 'systemctl is-active lab-web')" active
s=$(uniq_subject ufw); t "inbound mail passes the firewall" send_in "$M" "$s"
t "second install exits 0" do_install "$M"
eq "rules unchanged by the second run" "$(rules)" "$r0"
t "uninstall --yes exits 0" mctl "$M" uninstall --yes
eq "after uninstall the user's rules are still there" "$(rules)" "$r0"
eq "after uninstall UFW is still active" "$(msh "$M" <<< 'ufw status | grep -c "^Status: active"')" 1
eq "after uninstall SSH and 8443 stay reachable, the mail ports are closed" "$(open_ports "$M" | tr -d ' ')" "[22,8443]"
finish
