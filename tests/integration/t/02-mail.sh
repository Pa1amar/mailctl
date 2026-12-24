#!/usr/bin/env bash
# Mail in and out through the real protocols, DKIM (both keys) verified with
# dkimpy against live DNS, SPF, open-relay refusal.
source "$(dirname "$0")/../lib.sh"
full "$M"
CA=$(root_ca "$M"); U=$(cred "$M" USER_LOGIN); PW=$(pwfile "$M" USER_PASSWORD)
eq "first user's login is the full address" "$U" "alice@$DOMAIN"

# --- inbound: an outside server (203.0.113.1, SPF pass for other.test) delivers
for rc in "alice@$DOMAIN" "postmaster@$DOMAIN" "abuse@$DOMAIN"; do
  s=$(uniq_subject "in-${rc%%@*}")
  t "inbound to $rc is accepted on port 25" send_in "$M" "$s" "$rc"
  t "inbound to $rc is in the first user's mailbox (IMAP 993, trusted certificate)" imap_find "$M" "$s" 40 "$W/in-${rc%%@*}.eml"
done
if [ -s "$W/in-alice.eml" ]; then
  ar=$(tr -d '\r' < "$W/in-alice.eml" | sed -n '/^Authentication-Results:/I,/^[^ \t]/p')
  has "inbound message carries an SPF pass for other.test" "$ar" "spf=pass"
fi
tn "inbound to an unknown address is refused" send_in "$M" "$(uniq_subject nouser)" "nobody-here@$DOMAIN"

# --- outbound: alice submits on 465, the MX of other.test receives
s=$(uniq_subject out)
t "authenticated submission on 465 is accepted" send_out "$M" "$s" "$OUT_RCPT"
if f=$(sink_wait "$M" "$s" 60); then
  ok "outbound message reached the outside MX"
  meta=$(sink_meta "$f")
  eq "outbound envelope sender" "$(jq -r .mail_from <<< "$meta")" "$U"
  eq "outbound delivery used TLS" "$(jq -r .tls <<< "$meta")" true
  eq "outbound HELO is the mail host name" "$(jq -r .helo <<< "$meta")" "$MAILHOST"
  peer=$(jq -r '.peer[0]' <<< "$meta")
  case $peer in "$M4"|"$M6") ok "outbound came from the server's public address ($peer)";; *) bad "outbound came from the server's public address" "peer: $peer";; esac
  t "both DKIM signatures (rsa-sha256 and ed25519-sha256) verify with dkimpy against live DNS" dkim_ok "$M" "$f"
  dkim_ok "$M" "$f" > "$W/dkim.json" 2>&1; cat "$W/dkim.json"
  # mutation 1: one changed body byte must break verification
  sed 's/test body/test b0dy/' "$f" > "$W/tampered.eml"
  tn "MUTATION: a changed body fails DKIM verification" dkim_ok "$M" "$W/tampered.eml"
  # mutation 2: remove the Ed25519 key from DNS; RSA alone must not be enough
  edsel=$(jq -r '.signatures[] | select(.a=="ed25519-sha256") | .s' "$W/dkim.json" | head -n 1)
  if [ -n "$edsel" ]; then
    old=$(inet x "$M" dig +short @"$I4" "$edsel._domainkey.$DOMAIN" TXT)
    inet dns "$M" del "$edsel._domainkey.$DOMAIN. TXT"
    tn "MUTATION: without the Ed25519 key in DNS the check fails" dkim_ok "$M" "$f"
    inet dns "$M" add "$edsel._domainkey.$DOMAIN. 5 TXT $old"
    t "with the key restored the check passes again" dkim_ok "$M" "$f"
  else
    bad "an ed25519-sha256 signature with a selector is present"
  fi
  # SPF of our domain must authorise the address the mail came from
  spf=$(inet x "$M" dig +short @"$I4" "$DOMAIN" TXT | grep -i 'v=spf1')
  has "an SPF record for $DOMAIN is published" "$spf" "v=spf1"
  t "pyspf: SPF passes for the sending address" inet x "$M" python3 - "$peer" "$U" "$MAILHOST" <<'P'
import sys, dns.resolver
r = dns.resolver.Resolver(configure=False); r.nameservers = ["203.0.113.1"]
dns.resolver.default_resolver = r
try:
    import spf
except ImportError:
    print("pyspf missing"); sys.exit(2)
res = spf.check2(i=sys.argv[1], s=sys.argv[2], h=sys.argv[3])
print(res); sys.exit(0 if res[0] == "pass" else 1)
P
else
  bad "outbound message reached the outside MX" "$(inet mails "$M" list | tail -n 3)"
fi

# --- not an open relay (all attempts from outside, 203.0.113.1)
n0=$(inet mails "$M" count)
r() { ext "$M" mailc.py --insecure "$@"; }
tn "port 25, no AUTH, outside sender to outside recipient: refused" \
  r send --port 25 --starttls --from mallory@other.test --to victim@other.test --subject "$(uniq_subject relay1)"
tn "port 25, no AUTH, forged local sender to outside recipient: refused" \
  r send --port 25 --starttls --from "$U" --to victim@other.test --subject "$(uniq_subject relay2)"
tn "port 25, no AUTH, no STARTTLS, outside to outside: refused" \
  r send --port 25 --from mallory@other.test --to victim@other.test --subject "$(uniq_subject relay3)"
tn "port 465 without AUTH: refused" \
  r send --port 465 --implicit-tls --from "$U" --to victim@other.test --subject "$(uniq_subject relay4)"
echo "wrong-password" > "$W/wrong.pw"
tn "port 465 with a wrong password: refused" \
  r --user "$U" --password-file "$W/wrong.pw" send --port 465 --implicit-tls --from "$U" --to victim@other.test --subject "$(uniq_subject relay5)"
tn "port 465 with a wrong password, continuing without AUTH: refused" \
  r --user "$U" --password-file "$W/wrong.pw" send --port 465 --implicit-tls --continue-without-auth --from "$U" --to victim@other.test --subject "$(uniq_subject relay6)"
tn "port 25 does not offer AUTH to relay with the user's password" \
  r --user "$U" --password-file "$PW" send --port 25 --starttls --from "$U" --to victim@other.test --subject "$(uniq_subject relay7)"
sleep 6
eq "no relayed message reached the outside MX" "$(inet mails "$M" count)" "$n0"
# control: the same path with correct credentials does deliver (so the refusals above mean something)
s=$(uniq_subject ctl)
t "control: correct credentials are accepted" send_out "$M" "$s" "$OUT_RCPT"
t "control: and that message arrives outside" sink_wait "$M" "$s" 60
finish
