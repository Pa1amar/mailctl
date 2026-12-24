# Test library, sourced by every file in t/. Black box: it knows only
# tests/CONTRACT.md, never the code of mailctl.
#
# A test gets SUITE (noble|resolute), T_ID (unique short id) and RES (result
# file) from run.sh, creates its own machines named $M, ${M}b, ... and ends
# with `finish`. Machines are destroyed on exit unless KEEP=1.
set -uo pipefail
ROOT=${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}
LABD=$ROOT/tests/lab
TOOLS=$ROOT/tests/integration/tools
MAILCTL_SRC=${MAILCTL_SRC:-$ROOT/mailctl}
LAB=${LAB:-/lab}
SUITE=${SUITE:?}; T_ID=${T_ID:?}; RES=${RES:?}
M=f-${SUITE:0:1}-$T_ID
W=${WORK:-$LAB/results/$SUITE/work-$T_ID}; mkdir -p "$W"
DOMAIN=example.test; MAILHOST=mail.example.test; M4=203.0.113.10; M6=2001:db8::10; I4=203.0.113.1
DL=${DL:-/lab/dl}
# recipient outside for mail that the server delivers by MX: see the note on other.home.arpa in lab/inet.sh
OUT_RCPT=bob@other.home.arpa
MC=/usr/local/sbin/mailctl
_fails=0; _oks=0

log() { printf '%s %s\n' "$(date +%H:%M:%S)" "$*"; }
ok() { _oks=$((_oks + 1)); printf '  ok    %s\n' "$1"; echo "ok $1" >> "$RES"; }
bad() { _fails=$((_fails + 1)); printf '  FAIL  %s\n' "$1"; [ $# -gt 1 ] && printf '        %s\n' "${@:2}"; echo "FAIL $1" >> "$RES"; }
# t DESC CMD...   passes when CMD exits 0;  tn: passes when it does not
t() { local d=$1 o; shift; if o=$("$@" 2>&1); then ok "$d"; else bad "$d" "exit $? from: $*" "$(printf '%s' "$o" | tail -n 12)"; return 1; fi; }
tn() { local d=$1 o; shift; if o=$("$@" 2>&1); then bad "$d" "unexpected success of: $*" "$(printf '%s' "$o" | tail -n 12)"; return 1; else ok "$d"; fi; }
eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "got:  $2" "want: $3"; return 1; fi; }
has() { if printf '%s' "$2" | grep -qF -- "$3"; then ok "$1"; else bad "$1" "missing: $3" "in: $(printf '%s' "$2" | head -c 600)"; return 1; fi; }
hasnt() { if printf '%s' "$2" | grep -qF -- "$3"; then bad "$1" "found: $3"; return 1; else ok "$1"; fi; }
# need ...: like t, but the test stops when it fails (the rest would be noise)
need() { t "$@" || { log "stopping: a required step failed"; finish; }; }

lab() { bash "$LABD/lab.sh" "$@"; }
inet() { bash "$LABD/inet.sh" "$@"; }
mroot() { echo "$LAB/run/$1/merged"; }
ienv() { inet env "$1" | sed -n "s/^$2=//p"; }

cleanup() {
  local d m
  [ "${KEEP:-0}" = 1 ] && { log "KEEP=1: machines left running: $(cd "$LAB/run" && ls -d "$M"* 2>/dev/null | tr '\n' ' ')"; return; }
  for d in "$LAB"/run/"$M"*; do
    [ -d "$d" ] || continue; m=$(basename "$d")
    inet down "$m" >/dev/null 2>&1; lab down "$m" >/dev/null 2>&1
  done
}
trap cleanup EXIT
# the verdict comes from the result file, so checks made in subshells count too
finish() {
  wait 2>/dev/null
  local nb no; nb=$(grep -c '^FAIL ' "$RES" 2>/dev/null); no=$(grep -c '^ok ' "$RES" 2>/dev/null)
  log "checks: ${no:-0} ok, ${nb:-0} failed"
  [ "${nb:-0}" = 0 ] && [ "${no:-0}" -gt 0 ] && exit 0; exit 1
}

# boot MACHINE [inet options]: fresh machine + fake internet + mailctl copied in
boot() {
  local m=$1; shift
  # the lab shares one kernel with other machines: a boot can fail for lack of inotify handles
  local try
  for try in 1 2 3 4; do
    LAB_DNS=$I4 lab up "$m" "$SUITE" >/dev/null && break
    lab down "$m" >/dev/null 2>&1; [ "$try" = 4 ] && return 1; sleep $((try * 20))
  done
  inet up "$m" "$@" >/dev/null || return 1
  local r; r=$(mroot "$m")
  install -m 0644 "$(inet ca "$m")" "$r/root/lab-ca.pem"
  mkdir -p "$r/etc/unbound/unbound.conf.d"
  inet unbound-conf "$m" > "$r/etc/unbound/unbound.conf.d/lab.conf"
  install -m 0755 "$MAILCTL_SRC" "$r/root/mailctl"
  # Stalwart 1.1.1 does not know rsaKeySize: the old version is installed with a copy without it
  sed 's/, rsaKeySize: "rsa2048"//' "$MAILCTL_SRC" > "$r/root/mailctl-111"; chmod 755 "$r/root/mailctl-111"
}

# msh MACHINE [ARGS]: stdin is a bash script run as root inside the machine
msh() { local m=$1; shift; timeout -k 5 "${MT:-900}" bash "$LABD/lab.sh" sh "$m" "$@"; }
# mctl MACHINE ARGS...: the installed mailctl;  mctl0: the copy in /root (before install)
mctl() { local m=$1; shift; msh "$m" "$@" <<< "exec $MC \"\$@\""; }
mctl0() { local m=$1; shift; msh "$m" "$@" <<< "exec bash ${MCTL0:-/root/mailctl} \"\$@\""; }

# conf MACHINE [KEY=value...]: write /root/mail.env; later keys override earlier ones
conf() {
  local m=$1 kv f; shift
  f=$(mroot "$m")/root/mail.env
  declare -A c=([DOMAIN]=$DOMAIN [FIRST_USER]=alice [ACME_DIRECTORY]=https://acme.other.test:14000/dir
    [ACME_CA_FILE]=/root/lab-ca.pem [PUBLIC_IPV4]=$M4 [PUBLIC_IPV6]=$M6)
  for kv; do
    if [ "${kv#*=}" = "$kv" ]; then unset "c[$kv]"; else c[${kv%%=*}]=${kv#*=}; fi
  done
  : > "$f"; chmod 600 "$f"
  for kv in "${!c[@]}"; do printf '%s=%s\n' "$kv" "${c[$kv]}"; done | sort >> "$f"
}

# do_install MACHINE [extra arguments]; output in $W/MACHINE-install.log
do_install() {
  local m=$1; shift
  # shellcheck disable=SC2086
  mctl0 "$m" install --config /root/mail.env --yes --download-dir "$DL" ${INSTALL_ARGS:-} "$@" > "$W/$m-install.log" 2>&1
}
publish_dns() { # live DNS := what mailctl wants
  mctl "$1" dns show > "$W/$1-zone.txt" 2> "$W/$1-zone.err" || return 1
  inet dns "$1" load < "$W/$1-zone.txt" 2>> "$W/$1-zone.err"
}
activate() { # resolver caches are 5 s in the lab; allow a few attempts
  local m=$1 i
  for i in 1 2 3 4 5 6; do
    mctl "$m" activate > "$W/$m-activate.log" 2>&1 && return 0
    sleep 5
  done
  tail -n 15 "$W/$m-activate.log"; return 1
}
# full MACHINE [KEY=value...]: installed, DNS published, certificate issued
full() {
  local m=$1; shift
  need "$m: boot" boot "$m"
  conf "$m" "$@"
  need "$m: install exits 0" do_install "$m"
  need "$m: DNS published from 'dns show'" publish_dns "$m"
  need "$m: activate exits 0" activate "$m"
}

cred() { sed -n "s/^$2=//p" "$(mroot "$1")/root/mailctl-credentials" 2>/dev/null | head -n 1; }
# pwfile MACHINE KEY: path of a 0600 file on the host holding that password
pwfile() { local f=$W/$1-$2.pw; ( umask 077; cred "$1" "$2" > "$f" ); echo "$f"; }
ext() { local m=$1 tool=$2; shift 2; inet x "$m" python3 "$TOOLS/$tool" "$@"; }
root_ca() { ienv "$1" PEBBLE_ROOT; }

# send_in MACHINE SUBJECT [RCPT] [FROM]: an outside server delivers to port 25
send_in() {
  ext "$1" mailc.py --insecure send --port 25 --starttls --helo mx.other.test \
    --from "${4:-bob@other.test}" --to "${3:-alice@$DOMAIN}" --subject "$2"
}
# send_out MACHINE SUBJECT RCPT [USERKEY PASSKEY]: a user submits on 465 with a verified certificate
send_out() {
  local u; u=$(cred "$1" "${4:-USER_LOGIN}")
  ext "$1" mailc.py --ca "$(root_ca "$1")" --user "$u" --password-file "$(pwfile "$1" "${5:-USER_PASSWORD}")" \
    send --port 465 --implicit-tls --from "$u" --to "$3" --subject "$2"
}
# imap_find MACHINE SUBJECT [WAIT] [SAVE-TO]: look in every mailbox of the first user
imap_find() {
  ext "$1" mailc.py --ca "$(root_ca "$1")" --user "$(cred "$1" USER_LOGIN)" --password-file "$(pwfile "$1" USER_PASSWORD)" \
    find --subject "$2" --wait "${3:-30}" ${4:+--save "$4"}
}
# the same without certificate verification, for servers that are not activated
imap_find_insecure() {
  ext "$1" mailc.py --insecure --user "$(cred "$1" USER_LOGIN)" --password-file "$(pwfile "$1" USER_PASSWORD)" \
    find --subject "$2" --wait "${3:-30}"
}
login_insecure() { # MACHINE LOGIN PASSWORDFILE
  ext "$1" mailc.py --insecure --user "$2" --password-file "$3" login
}
tls_ok() { # MACHINE PORT [--starttls-smtp]   certificate chains to the Pebble root and matches the host name
  ext "$1" tlscheck.py --host "$M4" --port "$2" --name "$MAILHOST" --ca "$(root_ca "$1")" ${3:+"$3"}
}
open_ports() { ext "$1" portscan.py "${2:-$M4}"; }
port_open() { inet x "$1" timeout 4 bash -c "exec 3<>/dev/tcp/$M4/$2" 2>/dev/null; }

# no_recovery_admin MACHINE: nothing on the machine configures a recovery administrator
no_recovery_admin() {
  msh "$1" <<'E'
r=0
if grep -rIl 'RECOVERY_ADMIN\|RECOVERY_MODE' /etc/stalwart /etc/mailctl /etc/default /etc/systemd/system /run/systemd/system 2>/dev/null | grep .; then echo "recovery settings in the files above"; r=1; fi
if systemctl show stalwart -p Environment -p EnvironmentFiles 2>/dev/null | grep -i 'RECOVERY'; then echo "recovery settings in the unit"; r=1; fi
for p in $(pgrep -x stalwart); do
  if tr '\0' '\n' < /proc/$p/environ | grep -q '^STALWART_RECOVERY'; then echo "recovery variable in the environment of pid $p"; r=1; fi
done
exit $r
E
}
uniq_subject() { echo "lab-$T_ID-$1-$RANDOM$RANDOM"; }

# imap_as MACHINE LOGIN PWFILE SUBJECT [WAIT]: any user, certificate not verified
imap_as() { ext "$1" mailc.py --insecure --user "$2" --password-file "$3" find --subject "$4" --wait "${5:-30}"; }
# all_present MACHINE SUBJECTS-FILE [WAIT]: every listed subject is in the first user's mailboxes
all_present() {
  ext "$1" mailc.py --insecure --user "$(cred "$1" USER_LOGIN)" --password-file "$(pwfile "$1" USER_PASSWORD)" \
    findall --subjects-file "$2" --wait "${3:-30}"
}
# sink_wait MACHINE SUBJECT [SECONDS]: path of the message the fake internet received
sink_wait() {
  local d f i; d=$(ienv "$1" SINK_DIR)
  for i in $(seq $(( ${3:-60} * 2 ))); do
    f=$(grep -lF -- "Subject: $2" "$d"/*.eml 2>/dev/null | head -n 1)
    [ -n "$f" ] && { echo "$f"; return 0; }
    sleep 0.5
  done
  return 1
}
sink_meta() { cat "${1%.eml}.json"; }
dkim_ok() { ext "$1" dkimcheck.py "$2" --dns "$I4" --domain "${3:-$DOMAIN}"; }
# pump MACHINE FILE: until FILE.stop exists an outside server keeps delivering mail to the
# first user; accepted subjects go to FILE, refused or failed attempts to FILE.refused
pump() {
  local m=$1 f=$2 n=0 s
  : > "$f"; : > "$f.refused"; rm -f "$f.stop"
  while [ ! -e "$f.stop" ]; do
    n=$((n + 1)); s="pump-$m-$n-$RANDOM"
    if ext "$m" mailc.py --insecure --timeout 3 send --port 25 --starttls --helo mx.other.test \
         --from bob@other.test --to "alice@$DOMAIN" --subject "$s" > /dev/null 2>&1; then echo "$s" >> "$f"
    else echo "$(date +%T) $s" >> "$f.refused"; fi
    sleep 0.2
  done
}
pump_stop() { touch "$1.stop"; wait "$2" 2>/dev/null; }
machine_facts() { # MACHINE: KEY=value lines about the installed server
  msh "$1" <<'E'
echo "stalwart_active=$(systemctl is-active stalwart 2>/dev/null)"
echo "stalwart_enabled=$(systemctl is-enabled stalwart 2>/dev/null)"
for u in mailctl-activate.timer mailctl-backup.timer mailctl-doctor.timer; do
  echo "$u=$(systemctl is-active $u 2>/dev/null)/$(systemctl is-enabled $u 2>/dev/null)"; done
echo "mailctl_installed=$([ -x /usr/local/sbin/mailctl ] && echo yes || echo no)"
for f in /etc/mailctl/config /etc/mailctl/api-token /etc/mailctl/restic-password /root/mailctl-credentials; do
  echo "mode:$f=$(stat -c '%a %U' $f 2>/dev/null || echo missing)"; done
echo "current=$(readlink /opt/stalwart/current 2>/dev/null)"
echo "version=$(/opt/stalwart/current/stalwart --version 2>/dev/null | head -n 1)"
echo "stalwart_ports=$(ss -lntpH 2>/dev/null | grep '"stalwart"' | awk '{print $4}' | sed 's/.*://' | sort -un | tr '\n' ' ' | sed 's/ $//')"
echo "p8080_addrs=$(ss -lntH 'sport = :8080' 2>/dev/null | awk '{print $4}' | sort -u | tr '\n' ' ' | sed 's/ $//')"
E
}
fact() { sed -n "s|^$2=||p" "$1" | head -n 1; }
