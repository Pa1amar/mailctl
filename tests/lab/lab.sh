#!/usr/bin/env bash
# Isolated Ubuntu test machines: systemd-nspawn, each in its own network
# namespace. Never touches the network of the host it runs on.
#
#   lab.sh up   NAME noble|resolute   boot a fresh machine
#   lab.sh sh   NAME                  run a script from stdin inside it
#   lab.sh put  NAME SRC DST          copy a file into it
#   lab.sh ns   NAME CMD...           run a host command in its network
#   lab.sh down NAME
#
# Topology: machine NAME (203.0.113.10, 2001:db8::10) <-> namespace NAME-inet
# (203.0.113.1), which plays "the internet" and forwards to the real one.
set -Eeuo pipefail
LAB=${LAB:-/lab}
die() { echo "lab: $*" >&2; exit 1; }
[ "$(id -u)" = 0 ] || die "root required"
cmd=${1:?command}; name=${2:?name}
root=$LAB/run/$name

up() {
  local suite=${1:?noble|resolute} inet=$name-inet m=$name-m
  [ -e "$LAB/base/$suite/.ok" ] || die "no base image for $suite"
  down 2>/dev/null || true
  mkdir -p "$root"/{upper,work,merged} /etc/netns/"$m" /etc/netns/"$inet"
  ip netns add "$inet"; ip netns add "$m"
  pasta --config-net --quiet --runas 0 -t none -u none -T none -U none --netns "/run/netns/$inet"
  ip -n "$inet" link add ve type veth peer name eth0 netns "$m"
  ip -n "$inet" addr add 203.0.113.1/24 dev ve; ip -n "$inet" addr add 2001:db8::1/64 dev ve nodad
  ip -n "$inet" link set ve up; ip -n "$inet" link set lo up
  ip -n "$m" addr add 203.0.113.10/24 dev eth0; ip -n "$m" addr add 2001:db8::10/64 dev eth0 nodad
  ip -n "$m" link set eth0 up; ip -n "$m" link set lo up
  ip -n "$m" route add default via 203.0.113.1; ip -n "$m" -6 route add default via 2001:db8::1
  ip netns exec "$inet" sysctl -qw net.ipv4.ip_forward=1
  ip netns exec "$inet" nft -f - <<N
table ip lab {
  chain post {
    type nat hook postrouting priority 100;
    oifname != "ve" ip saddr 203.0.113.0/24 masquerade
  }
  chain nomail { # test mail must never reach real mail servers
    type filter hook forward priority 0;
    oifname != "ve" tcp dport { 25, 465, 587, 2525 } reject with tcp reset
  }
}
N
  echo "nameserver 1.1.1.1" > "/etc/netns/$inet/resolv.conf"
  echo "nameserver ${LAB_DNS:-1.1.1.1}" > "/etc/netns/$m/resolv.conf"
  mount -t overlay overlay -o "lowerdir=$LAB/base/$suite,upperdir=$root/upper,workdir=$root/work" "$root/merged"
  rm -f "$root/merged/etc/resolv.conf" "$root/merged/etc/machine-id"
  echo "nameserver ${LAB_DNS:-1.1.1.1}" > "$root/merged/etc/resolv.conf"
  : > "$root/merged/etc/machine-id"
  echo "$name" > "$root/merged/etc/hostname"
  ln -sf /dev/null "$root/merged/etc/systemd/system/systemd-resolved.service"
  ln -sf /dev/null "$root/merged/etc/systemd/system/systemd-networkd.service"
  mkdir -p "$root/merged/lab"
  # real servers have the updates enabled; the base images do not
  printf 'deb http://archive.ubuntu.com/ubuntu %s main universe\n' "$suite" "$suite-updates" "$suite-security" > "$root/merged/etc/apt/sources.list"
  systemd-run --quiet --collect --unit="lab-$name" -p Delegate=yes \
    systemd-nspawn --quiet --keep-unit --machine="$name" --directory="$root/merged" --boot \
      --network-namespace-path="/run/netns/$m" --capability=CAP_NET_ADMIN,CAP_BPF \
      --system-call-filter=bpf --resolv-conf=off --bind-ro="$LAB/dl:/lab/dl" --console=read-only
  local i; for i in $(seq 150); do
    systemctl -q -M "$name" is-active multi-user.target 2>/dev/null && { echo "lab: $name ($suite) is up"; return; }
    sleep 0.2
  done; die "$name did not boot: journalctl -u lab-$name"
}
down() {
  systemctl stop "lab-$name" 2>/dev/null || true
  umount "$root/merged" 2>/dev/null || true
  ip netns pids "$name-inet" 2>/dev/null | xargs -r kill 2>/dev/null || true
  pkill -f "pasta.*/run/netns/$name-inet( |\$)" 2>/dev/null || true
  ip netns del "$name-m" 2>/dev/null || true; ip netns del "$name-inet" 2>/dev/null || true
  [ -n "$name" ] && rm -rf "${LAB:?}/run/$name" "/etc/netns/$name-m" "/etc/netns/$name-inet"
}
shift 2
case $cmd in
  up) up "$@" ;;
  down) down ;;
  put) install -D -m 0755 "$1" "$root/merged$2" ;;
  ns) exec ip netns exec "$name-m" "$@" ;;
  sh) exec systemd-run -q -M "$name" --pipe --wait -E HOME=/root -E TERM=dumb /bin/bash -s -- "$@" ;;
  *) die "unknown command $cmd" ;;
esac
