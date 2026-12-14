#!/usr/bin/env bash
# =============================================================================
# build-rhel10-overlay.sh
#
# Run the CoCo + Uptycs overlay on a RHEL 10 base QCOW2 from Image Builder.
# Designed to run on the RHEL 9 build host (gcoon@192.168.1.196).
#
# Usage:
#   ./rhel10/scripts/build-rhel10-overlay.sh <path-to-base.qcow2>
#
# Required env vars (or set in .env at repo root):
#   RH_USERNAME        registry.redhat.io username
#   RH_PASSWORD        registry.redhat.io password
#   ORG_ID             Red Hat org ID for subscription-manager
#   ACTIVATION_KEY     Red Hat activation key
#
# Optional env vars:
#   PAYLOAD_TAG        OSC payload tag (default: 1.13.1)
#   SSHD_SERVICE       true (default, SSH enabled) or false (hardened)
#   OUTPUT_PREFIX      QCOW2 output name prefix (default: rhel10)
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

# Load .env. A variable the caller set explicitly on the command line wins over .env: the host .env has
# SSHD_SERVICE=true, which silently overrode SSHD_SERVICE=false and shipped sshd in every "hardened" image.
_CALLER_SSHD_SET="${SSHD_SERVICE+set}"; _CALLER_SSHD="${SSHD_SERVICE:-}"
if [[ -f "${REPO_ROOT}/.env" ]]; then
    set -a; source "${REPO_ROOT}/.env"; set +a
    echo "✓ Loaded .env"
fi
if [[ "${_CALLER_SSHD_SET}" == "set" ]]; then SSHD_SERVICE="${_CALLER_SSHD}"; fi

# Args
BASE_QCOW2="${1:-}"
if [[ -z "${BASE_QCOW2}" || ! -f "${BASE_QCOW2}" ]]; then
    echo "Usage: $0 <path-to-rhel10-base.qcow2>"
    exit 1
fi

# Defaults
PAYLOAD_TAG="${PAYLOAD_TAG:-1.13.1}"
SSHD_SERVICE="${SSHD_SERVICE:-true}"
# A hardened image must have SSH disabled and masked. podvm_maker.sh only masks sshd when
# SSHD_SERVICE=false, so refuse a hardened build that would silently ship a running sshd
# (rhel10-hardened-2026110619 was built that way).
if [[ "${HARDENED:-0}" != "0" && -n "${HARDENED:-}" && "${SSHD_SERVICE}" != "false" ]]; then
    echo "ERROR: HARDENED=${HARDENED} requires SSHD_SERVICE=false (SSH disabled and masked); got SSHD_SERVICE=${SSHD_SERVICE}" >&2
    exit 1
fi
OUTPUT_PREFIX="${OUTPUT_PREFIX:-$([[ -n "${HARDENED:-}" && "${HARDENED:-0}" != "0" ]] && echo rhel10-hardened || echo rhel10)}"
BOOT_MODE="${BOOT_MODE:-grub}"
DATE=$(date -u +%Y%m%d%H)
# Overlay output goes alongside the base in /var/lib/libvirt/images/rhel10/
# so it is safe from /tmp cleanups and on the same filesystem.
OUTPUT_DIR="/var/lib/libvirt/images/rhel10"
OUTPUT_QCOW2="${OUTPUT_DIR}/${OUTPUT_PREFIX}-${DATE}.qcow2"
# Log file alongside the image — tied to the same date serial.
BUILD_LOG="${OUTPUT_DIR}/${OUTPUT_PREFIX}-build-${DATE}.log"
COCO_SCRIPTS_DIR="${REPO_ROOT}/rhel10/coco-podvm-scripts"
COS_BUCKET="coon-coco-us-east"
COS_REGION="us-east"

# Validate required vars — check for missing AND for placeholder values from .env.example
for v in RH_USERNAME RH_PASSWORD ORG_ID ACTIVATION_KEY; do
    val="${!v:-}"
    if [[ -z "$val" ]]; then
        echo "ERROR: $v is not set. Copy .env.example to .env and fill in real values." >&2
        exit 1
    fi
    if [[ "$val" == *"your_"* || "$val" == *"_here"* || "$val" == *"_example"* ]]; then
        echo "ERROR: $v looks like an unfilled placeholder: '$val'" >&2
        echo "       .env.example was probably copied over .env. Restore real credentials." >&2
        exit 1
    fi
done

echo "================================================================="
echo "RHEL 10 peer pod overlay build"
echo "  Base QCOW2:  $BASE_QCOW2"
echo "  Output:      $OUTPUT_QCOW2"
echo "  Build log:   $BUILD_LOG"
echo "  Payload tag: $PAYLOAD_TAG"
echo "  SSHD:        $SSHD_SERVICE"
echo "================================================================="

# Tee all subsequent output to the build log as well as stdout.
# If a caller already redirects stdout (nohup ... > somefile), that file
# will also receive everything — but the canonical log is $BUILD_LOG.
exec > >(tee -a "$BUILD_LOG") 2>&1

# Verify host tools
for tool in sgdisk qemu-img qemu-nbd guestfish; do
    command -v "$tool" &>/dev/null || { echo "ERROR: $tool not found on host" >&2; exit 1; }
done

# ---------------------------------------------------------------------------
# STEP 1: Verify partition GUIDs on base QCOW2 (hard stop — never auto-fix)
# ---------------------------------------------------------------------------
echo ""
echo "--- Step 1: Verifying partition GUIDs ---"
RAW_TMP=$(mktemp "${OUTPUT_DIR}/rhel10-check-XXXXXX.raw")
qemu-img convert -f qcow2 -O raw "${BASE_QCOW2}" "${RAW_TMP}"
ROOT_GUID=$(sfdisk -d "${RAW_TMP}" 2>/dev/null | grep -i "type=4F68BCE3" || true)
EFI_GUID=$(sfdisk  -d "${RAW_TMP}" 2>/dev/null | grep -i "type=C12A7328" || true)
rm -f "${RAW_TMP}"
if [[ -z "${ROOT_GUID}" || -z "${EFI_GUID}" ]]; then
    echo "ERROR: Partition GUIDs wrong in base QCOW2 — this is a kickstart problem, not fixable here." >&2
    echo "  Root GUID (4F68BCE3) found: ${ROOT_GUID:-MISSING}" >&2
    echo "  EFI GUID  (C12A7328) found: ${EFI_GUID:-MISSING}" >&2
    exit 1
fi
echo "✓ EFI partition GUID correct (C12A7328...)"
echo "✓ Root partition GUID correct (4F68BCE3...)"

# ---------------------------------------------------------------------------
# STEP 2: Prepare coco-podvm-scripts with our IBM overlays
# ---------------------------------------------------------------------------
echo ""
echo "--- Step 2: Preparing coco-podvm-scripts ---"
if [[ ! -d "${COCO_SCRIPTS_DIR}" ]]; then
    git clone https://github.com/confidential-devhub/coco-podvm-scripts.git "${COCO_SCRIPTS_DIR}"
fi

# CRITICAL: Remove any pre-baked binary tarballs from the scripts directory before building
# the container. The Dockerfile's "ADD scripts /scripts" bakes everything present here.
# If podvm-binaries.tar.gz exists here, get-artifacts.sh inside the container will skip
# the PODVM_BINARY download — rendering PAYLOAD_TAG meaningless (see Lesson 21).
# README.md step 4: the container must be built clean, without pre-baked binaries.
for stale_tarball in \
    "${COCO_SCRIPTS_DIR}/scripts/coco/podvm/podvm-binaries.tar.gz" \
    "${COCO_SCRIPTS_DIR}/scripts/coco/podvm/pause-bundle.tar.gz" \
    "${COCO_SCRIPTS_DIR}/scripts/coco/podvm/uptycs-complete.tar.gz"; do
    if [[ -f "${stale_tarball}" ]]; then
        rm -f "${stale_tarball}"
        echo "  Removed stale tarball: $(basename ${stale_tarball})"
    fi
done
echo "✓ Binary tarballs clean — get-artifacts.sh will download from registry"

cp "${REPO_ROOT}/scripts/coco/podvm/podvm_maker.sh"      "${COCO_SCRIPTS_DIR}/scripts/coco/podvm/"

# B2 fix: inject PODVM_BINARY and PODVM_BINARY_DIGEST into the copied podvm_maker.sh BEFORE
# the Step 3 container build (ADD scripts /scripts bakes the file at that point).
# The digest is resolved here so the real value — not a placeholder — is baked into the
# container image. Step 4 still exports these vars for example_run.sh env consistency,
# but podvm_maker.sh running inside virt-customize uses only the baked-in values.
PODVM_BINARY_FOR_INJECT="registry.redhat.io/openshift-sandboxed-containers/osc-podvm-payload-rhel9:${PAYLOAD_TAG}"
echo "  Resolving payload digest for ${PODVM_BINARY_FOR_INJECT} (needed before container build)..."
sudo --preserve-env=HOME podman login registry.redhat.io \
    --username "${RH_USERNAME}" --password "${RH_PASSWORD}" 2>/dev/null
sudo podman pull "${PODVM_BINARY_FOR_INJECT}" 2>/dev/null | tail -1 || true
PODVM_BINARY_DIGEST_FOR_INJECT=$(sudo podman inspect \
    --format '{{index .RepoDigests 0}}' "${PODVM_BINARY_FOR_INJECT}" 2>/dev/null || echo "")
if [[ -z "${PODVM_BINARY_DIGEST_FOR_INJECT}" || \
      "${PODVM_BINARY_DIGEST_FOR_INJECT}" == "unknown" || \
      ! "${PODVM_BINARY_DIGEST_FOR_INJECT}" =~ ^registry\.redhat\.io.*@sha256: ]]; then
    echo "ERROR: Could not resolve a valid digest for ${PODVM_BINARY_FOR_INJECT}" >&2
    echo "       Got: '${PODVM_BINARY_DIGEST_FOR_INJECT}'" >&2
    echo "       Check registry login and that PAYLOAD_TAG=${PAYLOAD_TAG} exists." >&2
    exit 1
fi
echo "  ✓ Digest: ${PODVM_BINARY_DIGEST_FOR_INJECT}"

# Read the exact guest-components git commit from the kata-containers versions.yaml
# on the osc-release-v1.13 branch — this is the authoritative source for what was
# compiled into the payload image.
KATA_VERSIONS_YAML="${SCRIPT_DIR}/../../upstream-repos/kata-containers/versions.yaml"
GC_VERSION_FOR_INJECT="unknown"
if [[ -f "${KATA_VERSIONS_YAML}" ]]; then
    GC_SHA=$(python3 -c "
import re
in_gc = False
for line in open('${KATA_VERSIONS_YAML}'):
    stripped = line.strip()
    if 'coco-guest-components:' in stripped:
        in_gc = True
    elif in_gc and re.match(r'\s+version:\s+', line):
        print(stripped.split(':', 1)[1].strip().strip('\"'))
        break
    elif in_gc and re.match(r'^[a-z]', line):
        break
" 2>/dev/null || echo "")
    if [[ -n "${GC_SHA}" && "${GC_SHA}" != "unknown" ]]; then
        GC_VERSION_FOR_INJECT="${GC_SHA}"
        echo "  ✓ Guest components commit: ${GC_VERSION_FOR_INJECT}"
    else
        echo "  [WARN] Could not parse coco-guest-components version from versions.yaml — GC_VERSION will be 'unknown'"
    fi
else
    echo "  [WARN] versions.yaml not found at ${KATA_VERSIONS_YAML} — GC_VERSION will be 'unknown'"
fi

# Use python3 for safe injection (avoids sed delimiter conflicts in URLs/digests)
python3 - "${COCO_SCRIPTS_DIR}/scripts/coco/podvm/podvm_maker.sh" \
           "${PODVM_BINARY_FOR_INJECT}" \
           "${PODVM_BINARY_DIGEST_FOR_INJECT}" \
           "${GC_VERSION_FOR_INJECT}" <<'PYEOF'
import sys, re

script_path  = sys.argv[1]
podvm_binary  = sys.argv[2]
podvm_digest  = sys.argv[3]
gc_version   = sys.argv[4]

with open(script_path) as f:
    content = f.read()

# Remove any existing injected lines (idempotent re-runs)
content = re.sub(r'^# B2-injected.*\n', '', content, flags=re.MULTILINE)
content = re.sub(r'^PODVM_BINARY=.*\n',        '', content, flags=re.MULTILINE)
content = re.sub(r'^PODVM_BINARY_DIGEST=.*\n', '', content, flags=re.MULTILINE)
content = re.sub(r'^GC_VERSION=.*\n',          '', content, flags=re.MULTILINE)

# Insert after the shebang line
shebang_end = content.index('\n') + 1
inject = (
    f"# B2-injected by build-rhel10-overlay.sh Step 2 — do not edit manually\n"
    f"PODVM_BINARY={podvm_binary!r}\n"
    f"PODVM_BINARY_DIGEST={podvm_digest!r}\n"
    f"GC_VERSION={gc_version!r}\n"
)
content = content[:shebang_end] + inject + content[shebang_end:]

with open(script_path, 'w') as f:
    f.write(content)
PYEOF

# Post-check: verify injection landed in the file that will be baked into the container
# (the container image is what actually runs virt-customize — not a host-side copy).
if ! grep -q "PODVM_BINARY_DIGEST='${PODVM_BINARY_DIGEST_FOR_INJECT}'" \
        "${COCO_SCRIPTS_DIR}/scripts/coco/podvm/podvm_maker.sh" 2>/dev/null; then
    grep -n 'PODVM_BINARY' "${COCO_SCRIPTS_DIR}/scripts/coco/podvm/podvm_maker.sh" | head -5
    echo "ERROR: PODVM_BINARY_DIGEST injection into podvm_maker.sh failed" >&2
    exit 1
fi
echo "✓ Verified: PODVM_BINARY + PODVM_BINARY_DIGEST baked into podvm_maker.sh (will be in container image)"

cp "${REPO_ROOT}/scripts/coco/podvm/script-disk-mods.sh" "${COCO_SCRIPTS_DIR}/scripts/coco/podvm/"
# virt-customize --run gives scripts a clean env — bake DEBUG_BUILD value directly into the script
if [[ -n "${DEBUG_BUILD:-}" ]]; then
    sed -i "s/DEBUG_BUILD:-0}/DEBUG_BUILD:-${DEBUG_BUILD}}/" "${COCO_SCRIPTS_DIR}/scripts/coco/podvm/script-disk-mods.sh"
fi
# Uptycs EDR: stage everything patches/coco-components.sh needs into ARTIFACTS_FOLDER
# (scripts/coco/podvm/ → /scripts/coco/podvm/ in the container via ADD scripts /scripts).
# The tarball is the latest extracted payload (scripts/openshift extract-uptycs → edr/),
# committed to this repo. Re-staged fresh every build AFTER the stale-tarball cleanup above.
UPTYCS_TARBALL_SRC=$(readlink -f "${REPO_ROOT}/edr/uptycs-complete.tar.gz" 2>/dev/null || true)
if [[ -z "${UPTYCS_TARBALL_SRC}" || ! -s "${UPTYCS_TARBALL_SRC}" ]]; then
    echo "ERROR: ${REPO_ROOT}/edr/uptycs-complete.tar.gz missing — run 'scripts/openshift extract-uptycs' and commit it" >&2
    exit 1
fi
cp "${UPTYCS_TARBALL_SRC}"                               "${COCO_SCRIPTS_DIR}/scripts/coco/podvm/uptycs-complete.tar.gz"
cp "${REPO_ROOT}/scripts/coco/podvm/install-uptycs.sh"   "${COCO_SCRIPTS_DIR}/scripts/coco/podvm/"
cp "${REPO_ROOT}/scripts/coco/podvm/cis-harden.sh"      "${COCO_SCRIPTS_DIR}/scripts/coco/podvm/"
cp "${REPO_ROOT}/scripts/coco/podvm/provision-uptycs.sh" "${COCO_SCRIPTS_DIR}/scripts/coco/podvm/"
cp "${REPO_ROOT}/services/uptycs-osquery.service"        "${COCO_SCRIPTS_DIR}/scripts/coco/podvm/"
chmod 0755 "${COCO_SCRIPTS_DIR}/scripts/coco/podvm/install-uptycs.sh" \
           "${COCO_SCRIPTS_DIR}/scripts/coco/podvm/provision-uptycs.sh"
echo "✓ Uptycs staged: $(basename "${UPTYCS_TARBALL_SRC}")"
# get-artifacts.sh with pull retry
cp "${REPO_ROOT}/scripts/coco/podvm/get-artifacts.sh"    "${COCO_SCRIPTS_DIR}/scripts/coco/podvm/"
chmod 0755 "${COCO_SCRIPTS_DIR}/scripts/coco/podvm/get-artifacts.sh"
# Nessus /opt instance disk and agent services (idle unless INITDATA nessus=true)
cp "${REPO_ROOT}/scripts/coco/podvm/podvm-nessus-disk"         "${COCO_SCRIPTS_DIR}/scripts/coco/podvm/"
cp "${REPO_ROOT}/scripts/coco/podvm/podvm-nessus-disk.service" "${COCO_SCRIPTS_DIR}/scripts/coco/podvm/"
cp "${REPO_ROOT}/scripts/coco/podvm/podvm-nessus-agent"        "${COCO_SCRIPTS_DIR}/scripts/coco/podvm/"
cp "${REPO_ROOT}/scripts/coco/podvm/podvm-nessus-agent.service" "${COCO_SCRIPTS_DIR}/scripts/coco/podvm/"
chmod 0755 "${COCO_SCRIPTS_DIR}/scripts/coco/podvm/podvm-nessus-disk" \
           "${COCO_SCRIPTS_DIR}/scripts/coco/podvm/podvm-nessus-agent"
echo "✓ Nessus disk preparation and agent services staged"
# example_run.sh — adds -v /boot:/boot:ro and -v /dev:/dev (fixes supermin kernel lookup on Ubuntu)
cp "${REPO_ROOT}/scripts/coco/podvm/example_run.sh"      "${COCO_SCRIPTS_DIR}/"
# IBM patches to upstream coco-podvm-scripts files — tracked in repo, applied on top of
# the upstream clone every build. See UPSTREAM_DEVIATIONS.md entries
# 9, 10, 11 for rationale. Never edit the upstream clone directly on the build host.
PATCHES_DIR="${REPO_ROOT}/rhel10/scripts/patches"
cp "${PATCHES_DIR}/verity.sh"               "${COCO_SCRIPTS_DIR}/scripts/verity/verity.sh"
cp "${PATCHES_DIR}/coco-components.sh"      "${COCO_SCRIPTS_DIR}/scripts/coco/coco-components.sh"
# B1 fix: replace upstream create-verity-podvm.sh (EXIT trap always exits 0) with
# our patched version that preserves $? so the container exits non-zero on failure.
cp "${PATCHES_DIR}/create-verity-podvm.sh"  "${COCO_SCRIPTS_DIR}/scripts/create-verity-podvm.sh"
# Fix 2: replace upstream create-scratch.sh with our patched version.
# The script lives in the luks-scratch tarball tree — copy to the path that
# coco-components.sh:82 packages via build.sh:
#   scripts/coco/podvm/luks-scratch/usr/local/sbin/create-scratch.sh
# Copying to scripts/coco/podvm/create-scratch.sh has no effect.
cp "${PATCHES_DIR}/create-scratch.sh" \
   "${COCO_SCRIPTS_DIR}/scripts/coco/podvm/luks-scratch/usr/local/sbin/create-scratch.sh"
chmod 0755 "${COCO_SCRIPTS_DIR}/scripts/coco/podvm/luks-scratch/usr/local/sbin/create-scratch.sh"
echo "✓ IBM overlay scripts copied (including upstream patches)"

# ---------------------------------------------------------------------------
# STEP 3: Build coco-podvm container into ROOT's podman store
# ---------------------------------------------------------------------------
# CRITICAL: example_run.sh runs "sudo podman run" — it uses ROOT's podman store.
# This step must use "sudo podman build/rmi" so the image ends up where example_run.sh
# will find it. Building as gcoon (no sudo) produces an image in gcoon's store that
# sudo podman run never sees, causing fallback to whatever stale image root has cached.
# (See Lesson 21 in LESSONS_LEARNED_2026-10-02.md)
echo ""
echo "--- Step 3: Building coco-podvm container (root podman store) ---"
sudo podman rmi localhost/coco-podvm 2>/dev/null && echo "✓ Removed stale coco-podvm image from root store" || echo "  (no stale image to remove)"
cd "${COCO_SCRIPTS_DIR}"
# sudo-rs (this Ubuntu host) resets env by default; use --preserve-env to pass secrets.
sudo --preserve-env=ORG_ID,ACTIVATION_KEY podman build -t coco-podvm \
    --no-cache \
    --secret id=org_id,env=ORG_ID \
    --secret id=activation_key,env=ACTIVATION_KEY \
    -f Dockerfile .
echo "✓ Container built into root podman store"

# ---------------------------------------------------------------------------
# STEP 3b: Assert the container has fresh binaries (not baked-in April 3 stale)
# ---------------------------------------------------------------------------
# The Dockerfile's ADD scripts /scripts bakes whatever is in coco-podvm-scripts/scripts/
# at build time — including podvm-binaries.tar.gz if it is already present there.
# get-artifacts.sh inside the container skips the PODVM_BINARY download if the tarball
# already exists (Lesson 21). A stale tarball from a previous build = wrong CDH in QCOW2
# no matter what PAYLOAD_TAG says.
#
# Canonical documented procedure (coco-podvm-scripts/README.md step 4):
#   "sudo podman build my-coco-podvm ."
# We must build into root's store (sudo) and verify the result contains no stale tarball.
echo ""
echo "--- Step 3b: Verifying container has no pre-baked stale binaries ---"
TARBALL_PRESENT=$(sudo podman run --rm localhost/coco-podvm \
    ls /scripts/coco/podvm/podvm-binaries.tar.gz 2>/dev/null && echo "YES" || echo "NO")
if [[ "${TARBALL_PRESENT}" == "YES" ]]; then
    TARBALL_INFO=$(sudo podman run --rm localhost/coco-podvm \
        ls -lh /scripts/coco/podvm/podvm-binaries.tar.gz 2>/dev/null)
    echo "ERROR: Container has a pre-baked podvm-binaries.tar.gz: ${TARBALL_INFO}" >&2
    echo "       get-artifacts.sh will skip the PODVM_BINARY download and use these baked-in binaries." >&2
    echo "       This means PAYLOAD_TAG=${PAYLOAD_TAG} has no effect — old CDH ends up in the QCOW2." >&2
    echo "       Fix: rm ${COCO_SCRIPTS_DIR}/scripts/coco/podvm/podvm-binaries.tar.gz and re-run." >&2
    echo "       See Lesson 21 in LESSONS_LEARNED_2026-10-02.md." >&2
    exit 1
fi
echo "  ✓ No pre-baked tarball in container — get-artifacts.sh will download osc-podvm-payload-rhel9:${PAYLOAD_TAG}"

# ---------------------------------------------------------------------------
# STEP 4: Run CoCo + Uptycs overlay via example_run.sh
# ---------------------------------------------------------------------------
echo ""
echo "--- Step 4: Running CoCo + Uptycs overlay ---"
# Login to registry as root (sudo podman run pulls from root's auth config).
sudo --preserve-env=HOME podman login registry.redhat.io --username "${RH_USERNAME}" --password "${RH_PASSWORD}"

# Remove any stale output from a previous failed run in the same UTC hour
[[ -f "${OUTPUT_QCOW2}" ]] && chmod 644 "${OUTPUT_QCOW2}" && rm -f "${OUTPUT_QCOW2}"
cp "${BASE_QCOW2}" "${OUTPUT_QCOW2}"

export QCOW2="${OUTPUT_QCOW2}"
export PODVM_BINARY="registry.redhat.io/openshift-sandboxed-containers/osc-podvm-payload-rhel9:${PAYLOAD_TAG}"
# The pause bundle comes from the same payload image as the binaries: patches/coco-components.sh defaults
# PAUSE_BUNDLE to PODVM_BINARY. (The earlier "export PAUSE_BUNDLE" here never reached the build container,
# because example_run.sh does not forward it; Step 5b2 now proves what is in the image.)
export SSHD_SERVICE="${SSHD_SERVICE}"
export NVIDIA_DRIVER_VERSION=""
export DEBUG_BUILD="${DEBUG_BUILD:-}"
export BOOT_MODE="${BOOT_MODE}"
export HARDENED="${HARDENED:-}"
export APPLY_VERITY="${APPLY_VERITY:-true}"
# ACTIVATION_KEY must be exported for create-verity-podvm.sh's inner build.
export ACTIVATION_KEY ORG_ID

# Digest was already resolved and baked into podvm_maker.sh in Step 2 (before the container
# build). Export here for example_run.sh env consistency only — the container uses the baked value.
export PODVM_BINARY_DIGEST="${PODVM_BINARY_DIGEST_FOR_INJECT}"
echo "  PODVM_BINARY_DIGEST (already baked in Step 2): ${PODVM_BINARY_DIGEST}"
echo "  Pause bundle: from ${PODVM_BINARY} (same payload image as the binaries)"

cd "${COCO_SCRIPTS_DIR}"
bash example_run.sh "${OUTPUT_QCOW2}"
cd "${REPO_ROOT}"

echo "✓ Overlay complete: ${OUTPUT_QCOW2}"
qemu-img info "${OUTPUT_QCOW2}"

# ---------------------------------------------------------------------------
# STEP 5: Mandatory local verification — ALL checks must pass before upload
# ---------------------------------------------------------------------------
echo ""
echo "--- Step 5: Local QCOW2 verification (must pass before upload) ---"
VERIFY_SCRIPT="${REPO_ROOT}/scripts/verify-qcow2.sh"
if [[ ! -f "${VERIFY_SCRIPT}" ]]; then
    echo "ERROR: verify-qcow2.sh not found at ${VERIFY_SCRIPT}" >&2; exit 1
fi
VERIFY_EXTRA=()
if [[ -n "${HARDENED:-}" && "${HARDENED:-0}" != "0" ]]; then VERIFY_EXTRA+=(--require-sshd-masked); fi
VERIFY_LOG="$(mktemp "${TMPDIR:-/tmp}/verify-qcow2-XXXXXX.log")"
# pipefail (set above) makes a failing verify abort the build even through tee.
bash "${VERIFY_SCRIPT}" "${OUTPUT_QCOW2}" --boot-mode "${BOOT_MODE}" ${VERIFY_EXTRA[@]+"${VERIFY_EXTRA[@]}"} 2>&1 | tee "${VERIFY_LOG}"
# IBM MOD (2026-11-18): assert the QEMU boot gate [7] really ran and passed. rhel10-2026111814 passed every
# offline gate, then dropped to emergency mode in IBM Cloud (initramfs had no overlay.ko). A verify script that
# skipped, or an older verify-qcow2.sh without the gate, must fail the build here, not slip through.
if ! grep -q 'Image boots to a login prompt in QEMU' "${VERIFY_LOG}"; then
    echo "ERROR: verify-qcow2.sh did not report a passing QEMU boot gate ('Image boots to a login prompt in QEMU')." >&2
    echo "       The image was NOT booted. Do not upload. Log: ${VERIFY_LOG}" >&2
    exit 1
fi
echo "  ✓ Boot gate asserted: image reached a login prompt in QEMU"
rm -f "${VERIFY_LOG}"

# ---------------------------------------------------------------------------
# STEP 5b: Assert CDH binary version matches the expected payload
#
# Three checks:
#   1. mtime  — hard fail: rejects pre-July-24-2026 binaries (April 3 stale fingerprint)
#   2. sha256 — hard fail if PAYLOAD_TAG=1.13.1: exact match against known-good fingerprint
#   3. RCAR   — informational only: strings(1) returns the kbs_protocol CRATE version (0.1.x),
#              NOT the wire protocol version. Source-verified wire version for 1.13.1 = 0.4.0.
#              The sha256 check is the authoritative RCAR gate — if sha256 matches, RCAR=0.4.0.
#
# Known-good fingerprints for osc-podvm-payload-rhel9:1.13.1 (source-verified 2026-10-10):
#   Repo:        github.com/openshift/cloud-api-adaptor  commit 0e687e78
#   guest-components submodule: f28fa851 (openshift/confidential-containers-guest-components)
#   KBS_PROTOCOL_VERSION: kbs_protocol/src/client/mod.rs:54 = "0.4.0"
#   CDH sha256:  bbecd5c043a2b6b79474cb549e4c503d374ab270721ec4eb1fe817fdaf0d1c6f
#   CDH mtime:   2026-07-24 (epoch 1753315200)
#   RCAR wire:   0.4.0  (source-verified — DO NOT use strings, it returns crate ver 0.1.x)
#
# To derive fingerprints for a new PAYLOAD_TAG — read GitHub source, not the binary:
#   1. cd upstream-repos/cloud-api-adaptor && git checkout <tag>
#   2. git submodule status podvm-payload/guest-components   # get commit SHA
#   3. cd upstream-repos/confidential-containers-guest-components && git checkout <SHA>
#      grep KBS_PROTOCOL_VERSION attestation-agent/kbs_protocol/src/client/mod.rs
#   4. podman create --name p <payload-image>:<tag>
#      podman cp p:/podvm-binaries.tar.gz /tmp/pb.tar.gz && podman rm p
#      tar xzf /tmp/pb.tar.gz -C /tmp usr/local/bin/confidential-data-hub
#      sha256sum /tmp/usr/local/bin/confidential-data-hub
# ---------------------------------------------------------------------------
echo ""
echo "--- Step 5b: Verifying CDH binary identity in QCOW2 ---"

# Locate root partition by GUID — do not hardcode /dev/sda3: with the 2-partition
# base (sda1=EFI, sda2=root) the overlay adds verity as sda3, making root=sda2.
CDH_ROOT_PART=""
for _n in 1 2 3 4; do
    _t=$(guestfish --ro -a "${OUTPUT_QCOW2}" -- run : part-get-gpt-type /dev/sda ${_n} 2>/dev/null \
         | tr -d '\n' | tr '[:lower:]' '[:upper:]' || true)
    [[ "${_t}" == "4F68BCE3-E8CD-4DB1-96E7-FBCAF984B709" ]] && { CDH_ROOT_PART="/dev/sda${_n}"; break; }
done
if [[ -z "${CDH_ROOT_PART}" ]]; then
    echo "ERROR: Step 5b: could not find root partition by GUID 4F68BCE3 in ${OUTPUT_QCOW2}" >&2
    exit 1
fi
echo "  Root partition for CDH checks: ${CDH_ROOT_PART}"

# Extract CDH binary from QCOW2 for inspection
CDH_TMPDIR=$(mktemp -d "${OUTPUT_DIR}/cdh-check-XXXXXX")
guestfish --ro -a "${OUTPUT_QCOW2}" -- \
    run : mount "${CDH_ROOT_PART}" / : download /usr/local/bin/confidential-data-hub "${CDH_TMPDIR}/confidential-data-hub"
CDH_BIN="${CDH_TMPDIR}/confidential-data-hub"

if [[ ! -f "${CDH_BIN}" ]]; then
    echo "ERROR: could not extract CDH binary from QCOW2" >&2
    rm -rf "${CDH_TMPDIR}"; exit 1
fi

# Check 1: mtime via guestfish stat (April 3 stale = epoch ~1743703200)
CDH_MTIME=$(guestfish --ro -a "${OUTPUT_QCOW2}" -- run : mount "${CDH_ROOT_PART}" / : \
    stat /usr/local/bin/confidential-data-hub 2>/dev/null | awk '/^mtime:/{print $2}')
CDH_DATE=$(python3 -c "import datetime; print(datetime.datetime.utcfromtimestamp(${CDH_MTIME:-0}).strftime('%Y-%m-%d'))")
echo "  mtime:  ${CDH_DATE} (epoch ${CDH_MTIME})"
CDH_EPOCH_MIN=1753315200  # 2026-07-24 00:00:00 UTC
if [[ "${CDH_MTIME:-0}" -lt "${CDH_EPOCH_MIN}" ]]; then
    echo "ERROR: CDH binary is from ${CDH_DATE} — pre-dates 1.13.1 release." >&2
    echo "       April 3 binaries = stale container served from root's podman store." >&2
    echo "       See Lesson 21. Nuke root store container and rebuild." >&2
    rm -rf "${CDH_TMPDIR}"; exit 1
fi
echo "  ✓ mtime ${CDH_DATE} >= 2026-07-24"

# Check 2: sha256 exact match
# Check 2: sha256 — hard fail when PAYLOAD_TAG=1.13.1
# sha256 is the authoritative check: if it matches, we know exactly which source commit
# built this binary and therefore the wire RCAR protocol version (0.4.0 for 1.13.1).
# Source: upstream-repos/cloud-api-adaptor commit 0e687e78,
#         guest-components submodule f28fa851, kbs_protocol/src/client/mod.rs:54
CDH_SHA=$(sha256sum "${CDH_BIN}" | awk '{print $1}')
echo "  sha256: ${CDH_SHA}"
EXPECTED_CDH_SHA="bbecd5c043a2b6b79474cb549e4c503d374ab270721ec4eb1fe817fdaf0d1c6f"  # 1.13.1
if [[ "${PAYLOAD_TAG}" == "1.13.1" && "${CDH_SHA}" != "${EXPECTED_CDH_SHA}" ]]; then
    echo "ERROR: CDH sha256 mismatch for PAYLOAD_TAG=1.13.1." >&2
    echo "       Expected: ${EXPECTED_CDH_SHA}" >&2
    echo "       Got:      ${CDH_SHA}" >&2
    echo "       Wrong binary in QCOW2 — stale container or wrong payload pulled." >&2
    echo "       See Lesson 21. Update fingerprints in this script when changing PAYLOAD_TAG." >&2
    rm -rf "${CDH_TMPDIR}"; exit 1
elif [[ "${CDH_SHA}" == "${EXPECTED_CDH_SHA}" ]]; then
    echo "  ✓ sha256 matches 1.13.1 fingerprint — RCAR wire protocol = 0.4.0 (source-verified)"
else
    echo "  INFO: sha256 ${CDH_SHA} (PAYLOAD_TAG=${PAYLOAD_TAG}, fingerprint not recorded)" >&2
    echo "        Derive fingerprint from GitHub source — see comment above." >&2
fi

# Check 3: RCAR via strings — informational only
# strings(1) returns the kbs_protocol CRATE version (0.1.x), not the wire protocol version.
# The wire version for 1.13.1 is 0.4.0, verified directly from source (see above).
# This check is here only to catch gross mismatches if a completely different payload sneaks in.
CDH_RCAR_CRATE=$(strings "${CDH_BIN}" 2>/dev/null | grep -E "^0\.[0-9]+\.[0-9]+$" | sort -u | head -1)
echo "  INFO: kbs_protocol crate version (strings): ${CDH_RCAR_CRATE:-not found}"
echo "        (Wire RCAR protocol version is 0.4.0 for 1.13.1 — verified from source, not binary)"

rm -rf "${CDH_TMPDIR}"
echo "✓ CDH binary identity verified (mtime + sha256)"

# ---------------------------------------------------------------------------
# STEP 5b2: Assert the pause bundle in the QCOW2 is byte-identical to the payload image's own
# ---------------------------------------------------------------------------
echo ""
echo "--- Step 5b2: Verifying pause bundle comes from ${PODVM_BINARY_DIGEST_FOR_INJECT} ---"
bash "${REPO_ROOT}/rhel10/scripts/check-pause-bundle.sh" "${OUTPUT_QCOW2}" "${PODVM_BINARY_DIGEST_FOR_INJECT}" \
    || { echo "ERROR: Step 5b2: pause bundle in the image is not the payload's. Do not upload." >&2; exit 1; }

# ---------------------------------------------------------------------------
# STEP 5c: Verify SELinux labels on critical binaries via guestfish getxattr
#
# Inside virt-customize, restorecon queues the rule but does not immediately
# apply it to the inode — virt-customize's own relabelling pass does that at
# the very end. An in-guest ls -Z check during the build would see the old
# label. This host-side check reads the security.selinux xattr directly from
# the finished QCOW2, after all relabelling is complete.
#
# guestfish getxattr returns the raw xattr bytes as a hex dump; we check
# that the string "bin_t" appears in the decoded output.
# ---------------------------------------------------------------------------
echo ""
echo "--- Step 5c: SELinux label verification in QCOW2 ---"

verify_selinux_label() {
    local qcow2="$1"
    local guest_path="$2"
    local expected_type="$3"

    local raw
    raw=$(guestfish --ro -a "${qcow2}" -i getxattr "${guest_path}" security.selinux 2>/dev/null || true)
    if [[ -z "${raw}" ]]; then
        echo "ERROR: could not read security.selinux xattr for ${guest_path}" >&2
        echo "       guestfish getxattr returned empty — file missing or xattr not set" >&2
        return 1
    fi
    # guestfish prints xattr bytes as printable chars; context is e.g. "system_u:object_r:bin_t:s0"
    if ! echo "${raw}" | grep -q "${expected_type}"; then
        echo "ERROR: SELinux label wrong for ${guest_path}" >&2
        echo "       Expected type: ${expected_type}" >&2
        echo "       Actual xattr:  ${raw}" >&2
        return 1
    fi
    echo "  ✓ ${guest_path}: ${expected_type} confirmed (xattr: $(echo ${raw} | tr -d '\0'))"
}

verify_selinux_label "${OUTPUT_QCOW2}" /usr/sbin/ip              bin_t
verify_selinux_label "${OUTPUT_QCOW2}" /usr/local/bin/kata-agent bin_t
verify_selinux_label "${OUTPUT_QCOW2}" /usr/bin/osqueryd         bin_t
echo "✓ SELinux labels verified in QCOW2"

# ---------------------------------------------------------------------------
# STEP 5d: Assert create-scratch.sh in the image has the pbkdf2 optimisation.
# This catches the case where the wrong tree (RHEL 9 / ibm_cloud_rhel9/scripts/coco/podvm/luks-scratch/)
# was edited instead of rhel10/scripts/patches/create-scratch.sh.
# ---------------------------------------------------------------------------
echo ""
echo "--- Step 5d: Verifying create-scratch.sh optimisation is baked into image ---"
SCRATCH_CHECK_PART=""
for _n in 1 2 3 4; do
    _t=$(guestfish --ro -a "${OUTPUT_QCOW2}" -- run : part-get-gpt-type /dev/sda ${_n} 2>/dev/null \
         | tr -d '\n' | tr '[:lower:]' '[:upper:]' || true)
    [[ "${_t}" == "4F68BCE3-E8CD-4DB1-96E7-FBCAF984B709" ]] && { SCRATCH_CHECK_PART="/dev/sda${_n}"; break; }
done
if [[ -z "${SCRATCH_CHECK_PART}" ]]; then
    echo "WARNING: Step 5d: could not find root partition — skipping create-scratch.sh check" >&2
else
    SCRATCH_SH=$(guestfish --ro -a "${OUTPUT_QCOW2}" -m "${SCRATCH_CHECK_PART}" \
        -- cat /usr/local/sbin/create-scratch.sh 2>/dev/null || true)
    if [[ -z "${SCRATCH_SH}" ]]; then
        echo "ERROR: /usr/local/sbin/create-scratch.sh not found in image" >&2
        echo "       luks-config.tar.gz was not extracted by podvm_maker.sh" >&2
        exit 1
    fi
    if ! echo "${SCRATCH_SH}" | grep -q -- '--pbkdf pbkdf2'; then
        echo "ERROR: create-scratch.sh in image does NOT contain '--pbkdf pbkdf2'" >&2
        echo "       The wrong tree was likely edited (ibm_cloud_rhel9/scripts/coco/podvm/luks-scratch/" >&2
        echo "       instead of rhel10/scripts/patches/create-scratch.sh)." >&2
        echo "       See BUILD_ARCHITECTURE.md ⚠️ CRITICAL callout." >&2
        exit 1
    fi
    echo "  ✓ create-scratch.sh in image contains '--pbkdf pbkdf2' (fast KDF confirmed)"

    # Lessons 110 (retracted) / 111: drop-in must mount scratch on /run/kata-containers using a /proc/mounts guard
    # (NOT `mountpoint -q`: /run/kata-containers is always a bind mountpoint). Asserts below enforce this.
    KA_CONF=$(guestfish --ro -a "${OUTPUT_QCOW2}" -m "${SCRATCH_CHECK_PART}" \
        -- cat /etc/systemd/system/kata-agent.service.d/10-override.conf 2>/dev/null || true)
    if [[ -z "${KA_CONF}" ]]; then
        echo "ERROR: /etc/systemd/system/kata-agent.service.d/10-override.conf not found in image" >&2
        exit 1
    fi
    if ! echo "${KA_CONF}" | grep -q -- 'mount /dev/mapper/scratch /run/kata-containers'; then
        echo "ERROR: 10-override.conf does not mount scratch to /run/kata-containers:" >&2
        echo "${KA_CONF}" >&2
        exit 1
    fi
    if echo "${KA_CONF}" | grep -qE '(^|[[:space:]])/kata-containers\b'; then
        echo "ERROR: 10-override.conf contains stale /kata-containers reference:" >&2
        echo "${KA_CONF}" >&2
        exit 1
    fi
    # Lesson 111: the base image ships run-kata\x2dcontainers.mount (bind /kata-containers -> /run/kata-containers),
    # so /run/kata-containers is ALWAYS a mountpoint. A `mountpoint -q` guard therefore skips the scratch mount and
    # overlay upperdir lands on the root overlay ("not supported as upperdir"). Guard must test for scratch itself.
    if echo "${KA_CONF}" | grep -q 'mountpoint -q'; then
        echo "ERROR: 10-override.conf uses a 'mountpoint -q' guard (always true due to bind mount; Lesson 111):" >&2
        echo "${KA_CONF}" >&2
        exit 1
    fi
    if ! echo "${KA_CONF}" | grep -q '/proc/mounts'; then
        echo "ERROR: 10-override.conf guard does not check /proc/mounts for the scratch device (Lesson 111):" >&2
        echo "${KA_CONF}" >&2
        exit 1
    fi
    echo "  ✓ kata-agent 10-override.conf verified (/run/kata-containers mount target)"
fi
echo "✓ create-scratch.sh and kata-agent mount verified"

# ---------------------------------------------------------------------------
# STEP 5e: Assert Uptycs EDR was installed by install-uptycs.sh (virt-customize --run
# in patches/coco-components.sh). Checked host-side on the finished QCOW2.
# ---------------------------------------------------------------------------
echo ""
echo "--- Step 5e: Verifying Uptycs EDR install in image ---"
if [[ -z "${SCRATCH_CHECK_PART}" ]]; then
    echo "ERROR: Step 5e: root partition not found" >&2; exit 1
fi
UPTYCS_FAIL=0
while read -r kind path; do
    res=$(guestfish --ro -a "${OUTPUT_QCOW2}" -m "${SCRATCH_CHECK_PART}" -- "${kind}" "${path}" 2>/dev/null || echo false)
    if [[ "${res}" == "true" ]]; then
        echo "  ✓ ${kind} ${path}"
    else
        echo "  ✗ ${kind} ${path}" >&2; UPTYCS_FAIL=1
    fi
done <<'CHECKS'
is-file /usr/bin/osqueryd
is-file /usr/bin/uptycs-protect
is-file /usr/bin/uptycs-nft
is-file /usr/bin/bpf_progs.o
is-file /usr/bin/uptycs_audit_conf.sh
is-file /usr/share/osquery/certs/ca.crt
is-file /usr/local/bin/provision-uptycs.sh
is-file /etc/systemd/system/uptycs-osquery.service
is-symlink /etc/systemd/system/multi-user.target.wants/uptycs-osquery.service
is-symlink /etc/osquery
is-file /UPTYCS_INSTALL_SUCCESS
CHECKS
if [[ "${UPTYCS_FAIL}" -ne 0 ]]; then
    echo "ERROR: Uptycs EDR not correctly installed in ${OUTPUT_QCOW2}" >&2
    echo "       Inspect: guestfish --ro -a ${OUTPUT_QCOW2} -m ${SCRATCH_CHECK_PART} -- cat /var/log/uptycs-install.log" >&2
    exit 1
fi
echo "✓ Uptycs EDR installed and enabled"

# ---------------------------------------------------------------------------
# STEP 5e2: Assert Nessus /opt disk service is installed and enabled in image
# ---------------------------------------------------------------------------
echo ""
echo "--- Step 5e2: Verifying Nessus /opt disk service in image ---"
ND_FAIL=0
while read -r kind path; do
    res=$(guestfish --ro -a "${OUTPUT_QCOW2}" -m "${SCRATCH_CHECK_PART}" -- "${kind}" "${path}" 2>/dev/null || echo false)
    if [[ "${res}" == "true" ]]; then
        echo "  ✓ ${kind} ${path}"
    else
        echo "  ✗ ${kind} ${path}" >&2; ND_FAIL=1
    fi
done <<'CHECKS'
is-file /usr/local/bin/podvm-nessus-disk
is-file /etc/systemd/system/podvm-nessus-disk.service
is-symlink /etc/systemd/system/multi-user.target.wants/podvm-nessus-disk.service
is-file /usr/local/bin/podvm-nessus-agent
is-file /etc/systemd/system/podvm-nessus-agent.service
is-symlink /etc/systemd/system/multi-user.target.wants/podvm-nessus-agent.service
CHECKS
if [[ "${ND_FAIL}" -ne 0 ]]; then
    echo "ERROR: Nessus services (disk or agent) not correctly installed in ${OUTPUT_QCOW2}" >&2
    exit 1
fi
echo "✓ Nessus disk and agent services installed and enabled"

# ---------------------------------------------------------------------------
# STEP 5f: HARDENED=1 only — assert cis-harden.sh ran and fwupd is gone (host-side, on the QCOW2)
# ---------------------------------------------------------------------------
if [[ -n "${HARDENED:-}" && "${HARDENED:-0}" != "0" ]]; then
    echo ""
    echo "--- Step 5f: Verifying CIS hardening in image ---"
    HF=0
    for f in /etc/podvm-cis-hardened /etc/ssh/sshd_config.d/00-cis.conf /etc/sysctl.d/99-cis.conf /etc/modprobe.d/cis-sctp.conf /etc/cron.allow; do
        [[ "$(guestfish --ro -a "${OUTPUT_QCOW2}" -m "${SCRATCH_CHECK_PART}" -- is-file "$f" 2>/dev/null || echo false)" == "true" ]] && echo "  ✓ $f" || { echo "  ✗ $f" >&2; HF=1; }
    done
    [[ "$(guestfish --ro -a "${OUTPUT_QCOW2}" -m "${SCRATCH_CHECK_PART}" -- readlink /etc/systemd/system/fwupd-refresh.timer 2>/dev/null || echo none)" == "/dev/null" ]] && echo "  ✓ fwupd-refresh.timer masked" || { echo "  ✗ fwupd-refresh.timer not masked" >&2; HF=1; }
    BN=$(guestfish --ro -a "${OUTPUT_QCOW2}" -m "${SCRATCH_CHECK_PART}" -- cat /etc/issue.net 2>/dev/null || true)
    [[ "${BN}" == "Authorized users only. All activity may be monitored and reported." ]] && echo "  ✓ /etc/issue.net banner" || { echo "  ✗ /etc/issue.net banner wrong: ${BN}" >&2; HF=1; }
    [[ "${HF}" -eq 0 ]] || { echo "ERROR: CIS hardening not correctly applied to ${OUTPUT_QCOW2}" >&2; exit 1; }
    echo "✓ CIS hardening verified"
fi

echo ""
echo "✓ All verification checks passed. Ready to upload."
echo ""
echo "Next steps:"
echo "  Upload: COS_CRN='crn:v1:bluemix:public:cloud-object-storage:global:a/f76e4b9f3bad41c0b0238b5dd9702765:2d070509-7cea-4713-a3d3-2c8845a4e466::' bash ~/.local/share/libvirt/images/upload_hl_dev_cos_bucket.sh ${OUTPUT_QCOW2}"
echo "  Then:   ibmcloud is image-create podvm-candidate-${OUTPUT_PREFIX}-${DATE} --file cos://${COS_REGION}/${COS_BUCKET}/$(basename ${OUTPUT_QCOW2}) --os-name red-10-amd64"
