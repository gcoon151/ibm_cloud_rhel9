#!/bin/bash
# check-pause-bundle.sh <image.qcow2> <payload-image-ref>
# Asserts the pause bundle inside the finished image is byte-identical (config.json + pause binary) to the
# /pause-bundle.tar.gz inside the payload image the build claims to use. Red Hat's Konflux build takes the bundle
# from the same payload image as the binaries; this proves we did too (Lesson: 2026-12-14, the Konflux dev default
# was shipped for 2 months while build-rhel10-overlay.sh logged "from released payload").
# Runs on the build host (needs sudo podman, guestfish). Exit 0 = identical, 1 = differs or cannot check.
set -euo pipefail
QCOW2="${1:?usage: check-pause-bundle.sh <image.qcow2> <payload-image-ref>}"
PAYLOAD="${2:?usage: check-pause-bundle.sh <image.qcow2> <payload-image-ref>}"
[[ -f "$QCOW2" ]] || { echo "ERROR: image not found: $QCOW2" >&2; exit 1; }
T=$(mktemp -d "${TMPDIR:-/var/tmp}/pause-check-XXXXXX")
trap 'sudo rm -rf "$T"' EXIT

CID=$(sudo podman create "$PAYLOAD" /bin/true | tail -1)
sudo podman cp "$CID:/pause-bundle.tar.gz" "$T/payload.tgz" >/dev/null
sudo podman rm "$CID" >/dev/null 2>&1 || true
sudo chown "$(id -u):$(id -g)" "$T/payload.tgz"
mkdir "$T/ref"; tar xzf "$T/payload.tgz" -C "$T/ref"
for f in config.json rootfs/pause; do
    [[ -s "$T/ref/pause_bundle/$f" ]] || { echo "ERROR: payload bundle has no pause_bundle/$f" >&2; exit 1; }
done

LIBGUESTFS_BACKEND=direct guestfish --ro -a "$QCOW2" -i <<EOS
download /pause_bundle/config.json $T/img.config.json
download /pause_bundle/rootfs/pause $T/img.pause
EOS
[[ -s "$T/img.config.json" && -s "$T/img.pause" ]] || { echo "ERROR: image has no /pause_bundle" >&2; exit 1; }

rc=0
for pair in "config.json:img.config.json" "rootfs/pause:img.pause"; do
    ref=$(sha256sum "$T/ref/pause_bundle/${pair%%:*}" | cut -c1-64)
    img=$(sha256sum "$T/${pair#*:}" | cut -c1-64)
    if [[ "$ref" == "$img" ]]; then echo "  ✓ ${pair%%:*} identical (sha256 ${ref:0:16}...)"
    else echo "  ✗ ${pair%%:*} DIFFERS: payload ${ref:0:16}... image ${img:0:16}..." >&2; rc=1; fi
done
[[ $rc -eq 0 ]] && echo "✓ Pause bundle in image is byte-identical to $PAYLOAD" || echo "ERROR: pause bundle is NOT from $PAYLOAD" >&2
exit $rc
