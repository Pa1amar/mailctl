#!/usr/bin/env bash
# A second `install` changes no password, key, account or DNS record.
source "$(dirname "$0")/../lib.sh"
full "$M"
R=$(mroot "$M")
s1=$(uniq_subject before); need "mail delivered before the second run" send_in "$M" "$s1"
snap() {
  echo "files: $(cd "$R" && sha256sum etc/mailctl/config etc/mailctl/api-token etc/mailctl/restic-password root/mailctl-credentials etc/stalwart/config.json 2>&1 | tr '\n' ' ')"
  echo "zone: $(mctl "$M" dns show 2>/dev/null | grep -v '^;' | sha256sum)"
  echo "users: $(mctl "$M" user list 2>/dev/null | sort | tr '\n' ' ')"
  echo "domains: $(mctl "$M" domain list 2>/dev/null | sort | tr '\n' ' ')"
  echo "live dns: $(inet dns "$M" dump | grep -v SOA | sort | sha256sum)"
  machine_facts "$M" | grep -v '^version='
  echo "cert: $(tls_ok "$M" 443 | jq -c '[.notAfter,.san]')"
}
snap > "$W/snap1"
before=$(msh "$M" <<< 'systemctl show stalwart -p ActiveEnterTimestampMonotonic --value')
t "second install exits 0" do_install "$M"
snap > "$W/snap2"
if diff "$W/snap1" "$W/snap2" > "$W/snap.diff"; then ok "second run changed no password, key, account, DNS record, unit state or certificate"
else bad "second run changed no password, key, account, DNS record, unit state or certificate" "$(cat "$W/snap.diff" | head -n 12)"; fi
hasnt "second run prints no password" "$(cat "$W/$M-install.log")" "$(cred "$M" USER_PASSWORD)"
t "the first user's original password still works" login_insecure "$M" "$(cred "$M" USER_LOGIN)" "$(pwfile "$M" USER_PASSWORD)"
t "mail from before is still there" imap_find "$M" "$s1" 30
t "no recovery administrator remains" no_recovery_admin "$M"
eq "ports unchanged" "$(open_ports "$M" | tr -d ' ')" "[22,25,443,465,993]"
t "third install exits 0" do_install "$M"
snap > "$W/snap3"; t "third run changed nothing either" diff "$W/snap1" "$W/snap3"
# MUTATION: the snapshot does notice a changed account and a changed DNS record
mctl "$M" user add "mut@$DOMAIN" > /dev/null 2>&1; inet dns "$M" add "mut.$DOMAIN. 5 A 203.0.113.99"
snap > "$W/snap4"; tn "MUTATION: a new account and a new DNS record are seen by the comparison" diff "$W/snap1" "$W/snap4"
finish
