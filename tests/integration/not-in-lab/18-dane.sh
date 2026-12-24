#!/usr/bin/env bash
# DANE on outbound mail: other.test is DNSSEC-signed and publishes a TLSA
# record for its MX. Delivery must work with the right record and must stop
# when the record does not match the MX certificate.
source "$(dirname "$0")/../lib.sh"
need "boot with a signed other.test" boot "$M" --dnssec
conf "$M"
need "install exits 0" do_install "$M"
need "DNS published" publish_dns "$M"
need "activate exits 0" activate "$M"
ad=$(msh "$M" <<< 'dig +dnssec @127.0.0.1 _25._tcp.mx.other.test TLSA | grep -c "flags:.* ad[; ]"')
eq "lab: the machine's resolver validates the TLSA record of mx.other.test (ad flag)" "$ad" 1
hasnt "the server does not report DANE as disabled" "$(msh "$M" <<< 'journalctl -u stalwart --no-pager | grep -i "DANE has been disabled" | tail -n 1')" "disabled"
s=$(uniq_subject dane-ok)
t "submission accepted" send_out "$M" "$s" bob@other.test
if f=$(sink_wait "$M" "$s" 60); then ok "with a matching TLSA record the message is delivered"; eq "over TLS" "$(sink_meta "$f" | jq -r .tls)" true
else bad "with a matching TLSA record the message is delivered" "$(msh "$M" <<< 'journalctl -u stalwart --no-pager -n 300 | grep -i "dane\|tlsa\|delivery" | tail -n 6 | cut -c1-300')"; fi
# MUTATION: a TLSA record for a different key -> a DANE-aware sender must not deliver
inet dns "$M" set "_25._tcp.mx.other.test. 5 TLSA 3 1 1 $(printf 'x' | sha256sum | cut -d' ' -f1)"
sleep 8
s2=$(uniq_subject dane-bad)
send_out "$M" "$s2" bob@other.test > /dev/null 2>&1
tn "with a TLSA record that does not match, the message is not delivered" sink_wait "$M" "$s2" 25
msh "$M" <<< 'journalctl -u stalwart --no-pager --since "-1min" | grep -i "dane\|tlsa" | tail -n 3 | cut -c1-300'
finish
