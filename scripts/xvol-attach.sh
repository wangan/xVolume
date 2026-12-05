#!/bin/bash
# Attach an iSCSI LUN or NVMe/TCP namespace as a real block device, end to end.
#
#   sudo scripts/xvol-attach.sh <portal> <target-iqn-or-nqn> [lun-or-nsid]
#   sudo scripts/xvol-attach.sh 192.0.2.10 iqn.2026-11.example.storage:lun0 0
#   sudo scripts/xvol-attach.sh '[2001:db8::34]:3261' iqn.2026-11.example.storage:lun0 0
#   sudo scripts/xvol-attach.sh 192.0.2.10:4420 nqn.2026-11.example.storage:disk0 1
#
# Three layers get set up:
#   1. the FSKit volume that serves the LUN/NS as lun0.img
#   2. DiskImages attaching that file, producing /dev/diskN
#   3. whatever filesystem is on it, mounted normally by DiskArbitration
#
# Step 1's mount point is deliberately hidden under ~/Library/Caches. It is an
# implementation detail — the user wants the volume, not the raw LUN — and a
# visible mount containing a 40 GiB "lun0.img" invites someone to copy, back up
# or delete it. Caches is the right place: it is per-user, conventionally
# ignored by Time Machine and by the user, and nothing there is precious.
#
# Nothing is *stored* in Caches. lun0.img is a live 1:1 view of the LUN served
# by the extension, so a cache sweep cannot lose data: while the volume is
# mounted the mount point's contents are the extension's, not the directory's,
# and once unmounted the leftover directory is empty and recreated on demand.
set -uo pipefail

PORTAL="${1:?usage: xvol-attach.sh <portal> <target-iqn-or-nqn> [lun-or-nsid]}"
TARGET="${2:?usage: xvol-attach.sh <portal> <target-iqn-or-nqn> [lun-or-nsid]}"
if [ -n "${3:-}" ]; then
    LUN="$3"
elif [[ "$TARGET" == nqn.* ]]; then
    LUN="1"
else
    LUN="0"
fi

if [[ "$TARGET" == nqn.* ]]; then
    SCHEME="nvme"
else
    SCHEME="iscsi"
fi

# An IPv6 portal is bracketed, as in a URL: [fe80::1%en0] or [2001:db8::34]:3261.
# The tag hashes it without the brackets, as the app does (MountpointTag); the
# URL keeps them and escapes the zone separator. xvol-detach.sh derives the
# tag the same way — change both or neither.
case "$PORTAL" in
    \[*\]*) V6="${PORTAL#\[}"; V6="${V6%%\]*}"
            TAG_PORTAL="$V6${PORTAL#*\]}"
            URL_PORTAL="[${V6//%/%25}]${PORTAL#*\]}" ;;
    *)      TAG_PORTAL="$PORTAL"; URL_PORTAL="$PORTAL" ;;
esac

# Run as root (mount -F needs it), but hide the mount in the *invoking* user's
# Caches, not root's.
REAL_USER="${SUDO_USER:-$(whoami)}"
REAL_HOME=$(eval echo "~$REAL_USER")

# One directory per target+LUN so several LUNs can be attached at once. The
# name is a hash: an IQN/NQN contains characters that are awkward in a path, and
# the directory is never meant to be read by a human anyway.
TAG=$(printf '%s|%s|%s' "$TAG_PORTAL" "$TARGET" "$LUN" | shasum -a 256 | cut -c1-16)
HIDDEN="$REAL_HOME/Library/Caches/io.wangan.xvolume/$TAG"
MOUNT_QUERY="${XVOLUME_MOUNT_QUERY:-}"

# Single-writer guard across the entire mount table: refuse to attach if the
# same target IQN/NQN + LUN (or cache tag) is already mounted anywhere on this host
# (including any FSKit mount or alias portal/mountpoint).
EXISTING_MOUNT=$(/sbin/mount | awk -v iqn="$TARGET" -v lun="$LUN" -v hidden="$HIDDEN" -v tag="$TAG" '
BEGIN {
    iqn_lc = tolower(iqn)
    suffix = "/" iqn_lc "/" lun
}
{
    # Strip optional query string (?reads=...&writes=...) from URI field ($1)
    uri_lc = tolower($1)
    sub(/\?.*$/, "", uri_lc)
    has_suffix = (length(uri_lc) >= length(suffix) && substr(uri_lc, length(uri_lc) - length(suffix) + 1) == suffix)
    has_tag = (index($0, "/" tag " ") > 0)
    is_exact_mp = (index($0, " on " hidden " ") > 0)
    if (has_suffix || has_tag || is_exact_mp) {
        print $0
    }
}')

if [ -n "$EXISTING_MOUNT" ]; then
    echo "REFUSED: target $TARGET LUN $LUN is already mounted (single-writer guard prevents attaching a second writer):" >&2
    echo "$EXISTING_MOUNT" | sed 's/^/  /' >&2
    exit 1
fi

# Created under sudo, so hand both levels back to the user whose Caches this
# is — otherwise root-owned directories accumulate in their home and ordinary
# cleanup cannot remove them.
mkdir -p "$HIDDEN"
chown "$REAL_USER" "$(dirname "$HIDDEN")" "$HIDDEN" 2>/dev/null || true

echo "== serving LUN as a file (hidden at $HIDDEN)"
if ! /sbin/mount -F -t xvolume -o nodev,nosuid,noowners,noatime "${SCHEME}://$URL_PORTAL/$TARGET/$LUN$MOUNT_QUERY" "$HIDDEN"; then
    echo "FAILED to mount the FSKit volume." >&2
    echo "  - is xvold running?  launchctl print system/io.wangan.xvolume.daemon" >&2
    echo "  - is the module enabled? see docs/fskit-notes.md" >&2
    exit 1
fi

IMG="$HIDDEN/lun0.img"
[ -f "$IMG" ] || { echo "no lun0.img at $IMG" >&2; exit 1; }
echo "== LUN size: $(stat -f %z "$IMG") bytes"

echo "== attaching with DiskImages"
# -noverify: there is no checksum to verify on a raw LUN, and the scan would
# read the entire device over the network before anything could be mounted.
OUT=$(hdiutil attach -imagekey diskimage-class=CRawDiskImage -noverify "$IMG" 2>&1)
rc=$?
echo "$OUT" | sed 's/^/    /'
if [ $rc -ne 0 ]; then
    echo "FAILED to attach the image." >&2
    echo "  If this says 'no mountable file systems', the LUN is blank —" >&2
    echo "  partition and format it, then re-run." >&2
    exit 1
fi

DEV=$(echo "$OUT" | awk 'NR==1{print $1}')
echo "== attached as $DEV"

# Report mount points from hdiutil's own output. Grepping /sbin/mount for $DEV
# is wrong: APFS mounts a *synthesized* container disk with a different number
# (disk8 -> disk9s1), so that check reports "not mounted" on a healthy volume.
MOUNTS=$(echo "$OUT" | awk '$3 ~ /^\// {print $3}')
if [ -n "$MOUNTS" ]; then
    while IFS= read -r mp; do
        [ -n "$mp" ] || continue
        /sbin/mount -u -o noatime,noowners,nosuid,nodev "$mp" 2>/dev/null || true
    done <<< "$MOUNTS"
    echo "== mounted at:"
    echo "$MOUNTS" | sed 's/^/    /'
else
    echo "== no filesystem mounted — the LUN is blank or unformatted"
fi
echo "ATTACH-OK $DEV"
