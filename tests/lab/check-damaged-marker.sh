#!/usr/bin/env bash
# Runs inside a lab machine with mailctl installed. A damaged upgrade marker
# must make upgrade, backup and restore refuse, and leave the server running.
echo > /etc/mailctl/state/upgrade
/root/mailctl upgrade --yes
echo "upgrade rc=$?"
mailctl backup
echo "backup rc=$?"
mailctl restore --yes
echo "restore rc=$?"
systemctl is-active stalwart
readlink /opt/stalwart/current
mailctl user list
