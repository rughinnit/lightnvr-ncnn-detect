#!/bin/sh
# Optional: hide other users' processes (including root services) from
# non-root users, so the camera password cannot be read back out of
# /proc/<pid>/cmdline with ps or /proc.
#
# Run as root: sudo sh /home/axioo/objdet/hide-pids.sh
# Revert:      remove the "proc /proc ... hidepid=2" line from /etc/fstab
#              and run: sudo mount -o remount,hidepid=0 /proc
set -eu

if [ "$(id -u)" -ne 0 ]; then
    echo "error: run with sudo" >&2
    exit 1
fi

if grep -qE '^[[:space:]]*proc[[:space:]]+/proc[[:space:]]' /etc/fstab; then
    echo "note: /etc/fstab already has a /proc entry, leaving it untouched:"
    grep -E '^[[:space:]]*proc[[:space:]]+/proc[[:space:]]' /etc/fstab
else
    cp -p /etc/fstab "/root/fstab.bak.$(date +%Y%m%d%H%M%S)"
    echo 'proc /proc proc defaults,hidepid=2 0 0' >> /etc/fstab
    echo "added hidepid=2 entry to /etc/fstab"
fi

mount -o remount,hidepid=2,nosuid,nodev,noexec /proc
echo "current /proc options:"
findmnt -no OPTIONS /proc

echo
echo "check as the normal user: ps aux should only list that user's processes"

