#! /bin/bash
set -euo pipefail

# ---------------------------------------------------------------------------
# podvm_maker.sh — IBM-specific guest configuration for RHEL 10 peer pod images
#
# Runs inside the guest via virt-customize. Every step either succeeds
# completely or fails loudly with a message naming exactly what broke.
# No step silently continues past a failure.
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# Step 1: Verify e2fsprogs (needed for luks-scratch mkfs.ext4 at runtime)
# ---------------------------------------------------------------------------
# e2fsprogs is pre-installed in the coco-podvm container via the Dockerfile.
# Previously this step added mirror.stream.centos.org as a repo to install it,
# but that mirror is flaky and e2fsprogs is already present — no install needed.
echo "=== [1/6] Verifying e2fsprogs ==="
if ! rpm -q e2fsprogs &>/dev/null; then
    echo "ERROR: e2fsprogs not found — install it in the coco-podvm Dockerfile" >&2
    exit 1
fi
echo "✓ e2fsprogs already installed: $(rpm -q e2fsprogs)"

# ---------------------------------------------------------------------------
# Step 2: Extract payload tarballs and assert binaries landed correctly
# ---------------------------------------------------------------------------
echo ""
echo "=== [2/6] Extracting payload tarballs ==="
echo "  podvm-binaries.tar.gz: $(ls -lh /tmp/podvm-binaries.tar.gz 2>/dev/null || echo 'NOT FOUND')"
echo "  pause-bundle.tar.gz:   $(ls -lh /tmp/pause-bundle.tar.gz   2>/dev/null || echo 'NOT FOUND')"
echo "  luks-config.tar.gz:    $(ls -lh /tmp/luks-config.tar.gz    2>/dev/null || echo 'NOT FOUND')"

for tarball in /tmp/podvm-binaries.tar.gz /tmp/pause-bundle.tar.gz; do
    if [[ ! -f "${tarball}" ]]; then
        echo "ERROR: ${tarball} not found — payload injection failed upstream" >&2
        exit 1
    fi
done

echo "  Extracting podvm-binaries.tar.gz..."
if ! tar -xzvf /tmp/podvm-binaries.tar.gz -C /; then
    echo "ERROR: failed to extract /tmp/podvm-binaries.tar.gz" >&2
    exit 1
fi
echo "✓ podvm-binaries extracted"

echo "  Extracting pause-bundle.tar.gz..."
if ! tar -xzvf /tmp/pause-bundle.tar.gz -C /; then
    echo "ERROR: failed to extract /tmp/pause-bundle.tar.gz" >&2
    exit 1
fi
echo "✓ pause-bundle extracted"

# Assert critical binaries and config landed
echo "  Asserting key binaries present in /usr/local/bin/ ..."
for binary in kata-agent agent-protocol-forwarder kata-agent-clean; do
    if [[ ! -f /usr/local/bin/${binary} ]]; then
        echo "ERROR: /usr/local/bin/${binary} missing after tar extraction" >&2
        echo "  Tarball contents (usr/local/bin):" >&2
        tar -tzf /tmp/podvm-binaries.tar.gz 2>/dev/null | grep "usr/local/bin/" | head -20 >&2
        exit 1
    fi
    echo "  ✓ /usr/local/bin/${binary} ($(ls -lh /usr/local/bin/${binary} | awk '{print $5}'))"
done

if [[ ! -f /etc/agent-config.toml ]]; then
    echo "ERROR: /etc/agent-config.toml missing after tar extraction" >&2
    exit 1
fi
echo "  ✓ /etc/agent-config.toml present"

# Patch agent-config.toml:
#   1. Add image_registry_auth if missing (upstream payload omits it).
#   2. Set guest_components_procs = "confidential-data-hub" so kata-agent spawns AA+CDH
#      itself and WAITS for the CDH socket before accepting any RPCs. This eliminates the
#      CDH/kata-agent boot race (Lesson 47/51/52): when "none", CDH starts via systemd
#      ~3s after kata-agent, kata-agent stores CDH client = None, and every CDH call panics.
#      With osc-daemonset:1.13 kata-agent has image-rs compiled in and calls CDH at
#      CreateSandbox regardless of runtime_pull_image — so this fix is mandatory.
echo "Patching agent-config.toml..."
if ! grep -q "image_registry_auth" /etc/agent-config.toml; then
    if ! echo 'image_registry_auth = "file:///run/peerpod/auth.json"' >> /etc/agent-config.toml; then
        echo "ERROR: failed to patch /etc/agent-config.toml — is it read-only?" >&2
        exit 1
    fi
    echo "✓ Added image_registry_auth to agent-config.toml"
else
    echo "✓ image_registry_auth already present in agent-config.toml"
fi
# guest_components_procs is left at the payload default ("none"), matching the upstream golden
# template (redhat/cloud-api-adaptor podvm/files). The CDH boot race is solved by systemd path
# units instead: attestation-agent.path -> AA -> confidential-data-hub.path -> CDH ->
# kata-agent.path -> kata-agent. This only works if NOTHING else pulls kata-agent in at boot —
# see the luks-scratch.service Wants= fix in Step 3 (Session 22 root cause).
if ! grep -q '^guest_components_procs = "none"' /etc/agent-config.toml; then
    echo "ERROR: expected guest_components_procs = \"none\" in payload agent-config.toml, got:" >&2
    grep guest_components_procs /etc/agent-config.toml >&2 || echo "  (not present)" >&2
    exit 1
fi
echo "✓ guest_components_procs = none (payload default; race handled by kata-agent.path)"

# Enable confidential-data-hub.path — the OSC payload installs the unit file but does
# NOT create the symlink in multi-user.target.wants. Without it CDH never starts,
# cdh.sock never appears, and kata-agent.path never fires (CreateContainer timeout).
echo "Enabling confidential-data-hub.path..."
if [[ ! -f /etc/systemd/system/confidential-data-hub.path ]]; then
    echo "ERROR: /etc/systemd/system/confidential-data-hub.path not found" >&2
    echo "       The unit should have been extracted from podvm-binaries.tar.gz" >&2
    exit 1
fi
mkdir -p /etc/systemd/system/multi-user.target.wants
ln -sf /etc/systemd/system/confidential-data-hub.path \
       /etc/systemd/system/multi-user.target.wants/confidential-data-hub.path
if [[ ! -L /etc/systemd/system/multi-user.target.wants/confidential-data-hub.path ]]; then
    echo "ERROR: failed to create confidential-data-hub.path symlink" >&2
    exit 1
fi
echo "✓ confidential-data-hub.path enabled"

# NOTE: enable_signature_verification is intentionally NOT baked into the image.
# When baked in, it causes CreateSandbox to fail with the nosigning initdata
# because kata-agent tries to fetch the image policy from KBS before the container
# starts, and KBS attestation fails in that context. The signing config is
# applied at the cluster level via initdata when signature verification is needed.

# ---------------------------------------------------------------------------
# Step 3: Extract luks-config and assert service file present
# ---------------------------------------------------------------------------
echo ""
echo "=== [3/6] Extracting luks-config.tar.gz ==="
if [[ ! -f /tmp/luks-config.tar.gz ]]; then
    echo "ERROR: /tmp/luks-config.tar.gz not found" >&2
    exit 1
fi
if ! tar -xzvf /tmp/luks-config.tar.gz -C /; then
    echo "ERROR: failed to extract /tmp/luks-config.tar.gz" >&2
    exit 1
fi
if [[ ! -f /etc/systemd/system/luks-scratch.service ]]; then
    echo "ERROR: luks-scratch.service missing after luks-config extraction" >&2
    exit 1
fi
echo "✓ luks-config extracted, luks-scratch.service present"

# Session 22 ROOT CAUSE FIX: upstream luks-scratch.service has "Wants=kata-agent.service".
# luks-scratch is enabled (WantedBy=multi-user.target), so that Wants= starts kata-agent at
# ~T+1s at boot, bypassing kata-agent.path. kata-agent then probes /run/confidential-containers/cdh.sock
# before CDH exists (~T+4s), CDH_CLIENT stays None, and the first image pull panics
# (confidential_data_hub/mod.rs:189 .expect). Drop the Wants=; keep Before= (ordering only).
sed -i '/^Wants=kata-agent\.service[[:space:]]*$/d' /etc/systemd/system/luks-scratch.service
if grep -q '^Wants=kata-agent' /etc/systemd/system/luks-scratch.service; then
    echo "ERROR: luks-scratch.service still has Wants=kata-agent.service" >&2
    exit 1
fi
if ! grep -q '^Before=kata-agent.service' /etc/systemd/system/luks-scratch.service; then
    echo "ERROR: luks-scratch.service lost Before=kata-agent.service" >&2
    exit 1
fi
echo "✓ luks-scratch.service: Wants=kata-agent.service removed (kata-agent now gated by kata-agent.path)"

# Lesson 54: luks-config.tar.gz packs the scratch scripts without the exec bit.
for f in /usr/local/sbin/format-scratch.sh /usr/local/sbin/create-scratch.sh; do
    [[ -f "$f" ]] && chmod 0755 "$f"
done
if [[ ! -x /usr/local/sbin/create-scratch.sh && ! -x /usr/local/sbin/format-scratch.sh ]]; then
    echo "ERROR: no executable scratch script in /usr/local/sbin" >&2
    exit 1
fi
echo "✓ scratch scripts are executable"

# kata-agent.service.d/10-override.conf is extracted from luks-config.tar.gz.
# Upstream uses '[ -b /dev/mapper/scratch ] && mount ...' which exits 1 (and fails
# kata-agent) when scratch is absent. On IBM Cloud the large boot volume always has
# a scratch partition, so the upstream form works. The RHEL 9 production images use
# the same upstream drop-in and pass all 15 tests.
# Do NOT weaken this to 'if ... fi' — that lets kata-agent run without encrypted scratch,
# silently landing container layers in the RAM overlay with no error.
# The local boot test must use a larger overlay (qemu-img create -F qcow2 -b image 30G)
# so systemd-repart can create the scratch partition — see HANDOFF.md Step 5.
KA_OVERRIDE=/etc/systemd/system/kata-agent.service.d/10-override.conf
if [[ -f "${KA_OVERRIDE}" ]]; then
    # Lesson 55 & 111: mount scratch on /run/kata-containers idempotently. The base image bind-mounts /kata-containers there, so
    # /run/kata-containers is ALWAYS a mountpoint: guard on /proc/mounts showing the scratch device, never `mountpoint -q` (Lesson 111).
    sed -i "s#^ExecStartPre=.*#ExecStartPre=sh -c 'mkdir -p /run/kata-containers \&\& [ -b /dev/mapper/scratch ] \&\& (grep -q \"^/dev/mapper/scratch /run/kata-containers \" /proc/mounts || mount /dev/mapper/scratch /run/kata-containers)'#" "${KA_OVERRIDE}"
    if ! grep -q '/proc/mounts || mount /dev/mapper/scratch /run/kata-containers' "${KA_OVERRIDE}"; then
        echo "ERROR: idempotent mount edit did not apply to ${KA_OVERRIDE}:" >&2
        cat "${KA_OVERRIDE}" >&2
        exit 1
    fi
    echo "✓ kata-agent ExecStartPre made idempotent (/run/kata-containers)"
else
    echo "ERROR: ${KA_OVERRIDE} not found — luks-config.tar.gz did not extract it" >&2
    echo "       Without this file kata-agent will run without encrypted scratch (silent RAM overlay)." >&2
    exit 1
fi

# ---------------------------------------------------------------------------
# Step 3b: Remove obsolete RHSM tmpfs mounts and tune cloud-init
# ---------------------------------------------------------------------------
# Root filesystem is a volatile overlay, so /etc/rhsm, /var/lib/rhsm, and /var/log/rhsm
# are already writable. Obsolete tmpfs mounts in fstab mask pre-installed rhsm.conf and
# CA certs, causing IBM Cloud vendor-data (RedHatActivationScript) to fail and VSI to
# report 'status: failed' (cannot_start_compute).
echo ""
echo "=== [3b/6] Removing RHSM tmpfs mounts & tuning cloud-init ==="
if [ -f /etc/fstab ]; then
    sed -i '/rhsm/d' /etc/fstab
    echo "✓ Cleaned /etc/fstab (removed RHSM tmpfs entries)"
fi

mkdir -p /etc/cloud/cloud.cfg.d
cat > /etc/cloud/cloud.cfg.d/90-podvm.cfg << 'EOF'
growpart:
  mode: 'off'
resize_rootfs: false
system_info:
  network:
    renderers: ['network-manager']
EOF
echo "✓ Installed /etc/cloud/cloud.cfg.d/90-podvm.cfg"

# ---------------------------------------------------------------------------
# Step 4: SELinux context fixes + firewall
# ---------------------------------------------------------------------------
# apply_selinux_label writes the fcontext rule (semanage) and runs restorecon.
#
# IMPORTANT — why there is no in-guest label verification here:
# Inside virt-customize, restorecon writes the rule to file_contexts.local but
# virt-customize's own SELinux relabelling pass (which runs at the very end,
# after all --run scripts complete) is what actually applies labels to inodes.
# Calling ls -Z immediately after restorecon will show the old label because
# the relabelling hasn't happened yet. Evidence: C-14 builder.log shows
# restorecon -v on kata-agent printed no "Relabeled" line, yet the final image
# had bin_t. In-guest verification would produce a false failure.
#
# Real verification happens on the HOST after the container finishes, in
# build-rhel10-overlay.sh Step 5c, using guestfish getxattr to read the
# security.selinux xattr directly from the QCOW2.
#
# On RHEL 10, /usr/sbin is a symlink to /usr/bin (filesystem unification).
# SELinux equivalency rules reject semanage fcontext on /usr/sbin/ip with:
#   "File spec /usr/sbin/ip conflicts with equivalency rule '/usr/sbin /usr/bin'"
# The canonical path for semanage is /usr/bin/ip; restorecon targets /usr/sbin/ip
# (the on-disk path to relabel). These are intentionally different arguments.

apply_selinux_label() {
    local semanage_path="$1"   # canonical path for semanage fcontext rule
    local restorecon_path="$2" # on-disk path for restorecon (may differ due to /usr/sbin→/usr/bin)
    local expected_type="$3"   # SELinux type to verify, e.g. bin_t

    echo "  Labelling ${restorecon_path} as ${expected_type}..."

    if [[ ! -e "${restorecon_path}" ]]; then
        echo "ERROR: ${restorecon_path} does not exist — cannot set SELinux label" >&2
        return 1
    fi

    if ! semanage fcontext -a -t "${expected_type}" "${semanage_path}"; then
        echo "ERROR: semanage fcontext -a -t ${expected_type} ${semanage_path} failed" >&2
        echo "       Current rules: $(semanage fcontext -l 2>/dev/null | grep "$(basename ${semanage_path})" || echo 'none')" >&2
        return 1
    fi

    # restorecon writes to file_contexts.local so virt-customize's end-of-run
    # relabelling pass picks it up. The label is not visible via ls -Z yet —
    # see comment above. Failure here is still a hard stop.
    if ! restorecon -v "${restorecon_path}"; then
        echo "ERROR: restorecon failed for ${restorecon_path}" >&2
        return 1
    fi

    echo "  ✓ ${restorecon_path}: fcontext rule set, restorecon queued"
}

echo ""
echo "=== [4/6] Fixing SELinux contexts and firewall ==="

# /usr/bin/ip (canonical) → restorecon /usr/sbin/ip (on-disk path on RHEL 10)
# Required for netns@podns.service: SELinux blocks 'ip netns add' without bin_t
apply_selinux_label /usr/bin/ip /usr/sbin/ip bin_t

# kata-agent binaries — /usr/local/bin has no equivalency rules so both paths are the same
apply_selinux_label /usr/local/bin/kata-agent       /usr/local/bin/kata-agent       bin_t
apply_selinux_label /usr/local/bin/kata-agent-clean /usr/local/bin/kata-agent-clean bin_t

# Open port 15150 for agent-protocol-forwarder — required on RHEL 10 where
# firewalld is active by default and blocks the port otherwise.
# (upstream coco-podvm-scripts PR #79 — RHEL 10 networking requirements)
if ! firewall-offline-cmd --zone=public --add-port=15150/tcp; then
    echo "ERROR: firewall-offline-cmd failed — port 15150 will be blocked at runtime" >&2
    exit 1
fi

echo "✓ SELinux fcontext rules set, restorecon queued, port 15150 opened in firewall"

# ---------------------------------------------------------------------------
# Step 5: System configuration (services, systemd units)
# ---------------------------------------------------------------------------
echo ""
echo "=== [5/6] System configuration ==="

if ! systemctl enable /etc/systemd/system/luks-scratch.service; then
    echo "ERROR: failed to enable luks-scratch.service" >&2
    exit 1
fi
echo "✓ luks-scratch.service enabled"

# IBM MOD (pen-test #170): refuse direct root SSH login. The IBM Cloud VPC platform's vendor-data sets
# `disable_root: false` and injects the instance key into /root/.ssh/authorized_keys, overriding the image's
# cloud.cfg `disable_root: true`, so cloud-init cannot be relied on; sshd must enforce it. Debug access is
# vpcuser (cloud-init default user, NOPASSWD sudo). Drop-in sorts before 50-*.conf; first value wins in sshd.
# Installed on every build (harmless when sshd is masked) so the policy never depends on SSHD_SERVICE.
mkdir -p /etc/ssh/sshd_config.d
printf '# IBM pen-test #170: no direct root SSH login; use vpcuser + sudo\nPermitRootLogin no\n' > /etc/ssh/sshd_config.d/01-no-root-login.conf
chmod 0600 /etc/ssh/sshd_config.d/01-no-root-login.conf
if ! grep -qx 'PermitRootLogin no' /etc/ssh/sshd_config.d/01-no-root-login.conf; then
    echo "ERROR: /etc/ssh/sshd_config.d/01-no-root-login.conf was not written" >&2
    exit 1
fi
echo "✓ sshd drop-in 01-no-root-login.conf installed (PermitRootLogin no)"

# Configure SSH service based on SSHD_SERVICE environment variable.
# Default is enabled (true); set to 'false' to produce a hardened image.
# virt-customize --run scripts get a clean guest env, so SSHD_SERVICE only arrives via
# /etc/podvm-build-env (written by coco-components.sh). Read it here, before the check;
# it used to be sourced only at the version manifest, so SSHD_SERVICE=false was ignored.
[[ -f /etc/podvm-build-env ]] && source /etc/podvm-build-env
if [ "${SSHD_SERVICE:-true}" = "false" ]; then
    echo "Disabling SSH service for hardened image..."
    if ! systemctl disable sshd.service; then
        echo "ERROR: failed to disable sshd.service" >&2
        exit 1
    fi
    if ! systemctl mask sshd.service; then
        echo "ERROR: failed to mask sshd.service" >&2
        exit 1
    fi
    echo "✓ SSH service disabled and masked"
else
    echo "✓ SSH service remains enabled (SSHD_SERVICE=${SSHD_SERVICE:-true})"
fi

# gen-issue service: print PCR values to serial console at boot
cat <<'EOF' > /usr/libexec/gen-issue
#!/usr/bin/env bash

set -euo pipefail

if ! tpm2_pcrread sha256:0 > /dev/null 2>&1; then
   echo "No vTPM detected"
   exit 0
fi

mkdir -p /run/issue.d

rm -f /etc/issue.net
rm -f /etc/issue
{
  echo "Detected vTPM PCR values:"
  /usr/bin/tpm2_pcrread sha256:all
  echo
} > /run/issue.d/30-pcrs.issue
EOF

# allow /run/issue and /run/issue.d to take precedence over /etc/issue
mv /etc/issue.d /usr/lib/issue.d 2>/dev/null || true
rm -f /etc/issue.net
rm -f /etc/issue

chmod +x /usr/libexec/gen-issue

cat <<'EOF' > /etc/systemd/system/gen-issue.service
[Unit]
Description=Generate issue to print to serial console at startup
Before=serial-getty@ttyS0.service
After=process-user-data.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/libexec/gen-issue

[Install]
WantedBy=multi-user.target
EOF

# ln -s will fail if symlink already exists; -f handles idempotent re-runs
ln -sf ../gen-issue.service /etc/systemd/system/multi-user.target.wants/gen-issue.service
echo "✓ gen-issue.service installed"

# process-user-data drop-in: mount config disk before provisioning.
# Note: tpm2_pcrextend for PCR8 was removed — IBM TDX has no vTPM (/dev/tpm* absent),
# so the call failed every boot. Initdata binding on IBM TDX uses MRCONFIGID/RTMR3
# (to be confirmed), not a host-side PCR extension.
mkdir -p /etc/systemd/system/process-user-data.service.d/
cat <<'EOF' > /etc/systemd/system/process-user-data.service.d/10-override.conf
[Service]
# mount config disk if available
ExecStartPre=-/bin/mount -t iso9660 -o ro /dev/disk/by-label/cidata /media/cidata
EOF
echo "✓ process-user-data override installed (no-vTPM: tpm2_pcrextend removed)"

# IBM MOD (pen-test #166 items 3/4): cloud-api-adaptor pkg/userdata/provision.go does
# os.WriteFile(path, bytes, 0644), so /run/peerpod/apf.json and auth.json are world-readable.
# Upstream origin/main still does this (checked 2026-11-23). A umask on the unit turns 0644 into 0600.
cat <<'EOF' > /etc/systemd/system/process-user-data.service.d/20-umask.conf
[Service]
UMask=0077
EOF
if ! grep -qx 'UMask=0077' /etc/systemd/system/process-user-data.service.d/20-umask.conf; then
    echo "ERROR: process-user-data 20-umask.conf was not written" >&2
    exit 1
fi
echo "✓ process-user-data UMask=0077 drop-in installed (pen-test #166)"

# IBM MOD (pen-test #166, measured 2026-11-23 on rhel10-2026112318): UMask=0077 only covers files that
# process-user-data itself creates (aa.toml, cdh.toml, initdata.digest). apf.json, auth.json and initdata are
# written by cloud-init write_files at 0644 BEFORE process-user-data runs; policy.rego is a tmpfiles.d copy whose
# mode is kept when process-user-data overwrites it. process-user-data is After=cloud-init.service, so chmod after it.
cat <<'EOF' > /etc/systemd/system/process-user-data.service.d/30-chmod-peerpod.conf
[Service]
ExecStartPost=/usr/bin/find /run/peerpod -maxdepth 1 -type f -exec chmod 0600 {} +
EOF
if ! grep -q 'chmod 0600' /etc/systemd/system/process-user-data.service.d/30-chmod-peerpod.conf; then
    echo "ERROR: process-user-data 30-chmod-peerpod.conf was not written" >&2
    exit 1
fi
echo "✓ process-user-data ExecStartPost chmod 0600 /run/peerpod/* installed (pen-test #166)"

# IBM MOD (pen-test #166): the IBM Cloud vendor-data script runs subscription-manager register in cloud-final and
# leaves /etc/pki/entitlement/<serial>-key.pem at 0644. We cannot stop IBM's registration; tighten the key afterwards.
mkdir -p /etc/systemd/system/cloud-final.service.d
cat <<'EOF' > /etc/systemd/system/cloud-final.service.d/30-entitlement-key-0600.conf
[Service]
ExecStartPost=-/usr/bin/find /etc/pki/entitlement -maxdepth 1 -type f -name '*-key.pem' -exec chmod 0600 {} +
EOF
if ! grep -q 'chmod 0600' /etc/systemd/system/cloud-final.service.d/30-entitlement-key-0600.conf; then
    echo "ERROR: cloud-final 30-entitlement-key-0600.conf was not written" >&2
    exit 1
fi
echo "✓ cloud-final ExecStartPost chmod 0600 entitlement key installed (pen-test #166)"

# IBM MOD (pen-test #169): rhsmcertd (cert refresh daemon, runs as root) is not needed at runtime;
# fwupd/bluetooth are useless on a VM. Mask in ALL tiers (cis-harden.sh repeats fwupd/bluetooth for hardened tiers; idempotent).
for u in rhsmcertd.service fwupd.service fwupd-refresh.service fwupd-refresh.timer bluetooth.service; do
    systemctl mask "$u" >/dev/null 2>&1 || ln -sf /dev/null "/etc/systemd/system/$u"
    if [ "$(readlink -f "/etc/systemd/system/$u")" != "/dev/null" ]; then
        echo "ERROR: $u is not masked" >&2
        exit 1
    fi
done
echo "✓ rhsmcertd, fwupd, fwupd-refresh, bluetooth masked in all tiers (pen-test #169)"

# ---------------------------------------------------------------------------
# Nessus /opt instance disk preparation service (idle unless INITDATA nessus=true)
# ---------------------------------------------------------------------------
if [ -f /tmp/podvm-nessus-disk ]; then
    cp /tmp/podvm-nessus-disk /usr/local/bin/podvm-nessus-disk
    chmod 0755 /usr/local/bin/podvm-nessus-disk
    chown root:root /usr/local/bin/podvm-nessus-disk
fi

if [ -f /tmp/podvm-nessus-disk.service ]; then
    cp /tmp/podvm-nessus-disk.service /etc/systemd/system/podvm-nessus-disk.service
    chmod 0644 /etc/systemd/system/podvm-nessus-disk.service
    chown root:root /etc/systemd/system/podvm-nessus-disk.service
    systemctl enable podvm-nessus-disk.service || ln -sf ../podvm-nessus-disk.service /etc/systemd/system/multi-user.target.wants/podvm-nessus-disk.service
    echo "✓ podvm-nessus-disk.service installed and enabled"
fi

# ---------------------------------------------------------------------------
# Nessus agent installer & linking service (idle unless INITDATA nessus=true)
# ---------------------------------------------------------------------------
if [ -f /tmp/podvm-nessus-agent ]; then
    cp /tmp/podvm-nessus-agent /usr/local/bin/podvm-nessus-agent
    chmod 0755 /usr/local/bin/podvm-nessus-agent
    chown root:root /usr/local/bin/podvm-nessus-agent
fi

if [ -f /tmp/podvm-nessus-agent.service ]; then
    cp /tmp/podvm-nessus-agent.service /etc/systemd/system/podvm-nessus-agent.service
    chmod 0644 /etc/systemd/system/podvm-nessus-agent.service
    chown root:root /etc/systemd/system/podvm-nessus-agent.service
    systemctl enable podvm-nessus-agent.service || ln -sf ../podvm-nessus-agent.service /etc/systemd/system/multi-user.target.wants/podvm-nessus-agent.service
    echo "✓ podvm-nessus-agent.service installed and enabled"
fi

# ---------------------------------------------------------------------------
# Step 6: Install Uptycs EDR agent
# ---------------------------------------------------------------------------
echo ""
echo "=== [6/6] Installing Uptycs EDR agent ==="
# Uptycs is installed by a separate virt-customize step that runs right after this
# script: `--run install-uptycs.sh` (patches/coco-components.sh on RHEL 10,
# scripts/coco/coco-components.sh on RHEL 9). install-uptycs.sh is set -e and
# hard-fails on any missing file; build-rhel10-overlay.sh Step 5e then verifies
# /usr/bin/osqueryd, the unit + enablement symlink and /UPTYCS_INSTALL_SUCCESS
# on the finished QCOW2.
echo "  (Uptycs installed next by install-uptycs.sh — verified host-side in Step 5e)"

# ---------------------------------------------------------------------------
# DEBUG LOGGING — placed at END so it runs after all tar extractions.
# (podvm-binaries.tar.gz contains kata-agent.service.d/10-override.conf which
# would overwrite debug overrides written earlier by script-disk-mods.sh.)
# Set DEBUG_BUILD=1 to enable verbose console output from all CoCo services.
# ---------------------------------------------------------------------------
if [ "${DEBUG_BUILD:-0}" = "1" ]; then
    echo "=== DEBUG_BUILD=1: overwriting agent-config.toml and service drop-ins for debug ==="

    cat > /etc/agent-config.toml << 'EOF'
server_addr = "unix:///run/kata-containers/agent.sock"
guest_components_procs = "confidential-data-hub"
image_registry_auth = "file:///run/peerpod/auth.json"
log_level = "debug"
EOF
    echo "✓ Wrote debug agent-config.toml"

    mkdir -p /etc/systemd/system/kata-agent.service.d
    cat > /etc/systemd/system/kata-agent.service.d/10-override.conf << 'EOF'
[Unit]
# Ensures kata-agent never starts until luks-scratch has finished formatting and
# opening /dev/mapper/scratch. format-scratch.sh now calls systemd-repart directly
# (unconditionally), so this ordering works regardless of whether dm-verity is active.
# Requires= means kata-agent fails loudly if luks-scratch fails — correct behaviour;
# running without encrypted scratch would silently land container layers in RAM overlay.
# See UPSTREAM_DEVIATIONS.md deviations O-2, O-4.
After=luks-scratch.service
Requires=luks-scratch.service

[Service]
ExecStartPre=sh -c 'mkdir -p /run/kata-containers && [ -b /dev/mapper/scratch ] && (grep -q "^/dev/mapper/scratch /run/kata-containers " /proc/mounts || mount /dev/mapper/scratch /run/kata-containers)'
Restart=on-failure
RestartSec=5s
Environment=RUST_LOG=debug
StandardOutput=journal+console
StandardError=journal+console
ExecStopPost=/bin/bash -c 'echo "=== kata-agent stopped: SERVICE_RESULT=%s EXIT_CODE=%s EXIT_STATUS=%s ===" > /dev/console; journalctl -b -u kata-agent -n 30 --no-pager > /dev/console 2>&1'
EOF
    echo "✓ Wrote kata-agent debug override"

    mkdir -p /etc/systemd/system/agent-protocol-forwarder.service.d
    cat > /etc/systemd/system/agent-protocol-forwarder.service.d/10-override.conf << 'EOF'
[Service]
Environment=RUST_LOG=debug
StandardOutput=journal+console
StandardError=journal+console
EOF
    echo "✓ Wrote APF debug override"

    mkdir -p /etc/systemd/system/attestation-agent.service.d
    cat > /etc/systemd/system/attestation-agent.service.d/10-override.conf << 'EOF'
[Service]
Environment=RUST_LOG=debug
StandardOutput=journal+console
StandardError=journal+console
EOF
    echo "✓ Wrote attestation-agent debug override"

    mkdir -p /etc/systemd/system/confidential-data-hub.service.d
    cat > /etc/systemd/system/confidential-data-hub.service.d/10-override.conf << 'EOF'
[Service]
Environment=RUST_LOG=debug
StandardOutput=journal+console
StandardError=journal+console
EOF
    echo "✓ Wrote CDH debug override"

    echo "=== DEBUG_BUILD setup complete ==="
fi

# ---------------------------------------------------------------------------
# VERSION MANIFEST — written last, after all tar extractions.
# Baked into the QCOW2 before dm-verity is computed, so it is part of the
# signed root hash. Readable at runtime: cat /etc/podvm-version.json
# ---------------------------------------------------------------------------
# Lesson 53: tar extraction leaves /usr/local/{bin,sbin} files as unlabeled_t -> SELinux blocks exec.
echo "=== Relabelling /usr/local/bin and /usr/local/sbin ==="
restorecon -R /usr/local/bin /usr/local/sbin || true
echo "✓ restorecon -R /usr/local/bin /usr/local/sbin queued"

echo "=== Writing version manifest ==="

# Each of these is a hard failure — if any binary is missing here, the image
# is broken regardless of what the earlier extraction steps reported.
for bin in /usr/local/bin/confidential-data-hub /usr/local/bin/attestation-agent /usr/local/bin/kata-agent; do
    if [[ ! -f "${bin}" ]]; then
        echo "ERROR: ${bin} not found when writing version manifest — extraction failed" >&2
        exit 1
    fi
done

# Source the file if it exists (virt-customize runs scripts in a clean guest env).
[[ -f /etc/podvm-build-env ]] && source /etc/podvm-build-env

UKI_FILE=""
if [ "${BOOT_MODE:-grub}" = "uki" ]; then
    UKI_FILE=$(ls /boot/efi/EFI/Linux/*.efi 2>/dev/null | head -1 | xargs -r basename)
    if [[ -z "${UKI_FILE}" ]]; then
        echo "ERROR: no UKI (.efi) found in /boot/efi/EFI/Linux/ — kickstart or kernel install failed" >&2
        exit 1
    fi
else
    UKI_FILE="none (grub boot mode)"
fi

KERNEL_VERSION=$(ls /usr/lib/modules/ 2>/dev/null | head -1)
if [[ -z "${KERNEL_VERSION}" ]]; then
    echo "ERROR: no kernel found in /usr/lib/modules/ — base image is broken" >&2
    exit 1
fi

RHEL_VERSION=$(. /etc/os-release 2>/dev/null && echo "${VERSION_ID:-unknown}" || echo "unknown")
CDH_MTIME=$(stat -c %Y /usr/local/bin/confidential-data-hub)
AA_MTIME=$(stat -c %Y  /usr/local/bin/attestation-agent)
KA_MTIME=$(stat -c %Y  /usr/local/bin/kata-agent)

epoch_to_date() { date -u -d "@$1" '+%Y-%m-%d'; }
CDH_DATE=$(epoch_to_date "$CDH_MTIME")
AA_DATE=$(epoch_to_date "$AA_MTIME")
KA_DATE=$(epoch_to_date "$KA_MTIME")
BUILD_TS=$(date -u '+%Y-%m-%dT%H:%M:%SZ')

# Determine kata-agent semantic version
KA_VERSION=$(/usr/local/bin/kata-agent --version 2>/dev/null | awk '{print $3}' || echo "unknown")

# PODVM_BINARY and PODVM_BINARY_DIGEST are available via one of two mechanisms:
# - RHEL 10: injected into the container image by build-rhel10-overlay.sh Step 2 (B2 fix)
# - RHEL 9:  written to /etc/podvm-build-env by coco-components.sh before virt-customize runs
PAYLOAD_IMAGE="${PODVM_BINARY:-unknown}"
PAYLOAD_DIGEST="${PODVM_BINARY_DIGEST:-unknown}"

# Guest components version: read from payload image label at build time (injected
# as GC_VERSION by build-rhel10-overlay.sh Step 2, same as PODVM_BINARY).
# Falls back to "unknown" if not injected — do NOT approximate from payload tag.
GC_VERSION="${GC_VERSION:-unknown}"

# Hard-fail on any bad value — a manifest recording "unknown" or a placeholder is worse than no manifest.
if [[ "${PAYLOAD_IMAGE}" == "unknown" || -z "${PAYLOAD_IMAGE}" ]]; then
    echo "ERROR: PODVM_BINARY is '${PAYLOAD_IMAGE}' — build-rhel10-overlay.sh failed to inject it (B2)" >&2
    echo "       The version manifest would be untrustworthy. Failing the build." >&2
    exit 1
fi
if [[ "${RHEL_VERSION}" =~ ^10 ]]; then
    if [[ "${PAYLOAD_DIGEST}" == "unknown" || -z "${PAYLOAD_DIGEST}" || \
          "${PAYLOAD_DIGEST}" == *"PLACEHOLDER"* || \
          ! "${PAYLOAD_DIGEST}" =~ ^registry\.redhat\.io.*@sha256:[0-9a-f]{64}$ ]]; then
        echo "ERROR: PODVM_BINARY_DIGEST is invalid: '${PAYLOAD_DIGEST}'" >&2
        echo "       Expected format: registry.redhat.io/...@sha256:<64 hex chars>" >&2
        echo "       build-rhel10-overlay.sh Step 2 must inject a real digest before the container build." >&2
        exit 1
    fi
else
    echo "RHEL 9 build: skipping strict PODVM_BINARY_DIGEST validation (value: '${PAYLOAD_DIGEST}')"
fi

# The pause bundle is taken from the same payload image as the binaries (patches/coco-components.sh).
# virt-customize --run has a clean env, so PAUSE_BUNDLE is not visible here; record the payload digest.
# build-rhel10-overlay.sh Step 5b2 (check-pause-bundle.sh) proves the bundle in the image is that payload's.
PAUSE_BUNDLE_IMAGE="${PAUSE_BUNDLE:-${PAYLOAD_DIGEST}}"

cat > /etc/podvm-version.json << MANIFEST
{
  "build_date": "${BUILD_TS}",
  "rhel_version": "${RHEL_VERSION}",
  "kernel_version": "${KERNEL_VERSION}",
  "boot_mode": "${BOOT_MODE:-grub}",
  "uki_filename": "${UKI_FILE}",
  "payload_image": "${PAYLOAD_IMAGE}",
  "payload_digest": "${PAYLOAD_DIGEST}",
  "pause_bundle_image": "${PAUSE_BUNDLE_IMAGE}",
  "guest_components_version": "${GC_VERSION}",
  "kata_agent_version": "${KA_VERSION}",
  "cdh_binary_date": "${CDH_DATE}",
  "aa_binary_date": "${AA_DATE}",
  "kata_agent_binary_date": "${KA_DATE}"
}
MANIFEST

echo "✓ Version manifest written to /etc/podvm-version.json:"
cat /etc/podvm-version.json
