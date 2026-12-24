#!/usr/bin/env bash
# Makes a mailctl that installs the current Stalwart releases.
#
#   new-version.sh [--from FILE] [--out FILE] [--download-dir DIR]
#
# Writes OUT (default: mailctl.new beside mailctl) and never changes FROM. Every file is
# compared with the SHA-256 that GitHub publishes; the server binaries must
# also carry a valid Sigstore signature of the Stalwart release workflow.
# The result is untested: run tests/integration on it before you use it.
# Needs Linux with curl, jq and cosign. Exit code: 0 written, 3 nothing new, 1 failure.
set -Eeuo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
FROM=$HERE/mailctl OUT=$HERE/mailctl.new DL=''
die() { echo "new-version: $*" >&2; exit 1; }
while [ $# -gt 0 ]; do
  [ $# -ge 2 ] || die "usage: new-version.sh [--from FILE] [--out FILE] [--download-dir DIR]"
  case $1 in --from) FROM=$2 ;; --out) OUT=$2 ;; --download-dir) DL=$2 ;; *) die "unknown option $1" ;; esac
  shift 2
done
for c in curl jq cosign; do command -v "$c" >/dev/null || die "$c is not installed"; done
[ -r "$FROM" ] || die "cannot read $FROM"
[ ! "$FROM" -ef "$OUT" ] || die "--out must not be the file it is made from"
[ -n "$DL" ] || DL=$(mktemp -d /var/tmp/new-version.XXXXXX)
mkdir -p "$DL"
pin() { sed -nE "s/^  \[$1\]=([A-Za-z0-9.-]+)$/\1/p" "$FROM"; }

declare -A NEW
release() { # REPO: saves the current release, prints its version
  curl -fsS --max-time 30 -A new-version "https://api.github.com/repos/stalwartlabs/$1/releases/latest" > "$DL/$1.json" || die "GitHub does not answer about $1"
  ! jq -r '.body // ""' "$DL/$1.json" | grep -qi 'has been withdrawn' || die "the current release of $1 was withdrawn"
  jq -er '.tag_name | select(test("^v[0-9]+(\\.[0-9]+)+$")) | .[1:]' "$DL/$1.json" || die "unexpected version of $1"
}
digest() { jq -er --arg n "$2" '.assets[] | select(.name == $n) | .digest | select(startswith("sha256:")) | .[7:]' "$DL/$1.json" || die "no SHA-256 for $2"; }
get() { # REPO DIR ASSET
  local f=$DL/$2/$3 want; want=$(digest "$1" "$3")
  mkdir -p "$DL/$2"
  if [ ! -f "$f" ]; then
    curl -fsSL --proto '=https' --retry 4 -o "$f.part" "$(jq -er --arg n "$3" '.assets[] | select(.name == $n).browser_download_url' "$DL/$1.json")" || die "download failed: $3"
    mv "$f.part" "$f"
  fi
  [ "$(sha256sum "$f" | cut -d' ' -f1)" = "$want" ] || die "$f is not the published file"
}

changed=0
for x in STALWART:stalwart CLI:cli WEBUI:webui SPAM_RULES:spam-filter; do
  k=${x%%:*}; old=$(pin "${k}_VERSION"); [ -n "$old" ] || die "$FROM has no ${k}_VERSION"
  v=$(release "${x#*:}"); NEW[${k}_VERSION]=$v
  if [ "$v" = "$old" ]; then printf '%-11s %s\n' "${x#*:}" "$old"; continue; fi
  [ "$(printf '%s\n' "$old" "$v" | sort -V | tail -n 1)" = "$v" ] || die "${x#*:}: the current release $v is older than the pinned $old"
  printf '%-11s %s -> %s\n' "${x#*:}" "$old" "$v"; changed=1
done
[ "$changed" = 1 ] || { echo "nothing new"; exit 3; }

s=${NEW[STALWART_VERSION]} c=${NEW[CLI_VERSION]} w=${NEW[WEBUI_VERSION]} r=${NEW[SPAM_RULES_VERSION]}
pids=()
for a in x86_64 aarch64; do
  get stalwart "stalwart-$s" "stalwart-$a-unknown-linux-gnu.tar.gz" & pids+=($!)
  get stalwart "stalwart-$s" "stalwart-$a-unknown-linux-gnu.tar.gz.sigstore.json" & pids+=($!)
  get cli "cli-$c" "stalwart-cli-$a-unknown-linux-gnu.tar.xz" & pids+=($!)
done
get webui "webui-$w" webui.zip & pids+=($!)
get spam-filter "spam-filter-$r" spam-filter-rules.json.gz & pids+=($!)
failed=0; for p in "${pids[@]}"; do wait "$p" || failed=1; done
[ "$failed" = 0 ] || die "nothing was written"

for a in x86_64 aarch64; do
  f=$DL/stalwart-$s/stalwart-$a-unknown-linux-gnu.tar.gz
  cosign verify-blob --new-bundle-format --bundle "$f.sigstore.json" \
    --certificate-oidc-issuer https://token.actions.githubusercontent.com \
    --certificate-identity-regexp "^https://github\.com/stalwartlabs/stalwart/\.github/workflows/[^@]+@refs/tags/v${s//./\\.}\$" \
    "$f" >/dev/null || die "the signature of $f is not valid; nothing was written"
  echo "signature of the $a server is valid"
  NEW[STALWART_SHA256_${a^^}]=$(digest stalwart "stalwart-$a-unknown-linux-gnu.tar.gz")
  NEW[CLI_SHA256_${a^^}]=$(digest cli "stalwart-cli-$a-unknown-linux-gnu.tar.xz")
done
NEW[WEBUI_SHA256]=$(digest webui webui.zip)
NEW[SPAM_RULES_SHA256]=$(digest spam-filter spam-filter-rules.json.gz)

edits=()
for k in "${!NEW[@]}"; do
  [ "$(grep -c "^  \[$k\]=" "$FROM")" = 1 ] || die "$FROM has no single line for $k"
  edits+=(-e "s/^  \[$k\]=.*/  [$k]=${NEW[$k]}/")
done
v=$(sed -nE 's/^readonly MAILCTL_VERSION=([0-9]+\.[0-9]+\.[0-9]+)$/\1/p' "$FROM"); [ -n "$v" ] || die "$FROM has no MAILCTL_VERSION"
edits+=(-e "s/^readonly MAILCTL_VERSION=.*/readonly MAILCTL_VERSION=${v%.*}.$((${v##*.} + 1))/")
sed "${edits[@]}" "$FROM" > "$OUT.part"; bash -n "$OUT.part"; mv "$OUT.part" "$OUT"
echo "written: $OUT (not tested yet); downloads are in $DL"
