#!/usr/bin/env bash
# A fake internet for one lab machine. Everything runs inside the network
# namespace NAME-inet (203.0.113.1, 2001:db8::1) that lab.sh created, as
# transient systemd units named inet-NAME-*. Nothing listens in the shared
# WSL namespace. Boot the machine with LAB_DNS=203.0.113.1 so it resolves here.
#
#   inet.sh up    NAME [--no-ptr] [--dnssec]   DNS + Pebble (ACME) + SMTP sink
#                                     --dnssec signs other.test and publishes a TLSA
#                                     record (3 1 1) for its MX, for DANE tests
#   inet.sh down  NAME
#   inet.sh env   NAME                print KEY=value facts for tests
#   inet.sh x     NAME CMD...         run a command in the fake internet
#   inet.sh dns   NAME add    'RR'... add records (RR = "name ttl type rdata")
#   inet.sh dns   NAME del    'name [type [rdata]]'...
#   inet.sh dns   NAME set    'RR'... replace the whole RRset of each name+type
#   inet.sh dns   NAME load   [--ttl N]   stdin: zone text from `mailctl dns show`
#   inet.sh dns   NAME reset  [ZONE]  back to the bare zone (SOA, NS, ns1)
#   inet.sh dns   NAME dump   [ZONE]  AXFR
#   inet.sh tsig-json NAME            Stalwart DnsServer JSON (RFC 2136 + TSIG)
#   inet.sh unbound-conf NAME         drop-in for the machine's local unbound
#   inet.sh ca    NAME                path of the CA bundle (lab CA + Pebble root)
#   inet.sh mails NAME [list|clear|count|wait N [SECONDS]]
#
# Services (all on 203.0.113.1 and 2001:db8::1):
#   53      BIND: authoritative for example.test, other.test and both reverse
#           zones, dynamic updates with TSIG key "mailctl-key" (hmac-sha256);
#           everything else is forwarded to the real internet, so apt works.
#   14000   Pebble ACME directory: https://acme.other.test:14000/dir
#           (certificate from the lab CA). Validates TLS-ALPN-01 on port 443
#           and HTTP-01 on port 80, resolving through the BIND above.
#   15000   Pebble management (root certificate download).
#   25      MX of other.test: STARTTLS offered; records every message.
#   587     smarthost relay.other.test: STARTTLS + AUTH required.
set -Eeuo pipefail
LAB=${LAB:-/lab}
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
die() { echo "inet: $*" >&2; exit 1; }
[ "$(id -u)" = 0 ] || die "root required"
cmd=${1:?command}; name=${2:?name}; shift 2
ns=$name-inet
S=$LAB/run/$name/inet
IP4=203.0.113.1; IP6=2001:db8::1; M4=203.0.113.10; M6=2001:db8::10
DOMAIN=${INET_DOMAIN:-example.test}; MAILHOST=${INET_MAILHOST:-mail.$DOMAIN}
REV4=113.0.203.in-addr.arpa; REV6=0.0.0.0.0.0.0.0.0.0.0.0.8.b.d.0.1.0.0.2.ip6.arpa
# the last two answer for the hosts that mailctl probes on port 25 before installing
# other.home.arpa: the server validates DNSSEC itself against the real root when it delivers mail.
# ".test" does not exist there, so a lookup of its MX is bogus; home.arpa is delegated unsigned
# on purpose (RFC 8375), so names below it are provably insecure, like any real unsigned domain.
ZONES=("$DOMAIN" other.test other.home.arpa "$REV4" "$REV6" gmail-smtp-in.l.google.com mx1.smtp.goog)
nsx() { ip netns exec "$ns" "$@"; }
have_ns() { ip netns list 2>/dev/null | grep -q "^$ns\b"; }
unit() { echo "inet-$name-$1"; }

wait_port() { # proto addr port
  local i
  for i in $(seq 100); do
    if [ "$1" = udp ]; then nsx dig +time=1 +tries=1 +short @"$2" -p "$3" "$DOMAIN" SOA 2>/dev/null | grep -q . && return 0
    else nsx bash -c "exec 3<>/dev/tcp/$2/$3" 2>/dev/null && return 0; fi
    sleep 0.1
  done
  return 1
}

gen_ca() {
  mkdir -p "$S/ca"; cd "$S/ca"
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 30 \
    -subj "/CN=mailctl lab CA $name" -keyout ca.key -out ca.pem \
    -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" 2>/dev/null
  openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/CN=acme.other.test" \
    -keyout srv.key -out srv.csr 2>/dev/null
  printf '%s\n' "subjectAltName=DNS:acme.other.test,DNS:mx.other.test,DNS:mx.other.home.arpa,DNS:relay.other.test,DNS:other.test,IP:$IP4,IP:$IP6" \
    "basicConstraints=CA:FALSE" "keyUsage=critical,digitalSignature" "extendedKeyUsage=serverAuth" > srv.ext
  openssl x509 -req -in srv.csr -CA ca.pem -CAkey ca.key -CAcreateserial -days 30 -extfile srv.ext -out srv.pem 2>/dev/null
  chmod 600 ca.key srv.key
  cd /
}

zone_file() { # zone
  local z=$1 f=$S/named/$1.db h
  {
    echo "\$TTL 5"
    echo "@ IN SOA ns1.$DOMAIN. hostmaster.$DOMAIN. 1 3600 600 86400 1"
    echo "@ IN NS ns1.$DOMAIN."
    case $z in
      "$DOMAIN")
        echo "ns1 IN A $IP4"; echo "ns1 IN AAAA $IP6" ;;
      other.test)
        echo "@ IN MX 10 mx.other.test."
        echo "@ IN TXT \"v=spf1 ip4:$IP4 ip6:$IP6 -all\""
        echo "_dmarc IN TXT \"v=DMARC1; p=none\""
        for h in mx relay acme; do echo "$h IN A $IP4"; done
        echo "mx IN AAAA $IP6"; echo "relay IN AAAA $IP6" ;;
      other.home.arpa)
        echo "@ IN MX 10 mx.other.home.arpa."
        echo "@ IN TXT \"v=spf1 ip4:$IP4 ip6:$IP6 -all\""
        echo "mx IN A $IP4"; echo "mx IN AAAA $IP6" ;;
      gmail-smtp-in.l.google.com|mx1.smtp.goog)
        echo "@ IN A $IP4" ;;
      "$REV4")
        echo "1 IN PTR mx.other.test."
        [ -n "${NO_PTR:-}" ] || echo "10 IN PTR $MAILHOST." ;;
      "$REV6")
        echo "1.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0 IN PTR mx.other.test."
        [ -n "${NO_PTR:-}" ] || echo "0.1.0.0.0.0.0.0.0.0.0.0.0.0.0.0 IN PTR $MAILHOST." ;;
    esac
  } > "$f"
}

up() {
  local DNSSEC='' a
  for a; do case $a in --no-ptr) NO_PTR=1;; --dnssec) DNSSEC=1;; *) die "unknown option $a";; esac; done
  have_ns || die "namespace $ns does not exist: run lab.sh up $name first"
  down_units
  rm -rf "$S"; mkdir -p "$S"/{named,pebble,sink,log}
  gen_ca
  # --- DNS
  tsig-keygen -a hmac-sha256 mailctl-key > "$S/named/tsig.key"
  sed -n 's/.*secret "\(.*\)";.*/\1/p' "$S/named/tsig.key" > "$S/tsig.secret"; chmod 600 "$S/tsig.secret"
  local z
  {
    cat <<C
options {
  directory "$S/named"; pid-file "$S/named/named.pid";
  listen-on { $IP4; }; listen-on-v6 { $IP6; };
  recursion yes; allow-query { any; }; allow-recursion { any; }; allow-transfer { any; };
  forwarders { 1.1.1.1; 8.8.8.8; }; forward only;
  dnssec-validation no; empty-zones-enable no; notify no;
  max-cache-ttl 5; max-ncache-ttl 1;
  check-mx ignore; check-mx-cname ignore; check-srv-cname ignore; check-integrity no; check-names primary ignore;
};
controls { };
include "$S/named/tsig.key";
C
    for z in "${ZONES[@]}"; do
      zone_file "$z"
      if [ -n "$DNSSEC" ] && [ "$z" = other.test ]; then
        echo "zone \"$z\" { type primary; file \"$z.db\"; allow-update { key mailctl-key; }; dnssec-policy default; inline-signing no; };"
      else
        echo "zone \"$z\" { type primary; file \"$z.db\"; allow-update { key mailctl-key; }; };"
      fi
    done
  } > "$S/named/named.conf"
  named-checkconf "$S/named/named.conf"
  systemd-run --quiet --collect --unit="$(unit dns)" -p StandardOutput="append:$S/log/named.log" -p StandardError="append:$S/log/named.log" \
    ip netns exec "$ns" named -g -c "$S/named/named.conf"
  wait_port udp "$IP4" 53 || die "DNS did not start: $S/log/named.log"
  if [ -n "$DNSSEC" ]; then # other.test is signed; its key becomes a trust anchor of the machine's resolver
    local i
    for i in $(seq 100); do nsx dig +short @"$IP4" other.test DNSKEY 2>/dev/null | grep -q '^257 ' && nsx dig +dnssec +short @"$IP4" mx.other.test A | grep -q '^A 13' && break; sleep 0.1; done
    nsx dig +short @"$IP4" other.test DNSKEY | grep '^257 ' | head -n 1 > "$S/other.test.dnskey"
    [ -s "$S/other.test.dnskey" ] || die "other.test was not signed: $S/log/named.log"
  fi
  # --- ACME
  [ -x "$LAB/bin/pebble" ] || { mkdir -p "$LAB/bin"; tar -xzf "$LAB/dl/pebble-linux-amd64.tar.gz" -C "$LAB/bin" --strip-components=3 pebble-linux-amd64/linux/amd64/pebble; chmod 755 "$LAB/bin/pebble"; }
  cat > "$S/pebble/config.json" <<C
{"pebble": {"listenAddress": "$IP4:14000", "managementListenAddress": "$IP4:15000",
 "certificate": "$S/ca/srv.pem", "privateKey": "$S/ca/srv.key",
 "httpPort": 80, "tlsPort": 443, "ocspResponderURL": "", "externalAccountBindingRequired": false}}
C
  systemd-run --quiet --collect --unit="$(unit acme)" -p WorkingDirectory="$S/pebble" \
    -E PEBBLE_VA_NOSLEEP=1 -E PEBBLE_WFE_NONCEREJECT=0 \
    -p StandardOutput="append:$S/log/pebble.log" -p StandardError="append:$S/log/pebble.log" \
    ip netns exec "$ns" "$LAB/bin/pebble" -config "$S/pebble/config.json" -dnsserver "$IP4:53"
  wait_port tcp "$IP4" 14000 || die "Pebble did not start: $S/log/pebble.log"
  wait_port tcp "$IP4" 15000 || die "Pebble management did not start"
  ca >/dev/null
  # --- SMTP sink
  head -c 18 /dev/urandom | base64 | tr '+/' 'xy' > "$S/relay.password"; chmod 600 "$S/relay.password"
  systemd-run --quiet --collect --unit="$(unit smtp)" \
    -p StandardOutput="append:$S/log/sink.log" -p StandardError="append:$S/log/sink.log" \
    ip netns exec "$ns" python3 "$HERE/sink.py" --out "$S/sink" --cert "$S/ca/srv.pem" --key "$S/ca/srv.key" \
      --listen "$IP4" --listen "$IP6" --domain other.test --domain other.home.arpa --relay-user relayuser --relay-password-file "$S/relay.password"
  wait_port tcp "$IP4" 25 || die "SMTP sink did not start: $S/log/sink.log"
  wait_port tcp "$IP4" 587 || die "smarthost did not start: $S/log/sink.log"
  if [ -n "$DNSSEC" ]; then # DANE for the MX of other.test: TLSA 3 1 1 of the sink's key
    openssl x509 -in "$S/ca/srv.pem" -noout -pubkey | openssl pkey -pubin -outform DER 2>/dev/null | sha256sum | cut -d' ' -f1 > "$S/tlsa.sha256"
    dns add "_25._tcp.mx.other.test. 5 TLSA 3 1 1 $(cat "$S/tlsa.sha256")"
  fi
  echo "inet: $name is up (DNS, ACME, SMTP on $IP4)"
}

down_units() {
  local u
  for u in dns acme smtp; do systemctl stop "$(unit $u)" 2>/dev/null || true; systemctl reset-failed "$(unit $u)" 2>/dev/null || true; done
}

ca() { # refresh the bundle: lab CA (ACME directory, sink) + Pebble root (issued certificates)
  nsx curl -fsS --cacert "$S/ca/ca.pem" "https://acme.other.test:15000/roots/0" --resolve "acme.other.test:15000:$IP4" -o "$S/pebble/root.pem" \
    || die "cannot fetch the Pebble root"
  cat "$S/ca/ca.pem" "$S/pebble/root.pem" > "$S/ca-bundle.pem"
  echo "$S/ca-bundle.pem"
}

nsup() { # stdin: nsupdate commands without the server line and the final send
  { echo "server $IP4 53"; cat; echo send; } |
    nsx nsupdate -v -y "hmac-sha256:mailctl-key:$(cat "$S/tsig.secret")" || die "nsupdate failed"
}

zone_of() { # owner name -> zone
  local n=${1%.} z
  for z in "${ZONES[@]}"; do case ".$n" in *".$z") echo "$z"; return;; esac; done
  die "name $1 is not in a lab zone"
}

rr_updates() { # mode RR...   (one transaction per record: they may be in different zones)
  local mode=$1 rr first=1 f; shift
  for rr; do
    set -f; f=($rr); set +f
    [ $first = 1 ] || echo send; first=0
    echo "zone $(zone_of "${f[0]}")"
    case $mode in
      add) echo "update add $rr" ;;
      del) echo "update delete $rr" ;;
      set) echo "update delete ${f[0]} ${f[2]}"; echo "update add $rr" ;;
    esac
  done
}

dns() {
  local op=${1:?dns operation}; shift
  case $op in
    add|del|set) [ $# -gt 0 ] || die "dns $op needs records"; rr_updates "$op" "$@" | nsup ;;
    load)
      local ttl=5; [ "${1:-}" = --ttl ] && ttl=$2
      python3 "$HERE/zone2nsupdate.py" "$DOMAIN" "$ttl" > "$S/load.nsupdate" || die "cannot parse the zone on stdin"
      [ -s "$S/load.nsupdate" ] || die "the zone on stdin has no records inside $DOMAIN"
      { echo "zone $DOMAIN"; cat "$S/load.nsupdate"; } | nsup
      echo "inet: loaded $(grep -c '^update add' "$S/load.nsupdate") records into $DOMAIN" >&2 ;;
    reset)
      local z=${1:-$DOMAIN}
      { echo "zone $z"
        nsx dig +noall +answer @"$IP4" "$z" AXFR | awk -v z="$z." -v d="$DOMAIN." '
          $4=="SOA" {next} $1==z && $4=="NS" {next} $1=="ns1." d {next} {print "update delete " $1 " " $4}' | sort -u
      } | nsup ;;
    dump) nsx dig +noall +answer @"$IP4" "${1:-$DOMAIN}" AXFR ;;
    *) die "unknown dns operation $op" ;;
  esac
}

mails() {
  local op=${1:-list} i
  case $op in
    count) find "$S/sink" -name '*.json' | wc -l ;;
    clear) rm -f "$S/sink"/*.json "$S/sink"/*.eml ;;
    list) for i in "$S/sink"/*.json; do [ -e "$i" ] && { printf '%s ' "${i%.json}.eml"; cat "$i"; echo; }; done; true ;;
    wait)
      local want=${2:?count} secs=${3:-60}
      for i in $(seq $((secs * 5))); do [ "$(mails count)" -ge "$want" ] && return 0; sleep 0.2; done
      echo "inet: only $(mails count) of $want messages arrived in ${secs}s" >&2; return 1 ;;
    *) die "unknown mails operation $op" ;;
  esac
}

case $cmd in
  up) up "$@" ;;
  down) down_units; rm -rf "$S" ;;
  x) nsx "$@" ;;
  dns) dns "$@" ;;
  ca) ca ;;
  mails) mails "$@" ;;
  tsig-json)
    printf '{"@type":"Tsig","description":"lab RFC 2136","host":"%s","port":53,"protocol":"tcp","keyName":"mailctl-key","tsigAlgorithm":"hmac-sha256","key":{"@type":"Value","secret":"%s"},"ttl":5000,"pollInterval":1000,"propagationTimeout":30000}\n' \
      "$IP4" "$(cat "$S/tsig.secret")" ;;
  unbound-conf)
    cat <<U
# lab: private zones live on the fake internet at $IP4
server:
$(if [ -s "$S/other.test.dnskey" ]; then
    echo "  domain-insecure: \"$DOMAIN.\""
    echo "  trust-anchor: \"other.test. 3600 IN DNSKEY $(cat "$S/other.test.dnskey")\""
  else echo '  domain-insecure: "test."'; fi)
  domain-insecure: "home.arpa."
  local-zone: "home.arpa." nodefault
  domain-insecure: "$REV4."
  domain-insecure: "8.b.d.0.1.0.0.2.ip6.arpa."
  local-zone: "test." nodefault
  local-zone: "$REV4." nodefault
  local-zone: "8.b.d.0.1.0.0.2.ip6.arpa." nodefault
  cache-max-ttl: 5
  cache-max-negative-ttl: 1
forward-zone:
  name: "."
  forward-addr: $IP4
U
    ;;
  env)
    cat <<E
INET_STATE=$S
INET_IP4=$IP4
INET_IP6=$IP6
MACHINE_IP4=$M4
MACHINE_IP6=$M6
DOMAIN=$DOMAIN
MAILHOST=$MAILHOST
ACME_DIRECTORY=https://acme.other.test:14000/dir
CA_BUNDLE=$S/ca-bundle.pem
LAB_CA=$S/ca/ca.pem
PEBBLE_ROOT=$S/pebble/root.pem
SINK_DIR=$S/sink
TLSA_SHA256=$(cat "$S/tlsa.sha256" 2>/dev/null)
TSIG_KEY_NAME=mailctl-key
TSIG_SECRET=$(cat "$S/tsig.secret")
SMARTHOST_HOST=relay.other.test
SMARTHOST_PORT=587
SMARTHOST_USER=relayuser
SMARTHOST_PASSWORD=$(cat "$S/relay.password")
E
    ;;
  *) die "unknown command $cmd" ;;
esac
