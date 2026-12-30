#!/bin/bash
# Default hostname for a system installed from this image. Runs from
# kleinia-default-hostname.service before the display manager; the unit's
# conditions keep it out of the live session and off any system whose
# /etc/hostname already carries a name.
#
# The default is kleinia-<first four characters of /etc/machine-id>, not a
# fixed "kleinia": every machine sharing one name collides on the local
# network, avahi renames the later ones to kleinia-2.local and reports the
# clash, and a DHCP-supplied host name overwrites the other machine's record
# in dynamic DNS. The machine id suffix needs no extra state, is stable across
# reboots and upgrades, and keeps the name reproducible from the system alone.
# The installer writes the name the user chose, so this only runs when the
# user left it empty.
set -u

HOSTNAME_FILE=/etc/hostname
MACHINE_ID_FILE=/etc/machine-id

# any non-blank content is a name someone set; leave it alone
if [ -s "$HOSTNAME_FILE" ] && [ -n "$(tr -d '[:space:]' < "$HOSTNAME_FILE")" ]; then
    exit 0
fi

if [ ! -s "$MACHINE_ID_FILE" ]; then
    echo "kleinia-default-hostname: no machine id in $MACHINE_ID_FILE; cannot derive the default hostname (expected systemd-machine-id-setup to have written 32 hex characters)" >&2
    exit 1
fi

MACHINE_ID=$(tr -d '[:space:]' < "$MACHINE_ID_FILE")
case "$MACHINE_ID" in
    uninitialized|*[!0-9a-f]*)
        echo "kleinia-default-hostname: $MACHINE_ID_FILE holds '$MACHINE_ID'; cannot derive the default hostname (expected 32 lowercase hex characters)" >&2
        exit 1
        ;;
esac
if [ "${#MACHINE_ID}" -lt 4 ]; then
    echo "kleinia-default-hostname: $MACHINE_ID_FILE holds only ${#MACHINE_ID} characters; cannot derive the default hostname (expected at least 4)" >&2
    exit 1
fi

NAME="kleinia-${MACHINE_ID:0:4}"
printf '%s\n' "$NAME" > "$HOSTNAME_FILE" || {
    echo "kleinia-default-hostname: failed to write $HOSTNAME_FILE; the system keeps the transient hostname" >&2
    exit 1
}
hostname "$NAME" || {
    echo "kleinia-default-hostname: wrote $NAME to $HOSTNAME_FILE but 'hostname $NAME' failed; the running kernel name is unchanged until reboot" >&2
    exit 1
}
echo "kleinia-default-hostname: set default hostname $NAME"
