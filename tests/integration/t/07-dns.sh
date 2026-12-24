#!/usr/bin/env bash
# DNS automation over RFC 2136 + TSIG: records created by the server itself,
# existing MX/SPF/DMARC of another provider protected, token removed after
# setup (or kept on request). Three machines in parallel.
source "$(dirname "$0")/../lib.sh"
FOREIGN_MX="20 mx.oldprovider.test."
FOREIGN_SPF='"v=spf1 include:_spf.oldprovider.test ~all"'
FOREIGN_DMARC='"v=DMARC1; p=reject; rua=mailto:dmarc@oldprovider.test"'
live() { inet x "$1" dig +short @"$I4" "$2" "$3" | sort | tr '\n' ' ' | sed 's/ $//'; }
preload() {
  inet dns "$1" add "$DOMAIN. 300 MX $FOREIGN_MX" "$DOMAIN. 300 TXT $FOREIGN_SPF" "_dmarc.$DOMAIN. 300 TXT $FOREIGN_DMARC"
}
provider() { # MACHINE: the user's provider file
  local f; f=$(mroot "$1")/root/dns-provider.json
  ( umask 077; inet tsig-json "$1" > "$f" ); sha256sum < "$f"
}
dns_check_ok() { # MACHINE: retries, the lab caches for 5 s
  local i; for i in 1 2 3 4 5 6; do mctl "$1" dns check > "$W/$1-check.txt" 2>&1 && return 0; sleep 5; done; cat "$W/$1-check.txt"; return 1
}
# server_has_dns_object MACHINE: asks the local management API; prints the JSON
dns_objects() {
  msh "$1" <<'E'
tok=$(cat /etc/mailctl/api-token 2>/dev/null)
curl -s -m 10 -H "Authorization: Bearer $tok" -H 'Content-Type: application/json' http://127.0.0.1:8080/jmap \
  -d '{"using":["urn:ietf:params:jmap:core","urn:stalwart:jmap"],"methodCalls":[["x:DnsServer/get",{"ids":null},"0"]]}'
E
}
secret_on_disk() { # MACHINE: files outside the user's own that contain the TSIG secret
  local s; s=$(ienv "$1" TSIG_SECRET)
  msh "$1" <<E
grep -rlF -- '$s' /etc /opt /root /var/lib/stalwart /var/backups /usr/local /run /tmp 2>/dev/null | grep -v '^/root/dns-provider.json$'
exit 0
E
}

# ---------- A: foreign records, no TAKE_OVER_DNS -> they must survive
A() {
  local m=${M}a h
  boot "$m" || { bad "A: boot"; return; }
  preload "$m"; h=$(provider "$m")
  conf "$m" DNS_PROVIDER_FILE=/root/dns-provider.json
  do_install "$m"; log "A: install exit code $? (not asserted: the contract does not say whether this stops the install)"
  tail -n 12 "$W/$m-install.log"
  sleep 3
  eq "A: foreign MX is untouched without TAKE_OVER_DNS" "$(live "$m" "$DOMAIN" MX)" "$FOREIGN_MX"
  eq "A: foreign SPF is untouched without TAKE_OVER_DNS" "$(live "$m" "$DOMAIN" TXT | grep -o '"v=spf1[^"]*"')" "$FOREIGN_SPF"
  eq "A: foreign DMARC is untouched without TAKE_OVER_DNS" "$(live "$m" "_dmarc.$DOMAIN" TXT)" "$FOREIGN_DMARC"
  eq "A: the user's provider file is left alone" "$(sha256sum < "$(mroot "$m")/root/dns-provider.json")" "$h"
  if [ -x "$(mroot "$m")$MC" ]; then
    mctl "$m" dns check > "$W/$m-check.txt" 2>&1; local rc=$?
    [ $rc != 0 ] && ok "A: dns check fails while the MX points elsewhere (exit $rc)" || bad "A: dns check fails while the MX points elsewhere"
    has "A: dns check marks a record WRONG" "$(cat "$W/$m-check.txt")" WRONG
    # second run must not take over either
    do_install "$m"; sleep 3
    eq "A: foreign MX still untouched after a second install run" "$(live "$m" "$DOMAIN" MX)" "$FOREIGN_MX"
  fi
}
# ---------- B: foreign records + TAKE_OVER_DNS=yes -> replaced, cert issued, token removed
B() {
  local m=${M}b h
  boot "$m" || { bad "B: boot"; return; }
  preload "$m"; h=$(provider "$m")
  conf "$m" DNS_PROVIDER_FILE=/root/dns-provider.json TAKE_OVER_DNS=yes
  t "B: install with a TSIG provider and TAKE_OVER_DNS=yes exits 0" do_install "$m" || { tail -n 20 "$W/$m-install.log"; return; }
  # the installer leaves the mail host's A/AAAA to the user ("still to add by hand")
  inet dns "$m" set "$MAILHOST. 5 A $M4" "$MAILHOST. 5 AAAA $M6"
  log "B: DMARC in live DNS after the take-over: '$(live "$m" "_dmarc.$DOMAIN" TXT)' (the contract leaves DMARC to the user)"
  mctl "$m" dns check > "$W/$m-check0.txt" 2>&1
  [ "$(live "$m" "_dmarc.$DOMAIN" TXT | grep -c 'p=none')" = 1 ] || has "B: dns check reports a DMARC record that differs from 'dns show' as WRONG" "$(grep -i dmarc "$W/$m-check0.txt")" WRONG
  inet dns "$m" set "_dmarc.$DOMAIN. 5 TXT \"v=DMARC1; p=none; rua=mailto:postmaster@$DOMAIN\""
  t "B: dns check exits 0 with only A/AAAA (and DMARC) added by hand" dns_check_ok "$m"
  eq "B: MX now points at the mail host" "$(live "$m" "$DOMAIN" MX)" "10 $MAILHOST."
  hasnt "B: the foreign SPF is gone" "$(live "$m" "$DOMAIN" TXT)" oldprovider
  t "B: activate gets a trusted certificate with DNS managed by the server" activate "$m"
  t "B: 443 serves the trusted certificate" tls_ok "$m" 443
  local cfg; cfg=$(cat "$(mroot "$m")/etc/mailctl/config")
  eq "B: neither DNS_PROVIDER_FILE nor DNS_TOKEN is set in /etc/mailctl/config" "$(grep -E '^(DNS_PROVIDER_FILE|DNS_TOKEN)=' <<< "$cfg")" ""
  eq "B: the user's provider file is left alone" "$(sha256sum < "$(mroot "$m")/root/dns-provider.json")" "$h"
  eq "B: the TSIG secret is in no file under /etc, /opt, /root, /run, /tmp except the user's own" "$(secret_on_disk "$m" | grep -v '^/var/lib/stalwart/')" ""
  eq "B: the TSIG secret is in no file of the data directory after the token was removed" "$(secret_on_disk "$m" | grep '^/var/lib/stalwart/' | tr '\n' ' ')" ""
  hasnt "B: without KEEP_DNS_TOKEN dns show lists no TLSA record" "$(mctl "$m" dns show 2>/dev/null)" " IN TLSA "
  t "B: a backup taken after the token was removed exits 0" mctl "$m" backup
  eq "B: that backup does not contain the TSIG secret" "$(secret_on_disk "$m" | grep '^/var/backups/' | tr '\n' ' ')" ""
  local o; o=$(dns_objects "$m"); echo "B: DnsServer objects: $(head -c 400 <<< "$o")"
  has "B: the management API answers the DnsServer query" "$o" '"list"'
  eq "B: no DnsServer object remains on the server" "$(jq -c '.methodResponses[0][1].list' <<< "$o" 2>/dev/null)" "[]"
  # MUTATION: dns check must notice a flipped and a deleted record
  local mx; mx=$(live "$m" "$DOMAIN" MX)
  inet dns "$m" set "$DOMAIN. 5 MX 10 evil.other.test."; sleep 7
  mctl "$m" dns check > "$W/$m-check2.txt" 2>&1; local rc=$?
  [ $rc != 0 ] && ok "B: MUTATION: flipped MX makes dns check fail (exit $rc)" || bad "B: MUTATION: flipped MX makes dns check fail"
  has "B: MUTATION: the flipped MX is reported as WRONG" "$(grep -i 'MX' "$W/$m-check2.txt")" WRONG
  inet dns "$m" del "$DOMAIN. MX"; sleep 7
  mctl "$m" dns check > "$W/$m-check3.txt" 2>&1
  has "B: MUTATION: the deleted MX is reported as MISSING" "$(grep -i 'MX' "$W/$m-check3.txt")" MISSING
  inet dns "$m" add "$DOMAIN. 5 MX $mx"
  t "B: with the MX restored dns check passes again" dns_check_ok "$m"
}
# ---------- C: empty zone + KEEP_DNS_TOKEN=yes -> records created, token kept
C() {
  local m=${M}c
  boot "$m" || { bad "C: boot"; return; }
  provider "$m" >/dev/null
  conf "$m" DNS_PROVIDER_FILE=/root/dns-provider.json KEEP_DNS_TOKEN=yes
  t "C: install with KEEP_DNS_TOKEN=yes exits 0" do_install "$m" || { tail -n 20 "$W/$m-install.log"; return; }
  # the installer leaves the mail host's A/AAAA to the user ("still to add by hand")
  inet dns "$m" set "$MAILHOST. 5 A $M4" "$MAILHOST. 5 AAAA $M6"
  has "C: both DKIM keys were published through TSIG" "$(inet dns "$m" dump | grep -c '_domainkey')" 2
  eq "C: MX was published through TSIG" "$(live "$m" "$DOMAIN" MX)" "10 $MAILHOST."
  log "C: DMARC in live DNS after install: '$(live "$m" "_dmarc.$DOMAIN" TXT)' (the installer leaves it to the user)"
  inet dns "$m" set "_dmarc.$DOMAIN. 5 TXT \"v=DMARC1; p=none; rua=mailto:postmaster@$DOMAIN\""
  t "C: dns check exits 0 with only A/AAAA and DMARC added by hand" dns_check_ok "$m"
  local o; o=$(dns_objects "$m")
  [ "$(jq -r '.methodResponses[0][1].list | length' <<< "$o" 2>/dev/null)" = 1 ] && ok "C: the DnsServer object is kept" || bad "C: the DnsServer object is kept" "$(head -c 300 <<< "$o")"
  hasnt "C: the API does not hand the TSIG secret back in clear" "$o" "$(ienv "$m" TSIG_SECRET)"
  t "C: activate gets a trusted certificate" activate "$m"
  local z i; for i in 1 2 3 4 5 6; do z=$(mctl "$m" dns show 2>/dev/null); grep -q ' IN TLSA ' <<< "$z" && break; sleep 5; done
  has "C: with KEEP_DNS_TOKEN=yes dns show lists TLSA records once the certificate exists" "$z" " IN TLSA "
  for i in 1 2 3 4 5 6 7 8; do [ -n "$(live "$m" "_25._tcp.$MAILHOST" TLSA)" ] && break; sleep 5; done
  [ -n "$(live "$m" "_25._tcp.$MAILHOST" TLSA)" ] && ok "C: the server published the TLSA record of port 25 itself" || bad "C: the server published the TLSA record of port 25 itself" "$(inet dns "$m" dump | grep -i tlsa | head -n 5)"
  t "C: dns check still exits 0 with the TLSA records in the list" dns_check_ok "$m"
}
A > "$W/A.log" 2>&1 & B > "$W/B.log" 2>&1 & C > "$W/C.log" 2>&1 &
wait
cat "$W/A.log" "$W/B.log" "$W/C.log"
finish
