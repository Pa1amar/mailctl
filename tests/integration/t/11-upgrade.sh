#!/usr/bin/env bash
# Real upgrade: Stalwart 1.1.1 with mail in the mailbox -> the pinned version,
# while an outside server keeps delivering mail.
source "$(dirname "$0")/../lib.sh"
need "boot" boot "$M"
R=$(mroot "$M")
cat > "$R/root/old.pins" <<P
STALWART_VERSION=1.1.1
STALWART_SHA256_X86_64=e15ac79fbc9a80828bc6563bd1576245fcef66497ed5636d466a7f0c79912a19
WEBUI_VERSION=2.0.6
WEBUI_SHA256=33ad8fafba8a9f566c765f40339c1ddd411afe3a31c9a908073dfb2c178eb7f3
P
conf "$M"
MCTL0=/root/mailctl-111 INSTALL_ARGS="--pins /root/old.pins" need "install of the old version (1.1.1) exits 0" do_install "$M"
need "DNS published" publish_dns "$M"
need "activate exits 0 on 1.1.1" activate "$M"
machine_facts "$M" > "$W/facts0"; cat "$W/facts0"
eq "the installed release is 1.1.1" "$(fact "$W/facts0" current)" "releases/1.1.1"
s1=$(uniq_subject old)
need "mail S1 delivered on 1.1.1" send_in "$M" "$s1"
need "S1 is in the mailbox" imap_find "$M" "$s1" 40
so=$(uniq_subject old-out); t "outbound works on 1.1.1" send_out "$M" "$so" "$OUT_RCPT"
zone0=$(mctl "$M" dns show 2>/dev/null | grep -v '^;' | grep -v ' IN TLSA ')
api0=$(sha256sum < "$R/etc/mailctl/api-token")

pump "$M" "$W/pump" & pp=$!
sleep 3
mctl0 "$M" upgrade --yes --download-dir "$DL" > "$W/upgrade.log" 2>&1; rc=$?
sleep 3; pump_stop "$W/pump" $pp
tail -n 25 "$W/upgrade.log"
eq "upgrade exits 0" $rc 0
machine_facts "$M" > "$W/facts1"; cat "$W/facts1"
new=$(fact "$W/facts1" current)
[ "$new" != "releases/1.1.1" ] && [ -n "$new" ] && ok "current now points at the pinned release ($new)" || bad "current now points at the pinned release" "$new"
has "the running binary reports the new version" "$(msh "$M" <<< 'readlink -f /proc/$(pgrep -x stalwart | head -n 1)/exe')" "${new#releases/}"
eq "stalwart.service is active" "$(fact "$W/facts1" stalwart_active)" active
eq "stalwart.service is enabled" "$(fact "$W/facts1" stalwart_enabled)" enabled
t "S1 from before the upgrade is still in the mailbox" imap_find "$M" "$s1" 60
log "pump: $(wc -l < "$W/pump") messages accepted, $(wc -l < "$W/pump.refused") attempts refused during the upgrade"
[ "$(wc -l < "$W/pump")" -gt 0 ] && ok "control: the pump delivered mail around the upgrade" || bad "control: the pump delivered mail around the upgrade"
t "every message the server accepted around the upgrade is in the mailbox" all_present "$M" "$W/pump" 60
[ "$(wc -l < "$W/pump.refused")" -gt 0 ] && ok "port 25 was closed to the outside for part of the upgrade" || bad "port 25 was closed to the outside for part of the upgrade" "no delivery attempt was refused"
t "no recovery administrator remains" no_recovery_admin "$M"
eq "ports are open again, and only those" "$(open_ports "$M" | tr -d ' ')" "[22,25,443,465,993]"
t "the certificate is still trusted on 993" tls_ok "$M" 993
t "the certificate is still trusted on 443" tls_ok "$M" 443
eq "DKIM keys and DNS policy are unchanged by the upgrade" "$(mctl "$M" dns show 2>/dev/null | grep -v '^;' | grep -v ' IN TLSA ')" "$zone0"
eq "the API token is unchanged" "$(sha256sum < "$R/etc/mailctl/api-token")" "$api0"
s2=$(uniq_subject new); t "inbound works after the upgrade" send_in "$M" "$s2"; t "and is delivered" imap_find "$M" "$s2" 40
s3=$(uniq_subject new-out); t "outbound works after the upgrade" send_out "$M" "$s3" "$OUT_RCPT"
if f=$(sink_wait "$M" "$s3" 60); then t "both DKIM signatures still verify after the upgrade" dkim_ok "$M" "$f"; else bad "outbound after the upgrade reached the outside MX"; fi
t "dns check still passes" mctl "$M" dns check
case "$(mctl "$M" doctor > "$W/doctor.txt" 2>&1; echo $?)" in 0|1) ok "doctor reports no failure after the upgrade";; *) bad "doctor reports no failure after the upgrade" "$(tail -n 8 "$W/doctor.txt")";; esac

# same version again: no-op
before=$(msh "$M" <<< 'systemctl show stalwart -p ActiveEnterTimestampMonotonic --value')
t "upgrade to the same version exits 0" mctl0 "$M" upgrade --yes --download-dir "$DL"
eq "and does not restart the server" "$(msh "$M" <<< 'systemctl show stalwart -p ActiveEnterTimestampMonotonic --value')" "$before"
# lower version: refused
mctl0 "$M" upgrade --yes --pins /root/old.pins --download-dir "$DL" > "$W/downgrade.log" 2>&1
eq "upgrade to a lower version exits 1" $? 1
eq "and changes nothing" "$(msh "$M" <<< 'readlink /opt/stalwart/current; systemctl is-active stalwart')" "$new
active"
t "mail is still readable after the refused downgrade" imap_find "$M" "$s1" 20
finish
