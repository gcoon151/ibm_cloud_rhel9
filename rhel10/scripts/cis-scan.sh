#!/bin/bash
# =============================================================================
# cis-scan.sh — boot a finished RHEL 10 podvm QCOW2 locally (qemu/OVMF) and run the
# OpenSCAP CIS Level 1 Server scan inside it. Runs ON THE BUILD HOST.
#
# The QCOW2 is never modified: the guest boots from a throw-away qcow2 backing-file overlay.
# Nothing the scan installs (openscap, scap-security-guide) or registers survives.
#
# Usage:   bash rhel10/scripts/cis-scan.sh /path/to/image.qcow2 [profile]
# Needs:   .env at repo root with ORG_ID + ACTIVATION_KEY (RHSM; read via stdin, never logged)
# Output:  cis_results/<image-name>/{results.xml,report.html,oscap.out,failures.tsv,summary.txt}
# Time:    ~10 min (boot ~1 min, dnf install ~2 min, oscap ~3-5 min)
#
# Why the /etc/rhsm copy step: the kickstarts mount an empty tmpfs on /etc/rhsm (needed so IBM Cloud
# instantiation can register on boot); it hides the package's files. Lesson 81 workaround copies them in.
# =============================================================================
set -euo pipefail

IMG="${1:?usage: cis-scan.sh <image.qcow2> [profile]}"
PROFILE="${2:-xccdf_org.ssgproject.content_profile_cis_server_l1}"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
NAME="$(basename "${IMG%.qcow2}")"
OUT="${CIS_OUT_DIR:-${REPO_ROOT}/cis_results}/${NAME}"
PORT="${CIS_SSH_PORT:-$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])')}"   # free port => concurrent scans do not collide
WORK="$(mktemp -d /tmp/cis-scan-XXXXXX)"
KEY="${CIS_SSH_KEY:-$HOME/.ssh/id_ed25519}"
QPID=""

[[ -f "$IMG" ]] || { echo "ERROR: image not found: $IMG" >&2; exit 1; }
[[ -f "$KEY" && -f "$KEY.pub" ]] || { echo "ERROR: ssh key $KEY(.pub) missing" >&2; exit 1; }
[[ -f "${REPO_ROOT}/.env" ]] || { echo "ERROR: ${REPO_ROOT}/.env missing" >&2; exit 1; }
set -a; source "${REPO_ROOT}/.env"; set +a
[[ -n "${ORG_ID:-}" && -n "${ACTIVATION_KEY:-}" ]] || { echo "ERROR: ORG_ID/ACTIVATION_KEY not in .env" >&2; exit 1; }
mkdir -p "$OUT"

SSH_OPTS=(-i "$KEY" -p "$PORT" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=5 -o IdentitiesOnly=yes)
SSH_USER=""
rsh() { ssh "${SSH_OPTS[@]}" "${SSH_USER}@127.0.0.1" "$@"; }

cleanup() {
    if [[ -n "$SSH_USER" ]]; then
        rsh 'sudo subscription-manager unregister >/dev/null 2>&1 || true' 2>/dev/null || true
    fi
    [[ -n "$QPID" ]] && kill "$QPID" 2>/dev/null || true
    [[ -s "$WORK/console.log" ]] && cp "$WORK/console.log" "$OUT/console.log" 2>/dev/null || true
    rm -rf "$WORK"
}
trap cleanup EXIT

echo "--- 1. overlay + cloud-init seed ---"
# Overlay is sized UP to whole GiB, like IBM Cloud presents the boot volume (Lesson 121). Booting at the
# image's own odd virtual size hides the tail-gap bug (scratch 8 GiB locally, 34 MiB in the cloud).
VSIZE=$(qemu-img info --output json "$IMG" | python3 -c 'import sys,json;print(json.load(sys.stdin)["virtual-size"])')
OVL_SIZE=$(( (VSIZE + 1073741823) / 1073741824 ))G
qemu-img create -q -f qcow2 -F qcow2 -b "$(readlink -f "$IMG")" "$WORK/overlay.qcow2" "$OVL_SIZE"
echo "  overlay virtual size: $OVL_SIZE (image: $VSIZE bytes)"
cp /usr/share/OVMF/OVMF_VARS_4M.fd "$WORK/vars.fd"
# runcmd: hardened images are built with sshd MASKED (SSHD_SERVICE=false). The scan needs ssh, so unmask and
# start sshd here, in the throw-away overlay only. The image file is never modified, so the scan covers the
# shipped image plus sshd unmasked. A no-op when sshd is not masked.
cat > "$WORK/user-data" <<EOF
#cloud-config
disable_root: false
ssh_pwauth: false
ssh_authorized_keys:
  - $(cat "$KEY.pub")
runcmd:
  - [ sh, -c, "firewall-cmd --add-service=ssh >/dev/null 2>&1 || true" ]
  - [ systemctl, unmask, sshd.service ]
  - [ systemctl, enable, --now, sshd.service ]
EOF
printf 'instance-id: cis-scan\nlocal-hostname: cis-scan\n' > "$WORK/meta-data"
cloud-localds "$WORK/seed.iso" "$WORK/user-data" "$WORK/meta-data"

echo "--- 2. boot ---"
boot() {
    qemu-system-x86_64 -enable-kvm -cpu host -machine q35 -m "${CIS_MEM:-6144}" -smp 4 -display none \
        -serial "file:$WORK/console.log" -no-reboot \
        -drive if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
        -drive if=pflash,format=raw,file="$WORK/vars.fd" \
        -drive file="$WORK/overlay.qcow2",if=virtio,format=qcow2 \
        -drive file="$WORK/seed.iso",if=virtio,format=raw \
        -netdev user,id=net0,hostfwd=tcp:127.0.0.1:${PORT}-:22 -device virtio-net-pci,netdev=net0 &
    QPID=$!
}
boot
RESTARTS=0

echo "--- 3. wait for ssh (max 600s) ---"
for i in $(seq 1 120); do
    for u in root vpcuser; do
        if ssh "${SSH_OPTS[@]}" -o BatchMode=yes "$u@127.0.0.1" true 2>/dev/null; then SSH_USER="$u"; break 2; fi
    done
    if grep -aqE "Freezing execution|Kernel panic|Failed to allocate manager object" "$WORK/console.log" 2>/dev/null; then
        echo "ERROR: guest died at boot (see console.log):" >&2; grep -aE "Freezing|panic|Failed to allocate" "$WORK/console.log" | head -3 >&2; exit 1
    fi
    if ! kill -0 "$QPID" 2>/dev/null; then
        echo "ERROR: qemu exited early (autorelabel reboot loop? image edited without --no-selinux-relabel)" >&2
        grep -a -iE "panic|verity|Failed to allocate|autorelabel" "$WORK/console.log" | head -3 >&2; exit 1
    fi
    sleep 5
done
[[ -n "$SSH_USER" ]] || { echo "ERROR: no ssh within 600s (cloud-init seed not honoured?). Console tail:" >&2; tail -c 600 "$WORK/console.log" >&2; exit 1; }
echo "  ssh up as $SSH_USER"
SUDO=""; [[ "$SSH_USER" != "root" ]] && SUDO="sudo"
echo "--- 3b. runtime smoke: scratch must back /run/kata-containers (Lesson 111) ---"
# Static gates cannot see mount topology; only a boot can. /run/kata-containers is a bind mount of /kata-containers
# (base-image run-kata\x2dcontainers.mount). If scratch is not mounted, image-rs overlay mounts fail with
# "not supported as upperdir" and every guest image pull dies as "Failed to create bundle". Fail here, before any upload.
SMOKE_OUT=""
for i in $(seq 1 12); do
    SMOKE_OUT=$(rsh "findmnt -no SOURCE /run/kata-containers 2>/dev/null" 2>/dev/null || true)
    [[ "$SMOKE_OUT" == *"/dev/mapper/scratch"* ]] && break
    sleep 5
done
if [[ "$SMOKE_OUT" != *"/dev/mapper/scratch"* ]]; then
    echo "ERROR: /run/kata-containers is NOT backed by /dev/mapper/scratch (findmnt SOURCE='${SMOKE_OUT}'). Image cannot pull containers." >&2
    echo "       Check kata-agent.service.d/10-override.conf ExecStartPre guard (must test /proc/mounts, not 'mountpoint -q')." >&2
    exit 1
fi
OVL_TEST='d=/run/kata-containers/image/overlay/smoke; '"$SUDO"' mkdir -p $d/u $d/w $d/l $d/m && '"$SUDO"' mount -t overlay overlay -o lowerdir=$d/l,upperdir=$d/u,workdir=$d/w $d/m; rc=$?; '"$SUDO"' umount $d/m 2>/dev/null; '"$SUDO"' rm -rf $d; exit $rc'
rsh "$OVL_TEST" >/dev/null 2>&1 || { echo "ERROR: overlay mount with upperdir under /run/kata-containers/image failed (image-rs would fail with 'Failed to create bundle')" >&2; exit 1; }
echo "  ✓ /run/kata-containers source: ${SMOKE_OUT}; overlay upperdir mount OK"
# Lesson 121: size gate. Mount topology passed on a 16 MB scratch before; require >= 2 GiB.
SCRATCH_BYTES=$(rsh "$SUDO blockdev --getsize64 /dev/mapper/scratch" 2>/dev/null | tr -dc 0-9)
if [[ -z "$SCRATCH_BYTES" || "$SCRATCH_BYTES" -lt 2147483648 ]]; then
    echo "ERROR: scratch is ${SCRATCH_BYTES:-unknown} bytes (< 2 GiB) on a ${OVL_SIZE} disk. Repart chose a tail gap? (Lesson 121)" >&2
    rsh "lsblk -b -o NAME,SIZE,LABEL" >&2 || true
    exit 1
fi
echo "  ✓ scratch size: $(( SCRATCH_BYTES / 1048576 )) MiB (>= 2048 MiB)"



# Optional: Tenable-equivalent checks + runtime regression checks (cis-tenable-check.sh), piped over stdin.
if [[ "${CIS_TENABLE:-0}" == "1" ]]; then
    echo "--- 3c. Tenable-equivalent + runtime regression checks ---"
    rsh "$SUDO bash -s" < "${REPO_ROOT}/rhel10/scripts/cis-tenable-check.sh" > "$OUT/tenable-eq.txt" 2>&1 || true
    grep -aE '^(FAIL|INFO|TENABLE_EQ)' "$OUT/tenable-eq.txt" || { echo "ERROR: tenable-eq.txt has no result lines" >&2; tail -5 "$OUT/tenable-eq.txt" >&2; exit 17; }
    if [[ "${CIS_SKIP_OSCAP:-0}" == "1" ]]; then echo "✓ CIS_SKIP_OSCAP=1: skipping OpenSCAP; results in $OUT/tenable-eq.txt"; exit 0; fi
fi

echo "--- 4. rhsm workaround + register + install openscap + scan (remote) ---"
# Script and creds go over stdin only (not visible in ps, not written to disk on either side).
{
    printf 'ORG_ID=%q\nACTIVATION_KEY=%q\nPROFILE=%q\n' "$ORG_ID" "$ACTIVATION_KEY" "$PROFILE"
    cat <<'REMOTE'
set -u
mkdir -p /mnt/rootview && mount --bind / /mnt/rootview
cp -a /mnt/rootview/etc/rhsm/{ca,facts,pluginconf.d,rhsm.conf} /etc/rhsm/
umount /mnt/rootview
[ -s /etc/rhsm/ca/redhat-uep.pem ] || { echo "ERROR: rhsm ca copy failed"; exit 11; }
subscription-manager register --org="$ORG_ID" --activationkey="$ACTIVATION_KEY" --force 2>&1 | sed -E 's/(activationkey=)[^ ]+/\1***/' | tail -2
subscription-manager status | grep -q 'Overall Status: Registered' || { echo "ERROR: not registered"; exit 12; }
dnf install -y openscap-scanner scap-security-guide >/root/dnf.out 2>&1 || { tail -5 /root/dnf.out; echo "ERROR: dnf install failed"; exit 13; }
echo "SSG_VERSION=$(rpm -q scap-security-guide)"
DS=/usr/share/xml/scap/ssg/content/ssg-rhel10-ds.xml
[ -f "$DS" ] || { echo "ERROR: $DS missing"; exit 14; }
oscap xccdf eval --profile "$PROFILE" --results /root/results.xml --report /root/report.html "$DS" >/root/oscap.out 2>&1
rc=$?   # 0 = all pass, 2 = some fail, anything else = scan error
[ "$rc" = 0 ] || [ "$rc" = 2 ] || { tail -5 /root/oscap.out; echo "ERROR: oscap rc=$rc"; exit 15; }
RID=$(grep -o 'TestResult id="[^"]*"' /root/results.xml | head -1 | cut -d'"' -f2)
oscap xccdf generate fix --fix-type bash --result-id "$RID" --output /root/fix.sh /root/results.xml >/dev/null 2>&1 || true
echo "OSCAP_RC=$rc"
REMOTE
} | rsh "$SUDO bash -s"

echo "--- 5. fetch results ---"
for f in results.xml report.html oscap.out fix.sh; do
    rsh "$SUDO cat /root/$f" > "$OUT/$f"
    [[ -s "$OUT/$f" ]] || { echo "ERROR: $f empty" >&2; exit 16; }
done

echo "--- 6. summarise ---"
WAIVERS="${CIS_WAIVERS:-${REPO_ROOT}/rhel10/cis-waivers.tsv}"
[[ -f "$WAIVERS" ]] || { echo "ERROR: waiver file missing: $WAIVERS" >&2; exit 17; }
python3 - "$OUT" "$WAIVERS" <<'PY'
import sys, xml.etree.ElementTree as ET, collections
out = sys.argv[1]
waived = {l.split("\t")[0] for l in open(sys.argv[2]).read().splitlines()[1:] if l.strip()}
root = ET.parse(out + "/results.xml").getroot()
ns = {"x": root.tag.split("}")[0].strip("{")}
counts = collections.Counter(); fails = []
for rr in root.iter("{%s}rule-result" % ns["x"]):
    res = rr.findtext("x:result", namespaces=ns)
    counts[res] += 1
    if res == "fail":
        fails.append((rr.get("idref").replace("xccdf_org.ssgproject.content_rule_", ""), rr.get("severity", "")))
with open(out + "/failures.tsv", "w") as f:
    f.write("rule_id\tseverity\n")
    for rid, sev in sorted(fails): f.write(f"{rid}\t{sev}\n")
unwaived = [(r, s) for r, s in sorted(fails) if r not in waived]
with open(out + "/unwaived.tsv", "w") as f:
    f.write("rule_id\tseverity\n")
    for rid, sev in unwaived: f.write(f"{rid}\t{sev}\n")
line = f"pass={counts['pass']} fail={counts['fail']} notapplicable={counts['notapplicable']} error={counts['error']} notchecked={counts['notchecked']} unknown={counts['unknown']}"
open(out + "/summary.txt", "w").write(line + "\n")
print(line)
print(f"UNWAIVED={len(unwaived)} " + " ".join(r for r, _ in unwaived))
PY
echo "✓ results in $OUT"
# Release gate: with CIS_ENFORCE=1 any failing rule that is not in the waiver file fails the scan (exit 18).
# Dev loops leave it unset so they can iterate on failures.
if [[ "${CIS_ENFORCE:-0}" = 1 ]] && [[ $(wc -l < "$OUT/unwaived.tsv") -gt 1 ]]; then
    echo "ERROR: unwaived CIS failures (see $OUT/unwaived.tsv)" >&2
    exit 18
fi
