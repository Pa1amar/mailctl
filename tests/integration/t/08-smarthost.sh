#!/usr/bin/env bash
# All outbound mail through an authenticated smarthost (587, STARTTLS, AUTH).
source "$(dirname "$0")/../lib.sh"
need "boot" boot "$M"
SH_PW=$(ienv "$M" SMARTHOST_PASSWORD)
conf "$M" SMARTHOST_HOST=relay.other.test SMARTHOST_PORT=587 SMARTHOST_USER=relayuser "SMARTHOST_PASSWORD=$SH_PW" SMARTHOST_SPF=include:relay.other.test
need "install with a smarthost exits 0" do_install "$M"
hasnt "the smarthost password is not in the install output" "$(cat "$W/$M-install.log")" "$SH_PW"
need "DNS published" publish_dns "$M"
need "activate exits 0" activate "$M"
has "SPF in dns show includes SMARTHOST_SPF" "$(grep -i 'v=spf1' "$W/$M-zone.txt" | grep "^$DOMAIN\.")" "include:relay.other.test"
for rcpt in bob@other.test carol@elsewhere.test; do
  s=$(uniq_subject "relay-${rcpt#*@}")
  t "submission for $rcpt is accepted" send_out "$M" "$s" "$rcpt"
  if f=$(sink_wait "$M" "$s" 90); then
    meta=$(sink_meta "$f"); echo "$meta"
    eq "$rcpt: delivered through the smarthost, not directly" "$(jq -r .role <<< "$meta")" relay
    eq "$rcpt: the server authenticated as SMARTHOST_USER" "$(jq -r .auth_user <<< "$meta")" relayuser
    eq "$rcpt: the relay session used TLS" "$(jq -r .tls <<< "$meta")" true
    t "$rcpt: both DKIM signatures verify on the relayed message" dkim_ok "$M" "$f"
  else
    bad "$rcpt: message reached the smarthost (the lab CA from ACME_CA_FILE signs its certificate)" "$(msh "$M" <<< 'journalctl -u stalwart --no-pager -n 400 | grep -i "relay\|tls\|certificate\|delivery" | tail -n 8 | cut -c1-300')"
  fi
done
eq "nothing went to the MX of other.test directly" "$(inet mails "$M" list | grep -c '"role": "mx"')" 0
# MUTATION: with a wrong relay password nothing may arrive
n0=$(inet mails "$M" count)
R=$(mroot "$M"); sed -i 's/^SMARTHOST_PASSWORD=.*/SMARTHOST_PASSWORD=wrong-password/' "$R/root/mail.env"
do_install "$M"; log "re-install with a wrong smarthost password: exit $?"
s=$(uniq_subject wrongpw); send_out "$M" "$s" bob@other.test > /dev/null 2>&1
tn "MUTATION: with a wrong smarthost password the message does not get out" sink_wait "$M" "$s" 15
finish
