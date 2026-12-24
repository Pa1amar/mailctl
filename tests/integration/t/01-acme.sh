#!/usr/bin/env bash
# Fresh unattended install without any DNS; then DNS appears and the server
# gets a certificate from the ACME CA (Pebble, TLS-ALPN-01) on its own.
source "$(dirname "$0")/../lib.sh"
need "boot" boot "$M"
conf "$M"
R=$(mroot "$M")

# --- usage and dry run
mctl0 "$M" install --config /root/mail.env --download-dir "$DL" > "$W/noyes.log" 2>&1
eq "install without a terminal and without --yes exits 2" $? 2
mctl0 "$M" frobnicate > /dev/null 2>&1; eq "an unknown command exits 2" $? 2
{ cat "$R/root/mail.env"; echo "NO_SUCH_SETTING=1"; } > "$R/root/bad.env"
tn "an unknown key in the config is an error" mctl0 "$M" install --config /root/bad.env --yes --dry-run --download-dir "$DL"
snap() { msh "$M" <<'E'
dpkg-query -W 2>/dev/null | sha256sum
ls -A /etc /opt /usr/local/sbin /etc/systemd/system /var/lib /root | sha256sum
systemctl list-unit-files --no-legend 2>/dev/null | grep -v '^run-' | sha256sum
(command -v nft >/dev/null && nft list ruleset) 2>/dev/null | sha256sum
E
}
b=$(snap)
t "install --dry-run exits 0" mctl0 "$M" install --config /root/mail.env --yes --dry-run --download-dir "$DL"
eq "--dry-run changed no package, file, unit or firewall rule" "$(snap)" "$b"
t "settings can be given as flags (--domain, --first-user) in a dry run" \
  mctl0 "$M" install --yes --dry-run --download-dir "$DL" --domain "$DOMAIN" --first-user alice --public-ipv4 "$M4"

# --- install with no DNS records at all
need "install without DNS exits 0" do_install "$M"
hasnt "the admin password is not printed when there is no terminal" "$(cat "$W/$M-install.log")" "$(cred "$M" ADMIN_PASSWORD)"
machine_facts "$M" > "$W/facts"; cat "$W/facts"
eq "stalwart.service is active" "$(fact "$W/facts" stalwart_active)" active
eq "stalwart.service is enabled (starts after a reboot)" "$(fact "$W/facts" stalwart_enabled)" enabled
for u in mailctl-activate.timer mailctl-backup.timer mailctl-doctor.timer; do eq "$u is active and enabled" "$(fact "$W/facts" "$u")" active/enabled; done
eq "mailctl installed itself to /usr/local/sbin" "$(fact "$W/facts" mailctl_installed)" yes
for f in /etc/mailctl/config /etc/mailctl/api-token /etc/mailctl/restic-password /root/mailctl-credentials; do
  eq "$f is root 0600" "$(fact "$W/facts" "mode:$f")" "600 root"; done
for k in ADMIN_LOGIN ADMIN_PASSWORD USER_LOGIN USER_PASSWORD; do
  [ -n "$(cred "$M" $k)" ] && ok "credentials file has $k" || bad "credentials file has $k"; done
[ "$(cred "$M" ADMIN_PASSWORD)" != "$(cred "$M" USER_PASSWORD)" ] && ok "admin and user passwords differ" || bad "admin and user passwords differ"
t "the first user can log in over IMAP (certificate not yet trusted)" login_insecure "$M" "$(cred "$M" USER_LOGIN)" "$(pwfile "$M" USER_PASSWORD)"
t "no recovery administrator remains" no_recovery_admin "$M"
zone=$(mctl "$M" dns show 2>/dev/null)
for needle in "IN MX" "v=spf1" "v=DMARC1; p=none" "k=rsa" "k=ed25519" "v=STSv1" "v=TLSRPTv1" "$MAILHOST. IN A $M4" "$MAILHOST. IN AAAA $M6"; do
  has "dns show prints: $needle" "$zone" "$needle"; done
eq "dns show starts with \$TTL 3600" "$(head -n 1 <<< "$zone")" '$TTL 3600'
mctl "$M" dns check > "$W/check0.txt" 2>&1; rc=$?
[ $rc != 0 ] && ok "dns check fails while the records are missing (exit $rc)" || bad "dns check fails while the records are missing"
has "dns check names missing records" "$(cat "$W/check0.txt")" MISSING
tn "activate fails without DNS" mctl "$M" activate
tn "no trusted certificate is served yet" tls_ok "$M" 443

# --- DNS appears; the timer's job must get the certificate without `mailctl activate`
need "zone from 'dns show' loads into the DNS server" publish_dns "$M"
mctl "$M" dns check > "$W/check1.txt" 2>&1; rc=$?
for i in 1 2 3 4; do [ $rc = 0 ] && break; sleep 5; mctl "$M" dns check > "$W/check1.txt" 2>&1; rc=$?; done
eq "dns check exits 0 once the records are live" $rc 0
hasnt "dns check reports nothing MISSING" "$(cat "$W/check1.txt")" MISSING
hasnt "dns check reports nothing WRONG" "$(cat "$W/check1.txt")" WRONG
msh "$M" <<< 'systemctl start mailctl-activate.service' > "$W/timer-run.log" 2>&1
got=1; for i in $(seq 45); do tls_ok "$M" 443 > "$W/tls443.json" 2>&1 && { got=0; break; }; sleep 2; done
eq "after the activation job ran, 443 serves a certificate that chains to the ACME CA" $got 0
cat "$W/tls443.json"
has "the certificate names the mail host" "$(cat "$W/tls443.json")" "$MAILHOST"
t "465 serves the trusted certificate" tls_ok "$M" 465
t "993 serves the trusted certificate" tls_ok "$M" 993
t "25 serves it after STARTTLS" tls_ok "$M" 25 --starttls-smtp
tn "MUTATION: the same check against a different CA (the lab CA) fails" \
  ext "$M" tlscheck.py --host "$M4" --port 443 --name "$MAILHOST" --ca "$(ienv "$M" LAB_CA)"
tn "MUTATION: the same check for a different host name fails" \
  ext "$M" tlscheck.py --host "$M4" --port 443 --name wrong.example.test --ca "$(root_ca "$M")"
t "activate exits 0 now" mctl "$M" activate
tn "port 80 is closed and no DNS provider is configured, so the CA can only have validated with TLS-ALPN-01 on 443" port_open "$M" 80
# MTA-STS policy host
sts=$(inet x "$M" curl -s -m 10 --cacert "$(root_ca "$M")" --resolve "mta-sts.$DOMAIN:443:$M4" "https://mta-sts.$DOMAIN/.well-known/mta-sts.txt")
has "mta-sts.$DOMAIN serves a policy over trusted HTTPS" "$sts" "version: STSv1"
has "the MTA-STS policy starts in testing mode" "$sts" "mode: testing"
has "the MTA-STS policy names the mail host" "$sts" "mx: $MAILHOST"
mctl "$M" doctor > "$W/doctor.txt" 2>&1; rc=$?; tail -n 25 "$W/doctor.txt"
case $rc in 0|1) ok "doctor reports no failure on the activated server (exit $rc)";; *) bad "doctor reports no failure on the activated server" "exit $rc";; esac
msh "$M" <<< 'systemctl stop stalwart'
mctl "$M" doctor > "$W/doctor2.txt" 2>&1; eq "MUTATION: with the service stopped doctor exits 3" $? 3
finish
