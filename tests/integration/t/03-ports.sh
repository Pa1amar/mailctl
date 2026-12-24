#!/usr/bin/env bash
# What an outside host can reach after install: a full TCP scan over IPv4 and
# IPv6, SSH still reachable, 8080 local only, OAuth client registration and
# Exchange endpoints refused.
source "$(dirname "$0")/../lib.sh"
need "boot" boot "$M"
conf "$M"
t "before install SSH answers from outside (socket-activated on 22)" port_open "$M" 22
need "install exits 0" do_install "$M"
WANT='[22,25,443,465,993]'
p4=$(open_ports "$M" "$M4" | tr -d ' '); eq "IPv4: exactly 22, 25, 443, 465, 993 are reachable from outside" "$p4" "$WANT"
p6=$(open_ports "$M" "$M6" | tr -d ' '); eq "IPv6: exactly 22, 25, 443, 465, 993 are reachable from outside" "$p6" "$WANT"
t "SSH still answers with an SSH banner after install" inet x "$M" timeout 8 bash -c "exec 3<>/dev/tcp/$M4/22; timeout 5 head -c 4 <&3 | grep -q SSH"
machine_facts "$M" > "$W/facts"; cat "$W/facts"
eq "the server listens on 25, 443, 465, 993, 8080 and nothing else (no POP3, IMAP 143, ManageSieve, 587)" "$(fact "$W/facts" stalwart_ports)" "25 443 465 993 8080"
case "$(fact "$W/facts" p8080_addrs)" in "127.0.0.1:8080"|"127.0.0.1:8080 [::1]:8080") ok "8080 is bound to loopback only";; *) bad "8080 is bound to loopback only" "$(fact "$W/facts" p8080_addrs)";; esac

# --- HTTP surface, asked from the outside host
http() { inet x "$M" curl -sk -m 10 -o "$W/http.body" -w '%{http_code}' --resolve "$MAILHOST:443:$M4" "$@"; }
c=$(http "https://$MAILHOST/.well-known/jmap"); case $c in 200|401|30?) ok "control: HTTPS answers on /.well-known/jmap ($c)";; *) bad "control: HTTPS answers on /.well-known/jmap" "status $c";; esac
c=$(http -X POST -H 'Content-Type: application/json' -d '{"redirect_uris":["https://client.other.test/cb"],"client_name":"lab"}' "https://$MAILHOST/auth/register")
case $c in 2??) bad "POST /auth/register is refused" "status $c: $(head -c 300 "$W/http.body")";; 000) bad "POST /auth/register is refused" "no HTTP answer";; *) ok "POST /auth/register is refused (status $c)";; esac
hasnt "the refusal returns no client_id" "$(cat "$W/http.body")" client_id
# other spellings of the same path must not get around the refusal
for v in /auth/register/ //auth/register /auth/register?x=1 /auth/%72egister /auth/./register /AUTH/REGISTER '/auth/register;x' /auth/register%2F; do
  c=$(http -L --post301 --post302 --post303 --path-as-is -X POST -H 'Content-Type: application/json' -d '{"redirect_uris":["https://client.other.test/cb"],"client_name":"lab"}' "https://$MAILHOST$v")
  if grep -q client_id "$W/http.body" || [[ $c == 2?? ]]; then bad "client registration is refused for the spelling $v" "status $c: $(head -c 200 "$W/http.body")"; else ok "client registration is refused for the spelling $v (status $c)"; fi
done
for path in /EWS/Exchange.asmx /Microsoft-Server-ActiveSync /mapi/emsmdb/ /mapi/nspi/ /autodiscover/autodiscover.json; do
  c=$(http -L --post301 --post302 -X POST "https://$MAILHOST$path")
  case $c in 2??|401|30?) bad "Exchange endpoint $path is off" "final status $c";; *) ok "Exchange endpoint $path is off (final status $c after redirects)";; esac
done

# --- a stray listener inside the machine must stay unreachable ...
msh "$M" <<'E'
systemd-run --quiet --unit=lab-stray python3 -m http.server 8000 --bind ::
for i in $(seq 50); do ss -lnt | grep -q ':8000 ' && break; sleep 0.1; done
E
tn "a new listener on 8000 inside the machine is not reachable from outside (IPv4)" port_open "$M" 8000
tn "the same over IPv6" inet x "$M" timeout 4 bash -c "exec 3<>/dev/tcp/$M6/8000"
# --- MUTATION: without the firewall the scan must notice it
msh "$M" <<'E' >/dev/null 2>&1
command -v ufw >/dev/null && ufw --force disable
nft flush ruleset
E
p4=$(open_ports "$M" "$M4" | tr -d ' ')
has "MUTATION: with the firewall flushed the scan reports the stray port 8000" "$p4" "8000"
finish
