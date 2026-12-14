# RHEL 10 Peer Pod Image — Upstream Deviation Audit

Upstream reference: `https://github.com/confidential-devhub/coco-podvm-scripts`
Local clone: `coco-podvm-scripts/` (workspace) and `~/gits/coco-podvm-scripts/` (build host)
Last audited against upstream: 2026-10-13 (this file is the audit)
**Exception: section O (`luks-scratch`) has a wrong baseline** (cites CAA, true parent is RH `coco-podvm-scripts`). Not re-audited as of 2026-11-16. See DES1 in "Deviation Exit Strategy" at the bottom of this file.

**Rule**: Every entry here must reflect a real, current difference between our copy and
upstream. If upstream already does the same thing, it must NOT be listed here. If upstream
fixes something we worked around, REMOVE the entry. The ip-path bug (previously called
deviation #16) is not here because it was a bug we fixed to match upstream — not a deviation.

IBM modifications to upstream files live in:
- `rhel10/scripts/patches/` — `verity.sh`, `coco-components.sh`
- `ibm_cloud_rhel9/scripts/coco/podvm/` — `podvm_maker.sh`, `example_run.sh`, `script-disk-mods.sh`

`build-rhel10-overlay.sh` Step 2 copies these over the upstream clone on every build.

---

## Files audited

| File | Upstream path | Our path | Audited |
|------|--------------|----------|---------|
| `example_run.sh` | `coco-podvm-scripts/example_run.sh` | `ibm_cloud_rhel9/scripts/coco/podvm/example_run.sh` | ✅ 2026-10-07 |
| `coco-components.sh` | `coco-podvm-scripts/scripts/coco/coco-components.sh` | `rhel10/scripts/patches/coco-components.sh` | ✅ 2026-10-07 |
| `podvm_maker.sh` | `coco-podvm-scripts/scripts/coco/podvm/podvm_maker.sh` | `ibm_cloud_rhel9/scripts/coco/podvm/podvm_maker.sh` | ✅ 2026-10-07 |
| `script-disk-mods.sh` | `coco-podvm-scripts/scripts/coco/podvm/script-disk-mods.sh` | `ibm_cloud_rhel9/scripts/coco/podvm/script-disk-mods.sh` | ✅ 2026-10-07 |
| `verity.sh` | `coco-podvm-scripts/scripts/verity/verity.sh` | `rhel10/scripts/patches/verity.sh` | ✅ 2026-10-07 |
| `get-artifacts.sh` | `coco-podvm-scripts/scripts/coco/podvm/get-artifacts.sh` | `ibm_cloud_rhel9/scripts/coco/podvm/get-artifacts.sh` | ✅ 2026-10-07 — **identical** |

---

## Summary table

| # | File | Our change | Why | Risk if removed |
|---|------|-----------|-----|----------------|
| A | `example_run.sh` | `sudo --preserve-env` instead of `sudo -E` | Ubuntu sudo-rs strips env with `-E` | Build silently uses wrong env |
| B | `example_run.sh` | `-v /boot:/boot:ro`, `-v /dev:/dev` added | supermin needs host kernel; nbd nodes need live /dev | supermin fails on Ubuntu |
| C | `example_run.sh` | `set -euo pipefail` + exit-code check on podman run | Without it, container failure exits 0 and broken QCOW2 proceeds to verity | Broken image silently passes |
| D | `example_run.sh` | Registry auth bind-mount, PODVM_BINARY_DIGEST, SSHD_SERVICE, DEBUG_BUILD, BOOT_MODE passthrough | IBM Cloud needs these env vars | registry.redhat.io pull fails; grub mode ignored |
| E | `coco-components.sh` | `set -e` at top | get-artifacts.sh failure is silently swallowed upstream | Failed payload pull → empty QCOW2 |
| F | `podvm_maker.sh` | Entire file is IBM-written (not a modified upstream file) | Upstream podvm_maker.sh does ~15 lines; ours does IBM-specific config | N/A — must exist |
| G | `script-disk-mods.sh` | No kernel install, no UKI copy, no BOOTX64.CSV write | Our kickstart base already has the correct boot chain; upstream needs this because theirs doesn't | Would overwrite boot chain or fail on missing kernel RPM |
| H | `script-disk-mods.sh` | ~~vendor-data disable config~~ **REVERTED** — IBM Cloud delivers SSH key via vendor-data; disabling it breaks SSH entirely | | |
| I | `script-disk-mods.sh` | NVIDIA gated by env var, DEBUG_BUILD block | IBM additions, not in upstream | No functional impact if omitted |
| J | `verity.sh` | `sgdisk -e` on nbd device after resize + after repart | qemu-img resize leaves GPT backup header at wrong offset; upstream does no GPT relocation | find_efi_root_part() fails → verity never runs |
| K | `verity.sh` | Hard assertion: `/dev/nbd0` must be block device | modprobe nbd fails silently inside container without host module | Script proceeds with no nbd, "Process completed!" on broken image |
| L | `verity.sh` | Hard assertion: verity partition visible after systemd-repart | Upstream only checks RH != "TBD"; doesn't verify partition is visible | Corrupt image with no verity hash, verity fails at boot |
| M | `verity.sh` | `inject_grub_cmdline()` replaces `create_uki_addon()` when `BOOT_MODE=grub` | IBM TDX Secure Boot rejects unsigned addon EFI; UKI approach cannot deliver roothash under IBM's key set | dm-verity never enforced; root filesystem is writable |
| N | `verity.sh` | EXIT trap preserves `$?`; upstream always exits 0 | `set -e` failures inside verity.sh were swallowed and caller saw success | Any verity failure looks like success |
| O-1 (see DES1) | `luks-scratch/30-scratch.conf` | `SizeMaxBytes=268435456` (256 MB cap) | No cap → partition fills ~2.6 GB free space → LUKS+ext4 format takes ~90 s on IBM storage → exceeds hardcoded 30 s kata `checkRequestTimeout` → VM killed | scratch format takes ~90 s, VM dies before kata-agent handshakes |
| O-2 (see DES1) | `luks-scratch/kata-agent.service.d/10-override.conf` | `After=luks-scratch.service` + `Requires=luks-scratch.service` in `[Unit]` | Without ordering kata-agent races ahead of luks-scratch, writes agent.sock, APF fires, 30 s clock starts before scratch is ready | kata-agent and APF start before scratch is formatted, VM killed at 48.7 s |
| O-3 (see DES1) | `luks-scratch/format-scratch.sh` | `--pbkdf pbkdf2 --pbkdf-force-iterations 1000` + `mkfs.ext4 -m 0 -E nodiscard,lazy_itable_init=1,lazy_journal_init=1` | Argon2id default KDF takes ~7.4 s luksFormat + ~2 s luksOpen on NVMe (benchmarked). Key is random and ephemeral — strong KDF adds nothing. pbkdf2-1000 drops to <100 ms total KDF overhead. | With large partitions or slow KDF, format still risks racing the timeout |
| O-4 (see DES1) | `luks-scratch/luks-scratch.service` + `luks-scratch/format-scratch.sh` | Removed `Requires=systemd-repart.service`, `After=systemd-repart.service`, `BindsTo=dev-disk-by\x2dpartlabel-scratch.device` from service unit; `format-scratch.sh` now calls `systemd-repart` directly with `--definitions=/usr/lib/repart.d` | System `systemd-repart.service` has a trigger condition: it only runs when dm-verity is active (roothash= in kernel cmdline). With the grub boot mode deviation M, dm-verity IS now active and confirmed on IBM TDX — this deviation is retained as defence-in-depth. Revert when the grub+dm-verity approach is superseded or UKI addon signing is implemented. | Scratch partition is never created; luks-scratch never starts; kata-agent (Requires=luks-scratch) never starts; pod times out. |
| O-5 (see DES1) | `luks-scratch/luks-scratch.service` | Removed `Wants=kata-agent.service` from service unit | Upstream unit includes `Wants=kata-agent.service` + `Before=kata-agent.service`. The `Wants=` pulls kata-agent in at boot before CDH socket is created (~3s race), causing kata-agent to fail probing CDH and panic at first container pull. | kata-agent starts prematurely at boot, CDH client is uninitialized, kata-agent panics on image pull. Revert condition: upstream drops `Wants=kata-agent.service` or kata-agent no longer probes CDH at startup. |
| Q | `kickstart`, `verity.sh`, `podvm_maker.sh` | `BOOT_MODE=grub`: new kickstart `rhel10-dm-root-grub.ks` (3-partition: EFI + XBOOTLDR /boot + root), `inject_grub_cmdline()` in verity.sh, no tpm2_pcrextend drop-in | IBM TDX Secure Boot (IBM default db: Microsoft UEFI CA) rejects unsigned addon EFI — see full justification in §Q below | dm-verity never enforced on IBM Cloud TDX |
| E2 | `coco-components.sh` (rhel10 patch) | `/etc/podvm-build-env` also gets `SSHD_SERVICE=` | `podvm_maker.sh` reads SSHD_SERVICE only from that file (virt-customize `--run` has a clean env). The rhel10 patch wrote only `BOOT_MODE`, so SSHD_SERVICE=false never masked sshd: every RHEL 10 "hardened" image shipped a running sshd (found 2026-11-06 by the new `test_ssh_disabled` test and `verify-qcow2.sh --require-sshd-masked`). Upstream has no podvm-build-env or SSHD handling at all (checked origin/main 2026-11-06). Revert condition: none; IBM-only feature. | Hardened image has sshd running |
| E3 | `podvm_maker.sh` + `verify-qcow2.sh` (gate 5c) | Installs `/etc/ssh/sshd_config.d/01-no-root-login.conf` (`PermitRootLogin no`) on every build | Pen-test #170 (root SSH). IBM Cloud VPC vendor-data sets `disable_root: false` and writes the instance key into `/root/.ssh/authorized_keys`, overriding the image's `disable_root: true`, so only sshd can enforce it (Lesson 165). Upstream origin/main 14171a8 (fetched 2026-11-10) has no sshd_config handling. Revert condition: none; IBM-only security requirement. | Root can SSH to the VM |
| Q-mount | `luks-scratch/kata-agent.service.d/10-override.conf` | `ExecStartPre` guards the scratch mount with `grep -q "^/dev/mapper/scratch /run/kata-containers " /proc/mounts \|\| mount ...` instead of upstream's unconditional mount | Idempotent (Lesson 55). Guard MUST test /proc/mounts, NOT `mountpoint -q` (Lesson 111: `/run/kata-containers` is always a bind mountpoint). See section Q-mount | `mountpoint -q` guard => scratch silently never mounted => `overlay ... not supported as upperdir` => every image pull fails |
| O-6 | `patches/create-scratch.sh` (scratch.conf) | `SizeMinBytes=2G` **floor** added (still NO `SizeMaxBytes`; O-1 stays reverted) | IBM Cloud rounds the boot volume up to a whole GiB; the odd remainder is a tail free area behind the verity partition and repart best-fit put the whole scratch there (34 MiB, Lesson 121) | Scratch silently 34 MiB -> every image pull `No space left on device` |
| R | `patches/verity.sh` | `shrink_root_to_fit`: e2fsck + resize2fs root to min + 64 MiB, `sfdisk -N` shrink; verity = root/15 + 8 MiB (min 64); `root.conf` pinned; `qemu-img resize --shrink` to root end + verity + `LUKS_MINIMAL_SPACE_MB`(8192) + 2 MiB; `partprobe` after first nbd connect (commit `87db3ad`) | Upstream grows disk by `LUKS_MINIMAL_SPACE_MB`=2500 + 7% and leaves root `--grow` size; root is read-only under dm-verity so free space inside it is wasted | Scratch ~2.3 GiB instead of ~8 GiB; verity hash 717 MiB instead of ~150 |
| R-2 | `patches/verity.sh` | Target disk size rounded UP to a whole GiB (Lesson 121) | Prevents tail gap on IBM Cloud (see O-6). Upstream rounds only to MiB | Tail gap returns if the O-6 floor is also removed |
| S | `patches/verity.sh`, `helpers/rhel10-dm-root-grub.ks`, `podvm_maker.sh`, `build-rhel10-overlay.sh` | GRUB boot mode (`BOOT_MODE=grub`): shim+grub chain, XBOOTLDR /boot, `inject_grub_cmdline` instead of UKI verity addon; ESP 256 MiB, /boot 512 MiB (commit `618ae75`). Same change as Q/M above | Secure Boot + dm-verity coexistence: UKI path cannot carry roothash through Secure Boot on IBM Cloud | Falls back to UKI mode, which has the Secure Boot issue (`docs/UKI_SECUREBOOT_COEXISTENCE_PLAN.md`) |
| T | `scripts/coco/podvm/cis-harden.sh`, `rhel10/scripts/cis-scan.sh`, `cis-dev-loop.sh` | IBM-written (no upstream equivalent): CIS Server L1 hardening tiers (HARDENED=0-4), OpenSCAP scan via local qemu overlay boot, fast virt-customize loop. cis-scan.sh step 3b = runtime smoke gate (scratch mount, overlay upperdir, scratch >= 2 GiB, overlay sized to whole GiB) | Upstream has no CIS hardening or boot-time gate; static gates cannot see mount topology or cloud disk rounding (Lessons 111, 121) | No automated CIS regression / runtime gate |
| U | `scripts/coco/podvm/install-uptycs.sh`, `services/uptycs-osquery.service` | Uptycs EDR agent integration: installs binary, injects `uptycs-osquery.service`, redirects runtime databases and logs to `/run/uptycs/` (volatile tmpfs) | Uptycs requires write access for osquery sqlite DB and TLS enrollment; dm-verity root is read-only | Uptycs agent crashes on boot under dm-verity |
| V | `patches/verity.sh`, `podvm_maker.sh` | BLS kernel cmdline: `systemd.verity_root_options=panic-on-corruption` and `systemd.volatile=overlay` | Upstream sets neither; default logs the error without halting | Root fs tampering fails silently without kernel panic |
| W | `cis-harden.sh` (batches `cfg logs tmp fw sha1 jlog rsys zone`), `build-rhel10-overlay.sh` base choice | 2026-11-19/20 Tenable-driven image changes (see section "CIS: Tenable-driven additions"); hardened builds start from `rhel10-grub-base-jr-20261026.qcow2` | Tenable CIS RHEL 10 v1.0.1 L1 scan of `rhel10-hardened-2026111817` had 16 FAILED | Tenable findings return. Open and waived: #2/#11 (kata runtime files), #12/#16 (IPv4 forwarding) |
| X | `verify-qcow2.sh` (gate [5e]), `helpers/rebuild-base-rhel10.sh`, `patches/verity.sh` | `[5e]` asserts the Tenable fixes on the finished image (tier-aware); `cis-tenable-check.sh` replays Tenable's commands in a booted guest; boot mode now DEFAULTS to `grub` in `verify-qcow2.sh`, `rebuild-base-rhel10.sh` and `verity.sh` (was `uki`). UKI stays selectable with `--boot-mode uki` for RHEL 9 | RHEL 10 images are always grub (see S). A default that needs a flag gave wrong results when run by hand (2026-11-20) | Gate misreads a RHEL 10 image as UKI unless the flag is typed |
| Y | `podvm_maker.sh`, `verify-qcow2.sh` (gate [5f]) | 2026-11-23 pen test 22948: `process-user-data.service.d/20-umask.conf` `UMask=0077`; mask `rhsmcertd`, `fwupd`, `fwupd-refresh`, `bluetooth` in all tiers; `30-chmod-peerpod.conf`, `30-entitlement-key-0600.conf`, 0600 write in `provision-uptycs.sh`. See section "Pen test 22948 image fixes" | CAA `provision.go` still writes 0644 at origin/main (2026-11-23), so `apf.json`/`auth.json` are world-readable; units are not needed on a VM | Issues #166 and #169 return; gate `[5f]` fails. Revert the drop-in when upstream writes 0600 |
| CIS | `scripts/coco/podvm/cis-harden.sh` (new, IBM-only) + `HARDENED=1` hook in `patches/coco-components.sh` | CIS L1 Server "safe tier" hardening run via `virt-customize --run` before verity (so covered by roothash). Only when `HARDENED=1` | Upstream `coco-podvm-scripts` has no CIS hardening; Tenable/Nessus CIS scan failures (see `docs/cis/NESSUS_CIS_REVIEW.md` (EDR workspace)) | Hardened image fails CIS scan items it was built to fix |
| PB | `patches/coco-components.sh`, `build-rhel10-overlay.sh` (Step 5b2), `rhel10/scripts/check-pause-bundle.sh`, `podvm_maker.sh` | The pause bundle is taken from the SAME payload image as the binaries: `PAUSE_BUNDLE` defaults to `PODVM_BINARY` (upstream defaults it to a separate Konflux dev build, `quay.io/redhat-user-workloads/...@sha256:15d70ba4...`, June 2026). Step 5b2 asserts `config.json` and `rootfs/pause` in the finished image are byte-identical to the payload's. Manifest `pause_bundle_image` records the payload digest | Red Hat's own `konflux/Dockerfile` does `COPY --from=payload /pause-bundle.tar.gz`, so a payload and its pause bundle always match; upstream's manual path does not. Our earlier "Fix 3" (commit `6764f8b`, 2026-10-07) intended this but its `export PAUSE_BUNDLE` never reached the build container (`example_run.sh` does not forward it), so every image through `2026121417` shipped the dev bundle (differs from 1.13.1's by one OCI namespace entry, `cgroup`; `pause` binary identical). Found 2026-12-14. Not an upstream departure: it completes the intent of Fix 3 and matches Red Hat's Konflux build | Mixed-provenance images; Step 5b2 fails the build. Revert when upstream `coco-components.sh` defaults the bundle to the payload image |


---

## A+B+C+D: `example_run.sh` — Ubuntu build host adaptations

**Upstream** (`sudo -E podman run`, no extra mounts, no error handling):
```bash
sudo -E podman build -t coco-podvm ... || printf "\n\n!!! Failed !!!\n"
sudo -E podman run --rm --privileged -v $QCOW2:/disk.qcow2 ...
[[ -n "${ACTIVATION_KEY}" && -n "${ORG_ID}" ]] && sudo podman secret rm activation_key org_id
```

### A: `sudo --preserve-env` instead of `sudo -E`

Ubuntu's `sudo-rs` (the sudo implementation on the build host) resets the environment
even with `-E`. All env vars (`QCOW2`, `SSHD_SERVICE`, `ORG_ID`, `ACTIVATION_KEY`, etc.)
are silently dropped. `sudo --preserve-env=VAR1,VAR2` is the Ubuntu-compatible form.

**Revert condition**: Move to RHEL build host where `sudo -E` behaves as documented.

### B: `-v /boot:/boot:ro` and `-v /dev:/dev`

`-v /boot:/boot:ro`: `supermin` (used by libguestfs inside the container) scans `/boot`
for kernels when there is no RPM database on the host. Ubuntu's `/boot/vmlinuz-*` had
permissions tightened by a security update; the explicit bind-mount ensures they are
visible at their expected paths.

`-v /dev:/dev`: The upstream `--mount type=bind,source=/dev,target=/dev` does not
propagate nbd device nodes created after container start (`/dev/nbd0` through `/dev/nbd7`
appear after `modprobe nbd` runs inside the container). The explicit `-v /dev:/dev` uses
the live host `/dev` so new nodes are visible immediately.

**Revert condition**: Move to RHEL build host, or upstream pre-creates nbd nodes.

### C: `set -euo pipefail` + exit-code check on `podman run`

Upstream's `example_run.sh` has no `set -e` and ignores the podman run exit code. If
the container exits non-zero (verity failure, nbd error, anything), `example_run.sh`
exits 0 and `build-rhel10-overlay.sh` proceeds to verify/upload a broken image.

Our version wraps `podman run` in an `if ! ... ; then exit 1; fi` block and adds
`set -euo pipefail`. Variables that upstream code leaves unset are initialised with
`${VAR:-}` to avoid `set -u` failures; secret cleanup uses `|| true`.

**Revert condition**: Upstream adds error handling on the podman run call.

### D: Registry auth, PODVM_BINARY_DIGEST, SSHD_SERVICE, DEBUG_BUILD passthrough

Upstream passes `ROOT_PASSWORD` only. We additionally pass through:
- `PODVM_BINARY_DIGEST` — baked into `/etc/podvm-version.json` for payload traceability
- `SSHD_SERVICE` — controls whether SSH is enabled or masked (standard vs hardened image)
- `DEBUG_BUILD` — enables verbose console logging for CoCo services
- Registry auth bind-mount (`/run/containers/0/auth.json`) — required to pull from
  `registry.redhat.io` inside the container as root

**Revert condition**: Not applicable — these are IBM-specific features upstream doesn't have.

---

## E: `coco-components.sh` — `set -e`

**Upstream**: no `set -e`. If `get-artifacts.sh` fails (e.g. auth failure on
`registry.redhat.io`), `coco-components.sh` continues to `virt-customize --copy-in
podvm-binaries.tar.gz:/tmp/` where the source file doesn't exist. `virt-customize` exits
non-zero, but that exit code is also not checked. The container exits 0. The QCOW2 has no
kata-agent, no agent-protocol-forwarder. Verity is applied to an empty image.

**Our change**: `set -e` on line 1. Any failure exits immediately.

**Revert condition**: Upstream adds error handling on `get-artifacts.sh` or `virt-customize`.

---

## F: `podvm_maker.sh` — entirely IBM-written

Upstream's `podvm_maker.sh` is 94 lines and does:
1. `dnf install afterburn e2fsprogs` (with CentOS fallback repo)
2. Write `afterburn-checkin.service` (Azure check-in — not needed for IBM Cloud)
3. `tar -xzvf` the three tarballs
4. `dnf remove -y cloud-init WALinuxAgent`
5. `semanage fcontext -a -t bin_t /usr/bin/ip && restorecon -v /usr/sbin/ip`
6. `systemctl enable luks-scratch.service`
7. Write `gen-issue.service` and `process-user-data.service.d/10-override.conf`
8. `firewall-offline-cmd --zone=public --add-port=15150/tcp`

Our `podvm_maker.sh` keeps items 3, 5, 6, 7, 8 and replaces/adds:
- Item 1: We verify e2fsprogs is pre-installed (in Dockerfile) rather than dnf-installing it.
  The upstream CentOS Stream fallback repo is flaky and unnecessary. **Valid.**
- Item 2: `afterburn-checkin.service` dropped. Afterburn is Azure-specific. **Valid.**
- Item 4: `dnf remove cloud-init WALinuxAgent` dropped. We actively keep cloud-init
  because IBM Cloud uses it for user-data (INITDATA). WALinuxAgent is Azure-only. **Valid.**
- Item 5: `semanage` path fixed from `/usr/sbin/ip` to `/usr/bin/ip` to match upstream
  exactly. The `&&` was also split into two separate statements so semanage failure stops
  the build rather than silently skipping restorecon. This matches upstream intent.
- Added: post-extraction binary assertions (kata-agent, agent-protocol-forwarder,
  kata-agent-clean, agent-config.toml). Upstream has none.
- Added: `image_registry_auth` patch to agent-config.toml. Upstream payload omits it.
- Added: `confidential-data-hub.path` symlink in multi-user.target.wants. The OSC payload
  ships the unit but does not create the symlink, so CDH never starts.
- Added: SSHD enable/disable logic.
- Added: DEBUG_BUILD block (verbose console logging for CoCo services).
- Added: Version manifest written to `/etc/podvm-version.json`.
- Added: Uptycs install step (currently non-functional — scripts not staged into guest).

**Items that need ongoing attention:**
- `semanage fcontext` for `kata-agent` and `kata-agent-clean` (lines 116-117) still use
  `&&` chaining. These paths are in `/usr/local/bin` with no equivalency rule conflict so
  semanage will succeed, but failure would still silently skip restorecon. Low risk, worth
  fixing to separate statements for consistency.
- Uptycs step looks for `/scripts/coco/podvm/install-uptycs.sh` which is a container path,
  not a guest path. It always skips. This is a known structural bug tracked separately.

---

## G: `script-disk-mods.sh` — no kernel install, no UKI copy, no BOOTX64.CSV write

**Upstream lines 4-12**:
```bash
export KERNEL_VERSION=6.12.0-211.16.1.el10_2
export NVIDIA_DRIVER_VERSION=595.58.03
dnf install -y kernel-{uki-virt,modules,modules-extra}-${KERNEL_VERSION}
printf "shimx64.efi,redhat,\\\EFI\\\Linux\\\\..." | iconv ... > /boot/efi/EFI/redhat/BOOTX64.CSV
rpm -qa "kernel*" | grep -Ev "${KERNEL_VERSION}|^kernel-uki" | xargs -r rpm -e --nodeps
```

Upstream needs this because their base image comes from Image Builder which does not run
`kernel-install` hooks and does not populate EFI/Linux with a UKI. They must install a
pinned kernel RPM and manually write the BOOTX64.CSV.

Our base image comes from Anaconda (kickstart) which runs `kernel-install` correctly and
places the UKI in `/boot/efi/EFI/Linux/` during install. Adding a kernel RPM install here
would: pin an upstream-chosen kernel version, risk a module/UKI version mismatch if the
RPM differs from the kickstart-installed kernel, and add ~300MB and several minutes to
every build.

**We also removed the hardcoded `NVIDIA_DRIVER_VERSION=595.58.03`** from the top of the
file. Upstream hardcodes this unconditionally and always installs NVIDIA drivers. We gate
NVIDIA installation on the `NVIDIA_DRIVER_VERSION` environment variable — if unset, no
NVIDIA packages are installed. This is required for non-GPU IBM Cloud images.

**Revert condition**: Switch to Image Builder base (which would require kernel install).

---

## H: `script-disk-mods.sh` — vendor-data disable

**Upstream**: no vendor-data config.

IBM Cloud injects vendor-data via a config-drive (`/dev/vdc`, `DataSourceNoCloud`) into
every RHEL VSI. For RHEL images this vendor-data runs the `rh_subscription` module
(calls `subscription-manager`) and `power_state_change`. On a dm-verity peer pod image
the root filesystem is read-only; RHSM writes fail; `power_state_change` powers off the
VM at ~49 seconds before kata-agent completes its handshake.

Fix: `/etc/cloud/cloud.cfg.d/99-ibm-no-vendor-data.cfg` disables `vendor_data` and
`vendor_data2`. User-data (INITDATA, cloud config) continues to work normally.

**Revert condition**: IBM Cloud stops injecting `rh_subscription` vendor-data for images
tagged as peer pods, or we find a supported suppression mechanism upstream provides.

---

## I: `script-disk-mods.sh` — NVIDIA gated by env var, DEBUG_BUILD block

These are pure IBM additions. Upstream has no DEBUG_BUILD concept and hardcodes NVIDIA
unconditionally. Not a deviation that needs justification — upstream simply doesn't have
these features.

---

## J: `verity.sh` — GPT relocation after `qemu-img resize` and after `systemd-repart`

**Upstream `resize_disk()`** ends at:
```bash
qemu-img resize "$DISK_RESIZE" -f $DISK_FORMAT "${rounded_size}"
```
No GPT relocation. Upstream then immediately connects nbd and calls `find_efi_root_part()`
via `lsblk`, which fails because the GPT backup header is at the wrong offset after the
virtual disk grew.

**Our addition**: After `qemu-img resize`, connect nbd, run `sgdisk -e` on the block
device, disconnect, then assert with a raw conversion + `sgdisk -v` before continuing.
Also run `sgdisk -e` again after `systemd-repart` because repart adds the verity partition
without relocating the backup header.

The `sgdisk -e` must run on the nbd block device, not on the QCOW2 file path. Running it
on the file path uses the compressed file length as the disk size, not the virtual size —
so the backup header gets placed at the wrong offset even after "fixing" it.

**Note**: The post-resize GPT check uses `qemu-img convert -O raw` to produce a temp raw
file for `sgdisk -v`. This is the same pattern that `verify-qcow2.sh` was using (and
was slow/wrong for verify). In `verity.sh` this is acceptable because: (a) the QCOW2 is
only ~3–4GB at this point (before verity partition is added), and (b) it runs inside the
container where the temp file is in a container overlay. In `verify-qcow2.sh` running on
the build host against a 7GB QCOW2 it was not acceptable — that check was removed.

**Revert condition**: Upstream adds GPT relocation after both resize and repart.

---

## K, L, M, N: `verity.sh` — hard assertions and EXIT trap fix

### K: nbd block device assertion
Upstream line 277: `modprobe nbd` — no check that it succeeded, no check that
`/dev/nbd0` is actually a block device before `qemu-nbd -c` runs.

If `modprobe nbd` fails (module not loaded on host), `qemu-nbd` fails, all nbd operations
fail, but the script continues (with `set -e` this would abort, but the trap exits 0 —
see N). Our assertion: check `[[ -b "$NBD_DEVICE" ]]` and exit loudly if not.

### L: Verity partition assertion after systemd-repart
Upstream checks only `if [ "$RH" == "TBD" ]`. If `systemd-repart` ran but the partition
isn't visible yet (udev race), RH may still have a real hash value while the partition is
not accessible. Our check: `sgdisk -p "$NBD_DEVICE" | grep -qi "root-x86-64-verity"`.
`sgdisk` reads directly from the block device without relying on udev partition visibility.

### M: Verity addon assertion after ukify
Upstream has no check after `ukify build`. If `ukify` fails or writes to the wrong path,
the script continues, the ESP is unmounted, and the image has no verity addon. At boot,
the kernel finds the root hash in the UKI kernel cmdline but no verity hash partition
matching — verity fails and the boot either panics or falls back to a non-verity root.

Our check: after `cd $UKI_NAME.extra.d` and `ukify build --output=$ADDON_NAME`, check
`[[ -f "$ADDON_NAME" ]]`. The bare filename is correct because we already cd'd into
`$UKI_NAME.extra.d`.

### N: EXIT trap exit code
**Upstream `handle_ctrlc()`** ends with `exit 0` unconditionally. This means any
`set -e` failure inside `verity.sh` invokes the trap, which exits 0. The caller
(`create-verity-podvm.sh`) sees exit 0 and prints "Process completed!" regardless of
what failed.

**Our fix**: capture `$?` at trap entry (`local EXIT_CODE=$?`) and `exit $EXIT_CODE`.

**Revert condition**: Upstream fixes the trap exit code and adds equivalent assertions.

---

## O: `luks-scratch` — partition size cap + kata-agent ordering

> **See DES1** (bottom of this file). The "Upstream" quotes in O-1 and O-2 are CAA mkosi scratch files. CAA removed that feature in #3356. The true parent is `confidential-devhub/coco-podvm-scripts` `luks-scratch/`. Re-audit pending. Also, `format-scratch.sh` scans `/dev/vda` and `/dev/sda` by position, which can collide with customer volumes attached at create time (CAA #3297).

### Files changed
- `scripts/coco/podvm/luks-scratch/usr/lib/repart.d/30-scratch.conf`
- `scripts/coco/podvm/luks-scratch/etc/systemd/system/kata-agent.service.d/10-override.conf`

### O-1: `SizeMaxBytes=268435456` in `30-scratch.conf`

**Upstream** (`30-scratch.conf` in `podvm/mkosi.images/system/mkosi.skeleton/usr/lib/repart.d/`):
```
[Partition]
Type=linux-generic
Label=trusted_store
Format=ext4
```
No `SizeMaxBytes`. The partition fills all free disk space.

**Why upstream gets away with it**: In mkosi-built images the root disk is sized tightly
to installed content (~3–4 GB total), leaving only a few hundred MB free. On IBM Cloud our
RHEL 10 image is on a 10 GB disk with ~7 GB used, leaving ~2.6 GB free — all of which
became the scratch partition. Formatting 2.6 GB as LUKS2+ext4 on IBM Cloud network storage
(~30 MB/s) took ~90 s, exceeding the kata shim's hardcoded 30 s `checkRequestTimeout`.

**Our addition**: `SizeMaxBytes=268435456` (256 MB). At ~30 MB/s this formats in <10 s,
well within the available budget after kata-agent starts.

**Revert condition**: Upstream adds a `SizeMaxBytes` appropriate for their disk sizing, or
upstream switches to a non-blocking scratch mechanism.

**REVERTED (2026-10-26)**: the cap is removed. Guest-pulled images unpack onto this partition
(`/kata-containers` is bind-mounted onto `/run/kata-containers` by `run-kata\x2dcontainers.mount`),
so 256 MB caused `No space left on device (os error 28)` on guest pulls. A 1.19 GB image failed
on its first pull, and a 9-container pod stopped after ~4 images. With O-3's format flags, the
size no longer drives format time. Measured on loop devices with the exact `format-scratch.sh`
commands: 33 MB written at 256 MB, 35 MB at 2.6 GB, 39 MB at 10 GB. That's ~1–2 s at ~30 MB/s.
The original ~90 s was non-lazy `mkfs` plus Argon2id, which O-3 removed.

### O-2: `After=luks-scratch.service` + `Requires=luks-scratch.service` in `kata-agent.service.d/10-override.conf`

**Upstream `kata-agent.service`**:
```
After=netns@podns.service scratch-storage.service
Wants=scratch-storage.service
```
Upstream gates kata-agent on `scratch-storage.service` (their conditional path, only
active when CAA writes `/run/peerpod/scratch-space.marker`). Our `luks-scratch.service`
runs unconditionally but was not in kata-agent's `After=` chain, so kata-agent could
start in parallel with luks-scratch, write `agent.sock` immediately, fire APF, and start
the 30 s `checkRequestTimeout` clock before luks-scratch finished.

**Our addition** (in the `10-override.conf` drop-in):
```ini
[Unit]
After=luks-scratch.service
Requires=luks-scratch.service
```
This ensures kata-agent only starts after luks-scratch completes. APF is already gated on
`agent.sock` via `agent-protocol-forwarder.path`, so delaying kata-agent automatically
delays the start of the 30 s clock. With the 256 MB size cap (O-1), the full sequence
completes: luks-scratch (~8 s) → kata-agent → agent.sock → APF → Check() succeeds.

**Revert condition**: We adopt upstream's `scratch-storage.service` path (conditional,
marker-based) and retire `luks-scratch.service`, making upstream's `After=` ordering
sufficient for our cluster config.

### O-3: `--pbkdf pbkdf2 --pbkdf-force-iterations 1000` + lazy mkfs flags in `format-scratch.sh`

**Upstream `luks-encrypt-storage`** uses `cryptsetup luksFormat --type luks2` with no
`--pbkdf` flag — defaults to Argon2id with an auto-benchmarked iteration count (~1 GiB
memory, ~2 s CPU). **`format-scratch.sh`** (our IBM script) also had no `--pbkdf` flag.

**Benchmarked on local NVMe (loop device, 256 MB):**
| Method | luksFormat | luksOpen | mkfs | Total |
|---|---|---|---|---|
| Argon2id defaults (was) | 7380 ms | 1997 ms | 15 ms | **9392 ms** |
| pbkdf2-1000 + nodiscard+lazy (now) | 57 ms | 21 ms | 5 ms | **83 ms** |

On IBM Cloud ~30 MB/s storage the `mkfs` cost scales with partition size, but Argon2id
still added ~9 s on top. With the 256 MB cap (O-1), eliminating Argon2id overhead brings
total format time to <1 s on fast storage and <10 s on IBM Cloud — well inside the 30 s
budget remaining after luks-scratch gates kata-agent.

The key is random, generated from `/dev/urandom` on every boot, stored only in `/run`,
never persisted, never reused, discarded at power-off. A strong memory-hard KDF exists to
resist offline dictionary attacks against a stolen key — none of that applies here.
`pbkdf2-1000` is the correct choice for a fully ephemeral throwaway key.

Additional mkfs flags added:
- `-m 0`: no reserved blocks (scratch is not a system filesystem)
- `-E nodiscard,lazy_itable_init=1,lazy_journal_init=1`: skip journal zeroing and inode
  table pre-initialization — safe for ephemeral storage, saves ~1–2 s on slow disks.

**Revert condition**: Upstream adds explicit PBKDF flags for the ephemeral key case, or
we switch to plain dm-crypt (no LUKS header) for the scratch partition.

### O-4: Decoupled `luks-scratch.service` from `systemd-repart.service`

**Previous state of `luks-scratch.service`**:
```ini
Requires=systemd-repart.service
After=systemd-repart.service
BindsTo=dev-disk-by\x2dpartlabel-scratch.device
```

**The problem**: System `systemd-repart.service` has a trigger condition. On RHEL 10 it only
runs (creates new partitions) when the verity root is active — i.e. `roothash=` is present
in the kernel cmdline and dm-verity mounted `/dev/mapper/root`. In UKI boot mode on IBM Cloud TDX VSIs,
`verity.addon.efi` is unsigned and was rejected by Secure Boot, so dm-verity was not active,
`systemd-repart` was skipped ("no trigger condition checks were met"), the scratch partition
device (`/dev/disk/by-partlabel/scratch`) never appeared, the `BindsTo=` device unit never
activated, and `luks-scratch.service` waited indefinitely. (Historical: with `BOOT_MODE=grub`,
deviation M/Q, dm-verity IS now active and confirmed on IBM TDX; this deviation is retained as
defence-in-depth.) With `Requires=luks-scratch` on
`kata-agent`, kata-agent never starts either.

**Our fix**:
1. Removed from `luks-scratch.service`: `Requires=systemd-repart.service`, `After=systemd-repart.service`, `BindsTo=dev-disk-by\x2dpartlabel-scratch.device`
2. `format-scratch.sh` now calls `systemd-repart` directly with `--definitions=/usr/lib/repart.d --dry-run=no $ROOT_DISK` before any LUKS work. This bypasses the trigger condition and unconditionally creates the scratch partition on every boot, regardless of whether dm-verity is active.
3. Root disk detection uses `/dev/vda` first (IBM Cloud), then `/dev/sda` (local QEMU), with a hard error if neither is a block device.
4. After `systemd-repart` returns, waits up to 15 s for `/dev/disk/by-partlabel/scratch` to appear via udev before attempting `cryptsetup`.

**Why upstream doesn't have this problem**: Upstream's `scratch-storage.service` is conditional (only runs when CAA writes `/run/peerpod/scratch-space.marker`). Their unit has no `BindsTo=`. Our `luks-scratch.service` runs unconditionally and depended on the system repart, which was the wrong dependency.

**Revert condition**: the grub+dm-verity approach is superseded OR UKI addon signing is implemented. dm-verity is already active on IBM Cloud TDX in grub mode (confirmed Session 29), so the original `BindsTo=` pattern could be restored and tested whenever convenient; it is retained only as defence-in-depth.

### O-5: Removed `Wants=kata-agent.service` from `luks-scratch.service`

**Upstream `luks-scratch.service`**:
```ini
[Unit]
Description=Create and format scratch storage using LUKS
Wants=kata-agent.service
Before=kata-agent.service
```

**The problem**: `luks-scratch.service` is `WantedBy=multi-user.target`. Having `Wants=kata-agent.service` pulls `kata-agent.service` into the initial boot activation transaction at ~T+1s, bypassing `kata-agent.path`. At that moment CDH has not started yet (`confidential-data-hub.path` requires `cdh.toml` provisioned). When kata-agent starts at boot, it probes `/run/confidential-containers/cdh.sock`, fails ("Failed to probe CDH socket file ... NotFound"), and leaves `CDH_CLIENT` uninitialized (`None`). Later, when the first container image pull request arrives, kata-agent attempts `CDH_CLIENT.get().expect(...)` and panics.

**Our fix**: `podvm_maker.sh` strips `Wants=kata-agent.service` from `luks-scratch.service` after extracting `luks-config.tar.gz`. `Before=kata-agent.service` is retained for proper ordering. `kata-agent.service` is activated properly via `kata-agent.path` once `agent.sock` is accessed and after CDH is running.

**Revert condition**: Upstream drops `Wants=kata-agent.service` or kata-agent is updated so it no longer probes CDH prematurely at startup.

---

## Q: BOOT_MODE=grub — replace UKI+addon with grub+BLS+attestation

**Status**: Active from `rhel10-2026101216`. Gates: E1 probe passed 2026-10-13. Full RTMR2 attestation not yet configured (Trustee policy pending — §Q.6 below).

### Q.1 What upstream does

Upstream boots exclusively via a **Unified Kernel Image (UKI)**:

```
shimx64.efi (Microsoft-signed → Red Hat CA)
  └─ kernel-uki-virt-<ver>.efi  (Red Hat-signed, single EFI binary)
       contains: kernel + initramfs + .cmdline (includes roothash=)
                 .extra.d/verity.addon.efi  (image-specific, IBM-unsigned)
```

The verity addon is the mechanism for delivering the per-image `roothash=` at boot.
The Red Hat-signed UKI itself is trusted. The unsigned addon is loaded by `systemd-stub`
and appended to the cmdline if and only if Secure Boot policy permits loading unsigned addons.

### Q.2 Why this does not work on IBM Cloud TDX

IBM TDX VSIs boot with **Secure Boot ON** using IBM's default keys (Microsoft UEFI CA
in db — the standard OEM database). There is no mechanism to enroll custom keys:
- **MOK** is rejected: the untrusted hypervisor host controls the UEFI variables; any
  key we enroll via MOK could be removed or replaced by the host before attestation.
- **Custom db cert** (plan option 2a): requires IBM to provision a customer-specific
  Secure Boot db entry — IBM does not currently offer this.

Under these constraints, `systemd-stub` silently drops the unsigned addon:
```
stub.c:597@load_addons: Failed to read 'verity.addon.efi': Security violation
Kernel command line: console=tty0 console=ttyS0   ← no roothash=
EXT4-fs (vda2): mounted filesystem read-write
```
(Observed on IBM serial console, sessions C-19/C-24, Oct 2026. Confirmed: locally with
OVMF Secure Boot OFF the same image loads the addon and verity is active — the hash data
is correct; only the trust chain is broken.)

**The consequence**: root filesystem is mounted read-write with no integrity checking.
An attacker with host access could modify the peer-pod VM's root filesystem undetected.
Attestation cannot detect this because nothing in the measurement log records the
filesystem state — only the UKI binary (which is unmodified) is measured.

### Q.3 Our solution: grub boot chain + BLS entry + RTMR2 attestation

```
shimx64.efi  (Microsoft-signed; contains Red Hat Secure Boot CA 5 + CA 8)   → RTMR1
  └─ grubx64.efi  (Red Hat Secure Boot Signing 802, signed with RH CA 5)    → RTMR1
       reads /boot/loader/entries/<machine-id>-<kernel>.conf  (unsigned BLS)
       measures: every grub command, kernel cmdline incl. roothash=          → RTMR2
       measures: loaded vmlinuz + initramfs                                  → RTMR2
       └─ vmlinuz (Red Hat-signed) + initramfs (dracut with veritysetup)
            cmdline: root=/dev/mapper/root
                     systemd.verity_root_data=PARTUUID=<root-partuuid>
                     systemd.verity_root_hash=PARTUUID=<verity-partuuid>
                     roothash=<64 hex chars>
                     systemd.verity_root_options=panic-on-corruption
                     systemd.volatile=overlay
```

dm-verity mounts `/dev/mapper/root` (read-only, verified) with a tmpfs overlay.
The writable tmpfs overlay is ephemeral: it is destroyed when the VM powers off.
Nothing in the verified root filesystem can be persistently modified at runtime.

### Q.4 Why this is at least as secure as the UKI approach — and more honest

**Signing vs. measurement — the core tradeoff:**

The UKI approach relies on **signing** (the firmware verifies the UKI binary before
executing it). The grub approach relies on **measurement** (grub records exactly what it
loaded and what arguments it passed, and Trustee refuses to release secrets unless those
measurements match a known-good set of reference values).

Under the UKI approach on IBM Cloud today, the unsigned addon is silently dropped — so
dm-verity is NOT active despite the UKI being signed. The current production image has a
signed boot chain but an unverified, writable root filesystem. There is no attestation
policy enforcing the roothash. **Signing without enforcement is weaker than measurement
with enforcement.**

The grub approach, once Trustee reference values are configured (§Q.6), provides:

| Property | UKI approach (IBM Cloud today) | grub approach (this deviation) |
|---|---|---|
| shimx64.efi signature | ✅ Microsoft CA | ✅ Microsoft CA (unchanged) |
| grubx64.efi signature | present but bypassed (UKI path) | ✅ Red Hat CA (verified by shim) |
| vmlinuz signature | ✅ Red Hat CA | ✅ Red Hat CA (verified by shim/grub) |
| roothash= in cmdline | ❌ absent (unsigned addon rejected) | ✅ in BLS entry, measured by grub |
| dm-verity active | ❌ root is rw, unverified | ✅ root is ro, verified |
| root fs integrity | ❌ not enforced | ✅ panic-on-corruption |
| RTMR1 (shim+grub) | measured (UKI path) | ✅ measured (same shim, now grub too) |
| RTMR2 (cmdline+initrd) | measured (stub) but roothash absent | ✅ measured by grub incl. roothash= |
| Attestation can bind to fs state | ❌ no (nothing measures roothash) | ✅ yes (RTMR2 contains roothash) |
| Trustee can enforce fs integrity | ❌ no reference value available | ✅ yes (pending §Q.6) |

**The BLS entry is unsigned — is that a problem?**

The BLS entry (in `/boot`) is not signed by Red Hat or IBM. An attacker with host
access could in principle modify it. However:
- If the BLS entry is modified (e.g. `roothash=` changed or removed), grub measures
  the modified cmdline into RTMR2. RTMR2 no longer matches the reference values.
  Trustee refuses to release secrets. The VM boots but receives nothing from KBS —
  no image-decryption keys, no credentials, no CDH-gated resources.
- If `roothash=` is removed, dracut's veritysetup generator does not run, root is
  mounted rw. The guest detects no dm-verity (`/proc/cmdline` lacks `roothash=`),
  which triggers Test 11 FAIL in the test suite and is detectable by the operator.
- The `/boot` partition is measured (grub reads and executes the BLS entry), not merely
  hashed at build time. Any byte-level change to the BLS entry or to grubenv changes
  RTMR2. **The measurement provides integrity even though the file is unsigned.**

**Does the grub approach match RHEL's secure boot design intent?**

Yes. Red Hat's own RHEL 10 grub (grub 2.12) and shim include the
`EFI_CC_MEASUREMENT_PROTOCOL` GUID, confirming they are TDX-measurement-aware.
The stock Red Hat-signed grub chain is exactly what RHEL customers with standard
(non-UKI) RHEL 10 deployments use. The UKI path is a convenience for environments
where addon signing is feasible. Where it is not (IBM TDX), the grub + attestation
path is the Red Hat-endorsed alternative.

### Q.5 What changed in our build

| Component | Change |
|---|---|
| `helpers/rhel10-dm-root-grub.ks` | New kickstart (3 partitions: EFI C12A7328, XBOOTLDR /boot BC13C2FF, root 4F68BCE3). Packages: `kernel-core`, `grub2-efi-x64`, `shim-x64`, `grubby`, `dracut` instead of `kernel-uki-virt`. Adds `systemd-veritysetup` dracut module. Removes rescue BLS entry. Locks `shim-x64`, `grub2-efi-x64`, `grub2-common`, `kernel-core` with versionlock. |
| `rhel10/scripts/patches/verity.sh` | Added `inject_grub_cmdline()`. When `BOOT_MODE=grub`: mounts XBOOTLDR `/boot` rw, removes rescue BLS entry, rewrites `options` line with `root=/dev/mapper/root systemd.verity_root_data=PARTUUID=<root> systemd.verity_root_hash=PARTUUID=<verity> roothash=<RH> systemd.verity_root_options=panic-on-corruption systemd.volatile=overlay`. Asserts exactly 1 BLS entry with roothash after update. Replaces `create_uki_addon()` (ukify) in the `BOOT_MODE=grub` path. |
| `scripts/coco/podvm/podvm_maker.sh` | Removed `tpm2_pcrextend 8:sha256=...` ExecStartPost from `process-user-data` drop-in. IBM TDX has no vTPM (`/dev/tpm*` absent); call failed every boot. Initdata binding on IBM TDX is via MRCONFIGID/RTMR3 (not PCR8). |
| `scripts/coco/podvm/example_run.sh` | Added `BOOT_MODE` passthrough to container (`-e BOOT_MODE`). |
| `scripts/verify-qcow2.sh` | Added `--boot-mode grub` flag. Checks [2]/[3]/[4] are now boot-mode-aware: grub mode checks XBOOTLDR GUID, shimx64+grubx64 presence, 1 BLS entry with roothash=/systemd.verity_root_data=/root=/dev/mapper/root. |
| `helpers/rebuild-base-rhel10.sh` | Added `--boot-mode grub` flag. Selects grub kickstart, 10 GiB disk, and grub-specific Step 3 (XBOOTLDR GUID) and Step 4 (shim+grub+BLS) checks. |

### Q.6 What is NOT yet done (pending — Trustee reference values)

The build is complete and dm-verity is active at boot. However the security claim in §Q.4
— that Trustee enforces RTMR2 integrity — requires:

1. **Reference value generation**: boot the image on IBM TDX once, read the CCEL event
   log, extract RTMR1 and RTMR2 values, cross-check by replaying grub events.
2. **Trustee RVPS policy**: load reference values into RVPS; write a TDX attestation
   policy requiring `rtmr1 == ref` and `rtmr2 == ref` (the roothash= cmdline must be
   present and exact). Until this step is done, `insecureAcceptAnything` is in effect.
3. **Negative tests**: (a) modify one hex char of `roothash=` in the BLS entry → attestation
   must fail; (b) flip one byte in the root filesystem → verity panic at boot.

Until step 2 is complete, the grub boot mode provides **dm-verity filesystem integrity**
(hardware-enforced, not bypassable at runtime) but **not Trustee-bound attestation**.
This is already stronger than the UKI approach on IBM Cloud today, where dm-verity is
absent. The attestation step is tracked as the next deliverable after this image is
validated end-to-end.

### Q.7 Revert condition

IBM provides a mechanism to enroll a custom Secure Boot db certificate (plan option 2a in
`UKI_SECUREBOOT_COEXISTENCE_PLAN.md`). In that case: sign `verity.addon.efi` with our
cert, revert to the UKI kickstart, remove `inject_grub_cmdline()`, keep all other
deviations. The grub base image and kickstart remain available as a fallback.


---

## CIS: `cis-harden.sh` — CIS Level 1 Server safe-tier hardening (HARDENED=1 only)

**Upstream**: `confidential-devhub/coco-podvm-scripts` has no CIS hardening script or hook.

**Ours**: `scripts/coco/podvm/cis-harden.sh`, invoked from `patches/coco-components.sh` as an extra `virt-customize --run` after `install-uptycs.sh` only when `HARDENED=1` (fails loudly if the script is missing). Runs before the verity hash is computed, so all changes are covered by `roothash=`.

**What it does**: masks `fwupd.service`/`fwupd-refresh.service`/`fwupd-refresh.timer` (cannot be removed: `shim-x64 -> dbxtool -> fwupd`); sets login banners (`/etc/issue`, `/etc/issue.net`, `/etc/motd`); modprobe `install ... /bin/false` + blacklist for unused filesystems/protocols and disables bluetooth; disables core dumps; safe sysctl subset (no ip_forward, no rp_filter); cron file permissions; sshd drop-in (SSH stays enabled).

**Tiers (cumulative; `HARDENED=1..4`, read from `/tmp/cis-level` written by `coco-components.sh`)** — added so a validation failure is attributable to ONE tier, not 50 rules. Each tier is scanned (`cis-scan.sh`, OpenSCAP `cis_server_l1`) and run through `test-podvm.sh` before the next is added. Baselines: unhardened 169 pass/123 fail; tier 1 (first build) 237/55. Values are SSG's own (`oscap xccdf generate fix`), see Lesson 93.

| Tier | Change (all in `cis-harden.sh`) | Reason / risk it carries |
|---|---|---|
| 1 | fwupd masked; banners; 13 kernel modules blacklisted + bluetooth disabled AND masked; coredump off; IPv4/IPv6 sysctl subset; cron/at allow + perms; umask 027 (`/etc/login.defs`, `/etc/bashrc`, `/etc/profile`); `typeset -xr TMOUT=900` in `/etc/profile.d/tmout.sh`; journald persistent/no syslog fwd/64M cap, rsyslog disabled + `$FileCreateMode 0640`; sshd drop-in `00-cis.conf` (KeepAlive `ClientAliveCountMax 1`, LogLevel, MaxAuthTries, etc.) with dir 0700/files 0600; `/boot/grub2` and user init-file perms | Closes CIS L1 rules that cannot affect pod networking or login. Tier-1 first build mis-set TMOUT form, keepalive (3 vs 1), bluetooth (disabled not masked), sshd drop-in mode (0644) — fixed per SSG fix.sh. Package installs run before roothash, and go through `dnf_add`, which aborts if the install changes systemd/kernel-core/selinux-policy/dracut. |
| 2 | sudo drop-in (`use_pty`, `logfile=/var/log/sudo.log`, `timestamp_timeout=15`, `visudo -c`); authselect `local with-faillock with-pwhistory without-nullok`; pwquality (minlen 14, minclass 4, dictcheck, difok 2, maxrepeat/maxsequence 3, enforce_for_root), faillock (deny 5, unlock 900), pwhistory (remember 24); `pam_wheel use_uid group=sugroup` on `su` with empty group; `PermitRootLogin no` + `AllowUsers vpcuser` in `01-cis-access.conf`; PASS_MAX_DAYS 365, INACTIVE 45; crypto policy `DEFAULT:NO-SSHCBC:NO-SSHWEAKCIPHERS:NO-SSHWEAKMACS` | **Lockout risk**: PAM/sshd/sudo errors can lock out `vpcuser`, which `scripts/node-ssh-wrapper.sh` and scan agents use. `cis-harden.sh` asserts `vpcuser` exists and runs `sshd -t`/`authselect check`/`visudo -c` at build time. Crypto policy touches SSH only (module lines are `@SSH`) so TLS to Tenable/Uptycs/KBS is unchanged. Note: root SSH was never the working path on RHEL 10 images (login user is `vpcuser`, Lesson 81). |
| 3 | `/dev/shm` `nodev,nosuid,noexec` (fstab) and `/tmp` tmpfs `nodev,nosuid,noexec` (`tmp.mount` drop-in, enabled); AIDE installed, `/etc/aide.conf` audit-tool rules, baseline DB built pre-verity, daily `aide --check` cron; grub `user.cfg` with random pbkdf2 password (plaintext discarded; BLS entries remain `--unrestricted`, so headless boot never prompts); firewalld enabled with loopback in `trusted`, **15150/tcp asserted open** | **Highest runtime risk**: noexec `/tmp` breaks anything executing from `/tmp` (kata-agent/CDH/uptycs/luks-scratch paths must be verified by `test-podvm.sh`); firewalld must not block agent-protocol-forwarder (15150, opened by `podvm_maker.sh`); AIDE baseline will flag first-boot changes; grub password must be boot-tested (qemu) before upload. |
| 4 | `rp_filter=1` (all/default), IPv6 forwarding 0 (all/default) in `99-cis-net.conf` | `rp_filter` and forwarding can break pod networking inside the podvm (VXLAN/tun). **IPv4 forwarding is NOT changed** — proposed waiver (VM routes between pod netns and VXLAN); needs the setter identified first. |

**Proposed permanent waivers (not implemented, user to approve)** *(2026-11-20: `package_systemd-journal-remote_installed` is no longer a waiver, see the Tenable-driven additions below; the jr base fixes it)*: ~~`package_systemd-journal-remote_installed` (installing it upgrades systemd 257-23.el10_2.1 -> .2 and the guest then freezes at boot with "Failed to allocate manager object"; revisit by rebuilding the base with current systemd)~~,  `ensure_root_password_configured` (root is key-only/locked; a discarded password is an un-rotatable console credential on a VM with a serial console), IPv4 forwarding (functional requirement), path-scoped waiver for unowned/world-writable files created at runtime on the volatile overlay.

**Revert condition**: upstream provides CIS hardening, or Tenable scans pass without it.

**Related IBM fixes (idempotency) — NOT the real fix for the failed hardened builds**: `script-disk-mods.sh` (`elif ! id vpcuser`) and `install-uptycs.sh` STEP 10 (`[ -e X ] || [ -L X ]` instead of `[ -d X ]`, because `/etc/osquery` etc. are symlinks that dangle at build time so `-d` is false and `ln -s` failed with "File exists") were made re-runnable after hardened builds failed. Those failures were SYMPTOMS of running the overlay on a base that had ALREADY been overlaid and verity-sealed (`rhel10-2026101216.qcow2`). The real cause is the wrong base (see HANDOFF.md Session 30); a hardened build must start from a clean pre-overlay, pre-verity grub base. The guards are harmless and kept, but do not treat them as the fix.

### CIS: Tenable-driven additions (2026-11-19 / 2026-11-20) — every change, with its batch name

Source: Tenable "CIS Red Hat Enterprise Linux 10 v1.0.1 L1 Server" scan of `rhel10-hardened-2026111817` (16 FAILED). Evidence and finding numbers: `docs/TENABLE_CIS_AUDIT_FINDINGS_2026-11-19.md`. Each group is a "batch" in `cis-harden.sh` (`/tmp/cis-batches`; default `all`) so `rhel10/scripts/cis-batch-run.sh` can pin a regression to one group. Verified locally with `cis-tenable-check.sh` (re-runs Tenable's own commands and regexes, plus runtime-regression checks) and gate `[5e]` of `verify-qcow2.sh`.

| Batch | Finding(s) | Change in the image | Reason / risk |
|---|---|---|---|
| `cfg` | #13, #6, #7, #9, #4 | `/etc/cron.yearly` 700 root:root; `/etc/profile.d/60-default_umask.sh` (umask 027); `PASS_MAX_DAYS 90` + `chage -d today root` (root must not expire); `/root/bin`, `/root/.local/bin` created, `/usr/local/{sbin,bin}` `go-w`; pwquality `minlen = 15` (tier 2) | Plain config. The `chage -d` is needed because 90 days from an old image date would expire root. |
| `logs` | #3 | last step: every `/var/log` file `u-x,g-wx,o-rwx` (not lastlog/wtmp/btmp/README); `/etc/tmpfiles.d/cis-varlog.conf` for `/var/log/rhsm`; repeated by `coco-components.sh` after `subscription-manager unregister` | Build-time chmod cannot cover logs created at run time, hence tmpfiles.d. |
| `tmp` | #1 | `/tmp` line in `/etc/fstab` AND a real copy of `tmp.mount` in `/etc/systemd/system/` plus the drop-in with `size=2G` | With only the fstab line, `systemctl is-enabled tmp.mount` stopped returning `enabled` (dev-loop evidence, Lesson CIS-1). |
| `fw` | #10 | two rich rules in the `trusted` zone dropping packets with loopback source and non-loopback destination | Local services talk 127.0.0.1 to 127.0.0.1 and are not matched; verified by loopback TCP/ICMP checks. |
| `sha1` | #15 | `NO-SHA1.pmod` and `:NO-SHA1` in the crypto policy | Tenable awk returns nothing; `rpm -K`, `openssl dgst -sha256` checks pass. |
| `jlog` | #8, #14 | base must contain `systemd-journal-remote` (jr base; `[5e]` asserts same version-release as systemd); `systemd-journal-upload` enabled and active, `URL=http://127.0.0.1:19532`; our own unit `podvm-journal-sink.service` runs `systemd-journal-remote --listen-http=127.0.0.1:19532` and keeps `/var/log/journal/remote`; `systemd-journal-remote.socket` stays masked | **Logs do not leave the VM.** No collector is reachable from a pod VM subnet (findings doc Addenda 1-2). Sink runs as root because CIS 6.2.4.1 wants `*.journal` owned by root. |
| `rsys` | #5 | `/etc/rsyslog.d/90-cis-remote.conf`: `authpriv.*` `omfwd` to `127.0.0.1:514` only. **No `imtcp` module or input** (removed 2026-12-10: Tenable 6.2.3.7 failed on the loopback listener in `rhel10-hardened-2026112319`). **rsyslog stays DISABLED** (changed 2026-11-20, e9d788d) | First version enabled rsyslog; the OpenSCAP run (oscap1) then failed `ensure_journald_and_rsyslog_not_active_together` (CIS 6.2.1.4: exactly one logging system active). journald + journal-upload (`jlog`, #14) is the active one. Tenable #5 reads only the config file for an `omfwd` action, so the staged config satisfies it. Loopback only; not proven to forward, since the service is off. |
| `zone` | CIS 4.1.7 (WARNING row) | `ssh`, `cockpit`, `dhcpv6-client` removed from `/etc/firewalld/zones/public.xml` (sed; `firewall-offline-cmd --remove-service` fails with rc=2); 15150/tcp asserted still open | Hardened builds have sshd masked (`build-rhel10-overlay.sh` refuses `HARDENED` without `SSHD_SERVICE=false`). `cis-scan.sh` re-opens ssh at runtime in its throw-away overlay. |

Build chain change: hardened builds for this fix start from `rhel10-grub-base-jr-20261026.qcow2` (has `systemd-journal-remote`), not `rhel10-grub-base-20261026.qcow2`. Checked: `dnf` moves systemd and journal-remote together (257-23.el10_2.1 to 257-33.el10), no skew.

**Tooling changes (not in the image, but they decide whether an image is accepted):**
- `scripts/verify-qcow2.sh` gate `[5e]` (new): asserts each Tenable fix on the finished image, tier-aware, including that `systemd` and `systemd-journal-remote` have the same version-release (Lesson 94). Two probes were wrong at first (`bc` is not in the guest; firewalld writes `destination address=".." invert="True"`), fixed in `f6cb0de`.
- Boot mode default is now `grub` in `verify-qcow2.sh`, `helpers/rebuild-base-rhel10.sh` and `rhel10/scripts/patches/verity.sh` (was `uki`), `e1c8801`. RHEL 10 is always grub; UKI is RHEL 9 only (`--boot-mode uki`).
- `rhel10/scripts/cis-tenable-check.sh`, `cis-dev-loop.sh` (`CIS_BATCHES`, `CIS_TENABLE`, `CIS_SKIP_OSCAP`), `cis-batch-run.sh`, `cis-scan.sh` (runs `firewall-cmd --add-service=ssh` at runtime in its throw-away overlay only; it is not in the image).
- `scripts/get-serial-console.py` (EDR repo, not this repo): retries the console attach until the stream deadline instead of 6 x 5 s. Needed for `test-podvm.sh` test 9 to see early-boot lines on a new VSI.

**Images produced with these changes (2026-11-20):**
- Standard (SSH enabled, `HARDENED` unset): `rhel10-2026112016.qcow2`, built from the jr base, 29/29 verify gates, QEMU boot passed, used for the local dev-loops only. Not uploaded to IBM Cloud.
- Hardened (tier 4, SSH disabled and masked): `rhel10-hardened-2026112017.qcow2`, VSI image `podvm-candidate-rhel10-hardened-2026112017`, `r014-0627faf2-4fc4-4281-a625-7b9033fefd95`. Kernel `6.12.0-264.17.1.el10_3`. Verify 43/43, OpenSCAP CIS L1 294 pass / 2 fail (forwarding waiver), `test-podvm.sh hardened` 11/11 on IBM Cloud. Built on `f6cb0de`-era scripts; `[5e]` probe fixes and grub defaults landed after the build and were applied to the verify run only (no image content differs).

**Not changed, still open at the time of writing:** #12/#16 (IPv4 forwarding, set at runtime by `setup-nat-for-imds.sh` line 25), #2/#11 (kata runtime files under `/run/kata-containers`). See the findings doc.


### Pen test 22948 image fixes (2026-11-23, commit c7f6477) — IRM #166, #169

| Change | Where | Upstream does | We do | Why | Revert condition |
|---|---|---|---|---|---|
| `UMask=0077` drop-in `process-user-data.service.d/20-umask.conf` | `podvm_maker.sh` (all tiers) | `cloud-api-adaptor` `pkg/userdata/provision.go` calls `os.WriteFile(path, bytes, 0644)` (re-read at origin/main `0e687e789`, 2026-11-23: still 0644), so `/run/peerpod/apf.json` and `auth.json` are world-readable | Unit umask 0077 turns 0644 into 0600 | Pen test #166 items 3/4 | Upstream writes 0600 (then delete the drop-in and gate `[5f]` umask check) |
| mask `rhsmcertd`, `fwupd`, `fwupd-refresh.{service,timer}`, `bluetooth` in ALL tiers | `podvm_maker.sh` (`cis-harden.sh` still masks fwupd/bluetooth for hardened tiers; idempotent) | Leaves them enabled; `rhsmcertd` runs as root | Mask with `/dev/null` symlinks, build fails if any is not masked | Pen test #169 (root processes not needed on a VM) | A feature needs one of these units at runtime |
| gate `[5f]` in `verify-qcow2.sh` | `verify-qcow2.sh` | n/a | Fails if the umask drop-in is missing, if `/etc/pki/entitlement/*.pem` or `/etc/pki/consumer/key.pem` is baked in, or if any of the 5 units is not masked. Negative control on `rhel10-hardened-2026112017.qcow2` (no fix): drop-in missing, `rhsmcertd.service` unmasked, so the gate fails on it | Prove the fixes ship | n/a |
| `process-user-data.service.d/30-chmod-peerpod.conf`: `ExecStartPost=find /run/peerpod -maxdepth 1 -type f -exec chmod 0600` | `podvm_maker.sh` (all tiers) | cloud-init `write_files` writes `/run/peerpod/apf.json`, `auth.json`, `initdata` at 0644 in the init-network stage; `policy.rego` is a tmpfiles.d `C` copy that keeps its mode when process-user-data overwrites it | chmod 0600 after process-user-data (it is `After=cloud-init.service`) | MEASURED on `rhel10-2026112318` (c7f6477 build): the `UMask=0077` drop-in fixed only aa.toml, cdh.toml and initdata.digest; apf.json, auth.json, initdata, policy.rego stayed 0644 (`docs/CIS_MEASURED_FACTS_2026-11-23.md`). Pen test #166 | Upstream CAA/cloud-init write these 0600 |
| `cloud-final.service.d/30-entitlement-key-0600.conf`: `ExecStartPost=-find /etc/pki/entitlement ... -name '*-key.pem' -exec chmod 0600` | `podvm_maker.sh` (all tiers) | IBM Cloud vendor-data runs `subscription-manager register` in cloud-final; the key lands 0644 | chmod 0600 after cloud-final | MEASURED: `/etc/pki/entitlement/<serial>-key.pem` was 0644 at runtime on `rhel10-2026112318`; nothing is baked into the image (gate `[5f]` passes), the VSI registers at boot. Pen test #166 item 1 | IBM Cloud vendor-data stops registering, or subscription-manager writes 0600 |
| `provision-uptycs.sh`: `( umask 077; echo ... > /run/peerpod/uptycs.conf )` and `chmod 0600` | `ibm_cloud_rhel9/scripts/coco/podvm/provision-uptycs.sh` | n/a (IBM-only script) | write the file 0600 | The file holds `UPTYCS_SECRET`; measured 0644 on `rhel10-2026112318` | never (IBM-specific) |
| gate `[5f]` extended | `verify-qcow2.sh` | n/a | three more checks: the two chmod drop-ins exist and `provision-uptycs.sh` carries the 0600 chmod | Prove the second fix ships | n/a |




---

## P: Uptycs EDR install in `coco-components.sh` (RHEL 10 patch)

> Related, not Uptycs: the Nessus data disk service is tracked as **DES2**, and the payload version (`PAYLOAD_TAG`) as **DES3**, in "Deviation Exit Strategy" below.

**Upstream `coco-components.sh`**: single `virt-customize` with script-disk-mods, payload/pause/luks tarballs, `podvm_maker.sh`. No EDR.

**Ours** (`rhel10/scripts/patches/coco-components.sh`): adds `--copy-in` of `uptycs-complete.tar.gz`, `provision-uptycs.sh`, `uptycs-osquery.service` to `/tmp/` and `--run install-uptycs.sh` after `podvm_maker.sh`. Hard-fails before virt-customize if any of the four files is missing from `ARTIFACTS_FOLDER`.

**Staging**: `build-rhel10-overlay.sh` Step 2 copies `edr/uptycs-complete.tar.gz` (resolved symlink, produced by `scripts/openshift extract-uptycs`) and the three scripts into `coco-podvm-scripts/scripts/coco/podvm/` *after* the stale-tarball cleanup. Step 5e verifies binaries, cert, unit, enablement symlink, `/etc/osquery` symlink and `/UPTYCS_INSTALL_SUCCESS` in the finished QCOW2; Step 5c checks `/usr/bin/osqueryd` is `bin_t`.

**Why**: IBM requires Uptycs EDR on all peer pod VMs. Upstream has no hook for extra payloads.

**Revert condition**: never (IBM-specific). If upstream adds an extra-payload hook, move to that.


## Q-mount: `kata-agent.service.d/10-override.conf` — idempotent scratch mount guard (Lessons 55, 111)

Folded in from the former `rhel10-experimental/UPSTREAM_DEVIATIONS.md` (2026-12-14). Not the same as section Q above (grub boot mode).

### Files changed
- `scripts/coco/podvm/luks-scratch/etc/systemd/system/kata-agent.service.d/10-override.conf`
- `scripts/coco/podvm/podvm_maker.sh` (sed edit of the extracted drop-in + fallback heredoc)
- `scripts/coco/podvm/script-disk-mods.sh` (fallback heredoc)

**Upstream** (`coco-podvm-scripts` `origin/main`, fetched 2026-11-04):
```ini
ExecStartPre=sh -c '[ -b /dev/mapper/scratch ] && mount /dev/mapper/scratch /run/kata-containers'
```

**Ours:**
```ini
ExecStartPre=sh -c 'mkdir -p /run/kata-containers && [ -b /dev/mapper/scratch ] && (grep -q "^/dev/mapper/scratch /run/kata-containers " /proc/mounts || mount /dev/mapper/scratch /run/kata-containers)'
```

**Why we differ:**
1. *Idempotence (Lesson 55).* kata-agent has `Restart=on-failure`; on restart the unconditional `mount` fails with `already mounted` and the unit flaps. Upstream does not hit this because it does not restart the agent the way our drop-in does.
2. *The guard must be `/proc/mounts`, not `mountpoint -q` (Lesson 111).* The base images (RHEL 9 and RHEL 10) ship `run-kata\x2dcontainers.mount` (`What=/kata-containers Where=/run/kata-containers Type=none Options=bind`; upstream CAA ships the same file under `podvm/files/etc/systemd/system/`). `/run/kata-containers` is therefore **always** a mountpoint before this `ExecStartPre` runs, so a `mountpoint -q` guard is always true and the scratch mount is silently skipped. `/run/kata-containers` then shows the root volatile overlay and image-rs fails with `overlay: filesystem on .../upperdir not supported as upperdir` ("Failed to create bundle").
3. `mkdir -p` is redundant with `kata-agent.service`'s own `ExecStartPre=mkdir -p` and the bind unit; harmless, kept.

**Mount topology (verified live 2026-11-04, local qemu boots):**
- RHEL 9 (`main`, image `rhel97-2026110202`): scratch is mounted on `/kata-containers` (the bind **source**), guard `mountpoint -q /kata-containers`; `/run/kata-containers` shows scratch via the bind (write to `/run/kata-containers` grows `/dev/mapper/scratch`). This works and is intentionally NOT changed.
- RHEL 10 (`rhel10` branch): scratch is mounted directly on `/run/kata-containers` (matches upstream), stacked over the bind; `findmnt -no SOURCE /run/kata-containers` = `overlay[/kata-containers] /dev/mapper/scratch`; overlay mount with upperdir there succeeds.
- Both are correct; they are different spellings of the same effect. Do not "unify" without re-running the runtime check below.

**Required runtime invariant (not just unit text):** `findmnt -no SOURCE /run/kata-containers` must include `/dev/mapper/scratch`. Text-only assertions on the drop-in (what `build-rhel10-overlay.sh` and `podvm_maker.sh` can check) are necessary but NOT sufficient — Lesson 110's text passed every static gate and shipped a non-functional image.

**Revert condition:** Upstream makes the mount idempotent itself, or removes/changes the `run-kata\x2dcontainers.mount` bind unit. Re-check with `git -C ibm_cloud_rhel9/upstream-repos/coco-podvm-scripts fetch origin` before each audit.

---

## R / R-2 / S / T / O-6 — Session 40 completion notes (2026-11-05)

Folded in from the former `rhel10-experimental/UPSTREAM_DEVIATIONS.md` (2026-12-14). Summary-table rows for R, R-2, S, T, O-6 are above. S (grub boot mode) is described in section Q.

Upstream re-fetched 2026-11-05 (`coco-podvm-scripts` origin/main 9e9feb0): upstream `verity.sh` still uses `LUKS_MINIMAL_SPACE_MB=2500`, `resize_disk` rounds only to MiB, `SizeMinBytes=64M`/`SizeMaxBytes` on verity.conf, root.conf `SizeMaxBytes=${current_size}`; no scratch floor, no GiB rounding, no shrink, no grub mode, no CIS tooling. None of these deviations are fixed upstream; none reverted.

**O-6 / R-2 detail (Lesson 121).** What upstream does: scratch (`trusted_store`, opt-in) from whatever free space exists; disk sized in MiB. What we do: root|8 GiB gap|verity at disk end (verity placed last because root is pinned), disk rounded up to whole GiB, scratch floor 2 GiB. Why: on a boot volume 34 MiB bigger than the image, repart saw 2 free areas (8 GiB middle, 34 MiB tail) and best-fit chose the tail. Measured on the 0404 image: 8 GiB scratch at image size, 34 MiB at 11 GiB. **Not a revert of O-1**: O-1 was a cap (`SizeMaxBytes`) that caused ENOSPC; O-6 is a floor (`SizeMinBytes`) and no cap exists. Revert condition: repart gains a "largest free area" allocation policy, or verity is placed adjacent to root so only one free area can exist.

---

## Deviation Exit Strategy

Added 2026-11-16. Context and evidence: `docs/STORAGE_UPSTREAM_TRACKING.md`, `docs/STORAGE_TRACKING_INVESTIGATION_LOG_2026-11-16.md`. Draft upstream replies (not posted): `docs/STORAGE_RESPONSE_DRAFTS.md`.

**What this section is.** Each DES entry says how a deviation could end, or why it will not. Not every deviation will be removed, and the exits are not all the same kind. Each existing deviation entry carries a pointer ("see DES1").

**Exit types used below**
- **Align**: adopt the parent's current design and drop our delta.
- **Replace**: move to a different upstream mechanism.
- **Keep, harden**: stays IBM-specific. Reduce risk and re-check on a schedule.
- **Wait**: nothing to do until an upstream change lands.

**Known problem with the audit above.** Sections O-1 and O-2 quote CAA mkosi files as "upstream" (label `trusted_store`, `scratch-storage.service`, the scratch marker). Those belong to CAA's scratch feature, which CAA removed in #3356 (2026-10-05). The true parent of our `luks-scratch` is `confidential-devhub/coco-podvm-scripts` `scripts/coco/podvm/luks-scratch/` (Red Hat). The "Upstream" text in O-1 to O-5 has not been re-checked against those files. Treat the O-1..O-5 baselines as unverified until DES1 step 1 is done.

### DES1: `luks-scratch` (section O, rows O-1..O-5)

| | |
|---|---|
| **Exit type** | Align (primary), Replace (long term option) |
| **Our files** | `scripts/coco/podvm/luks-scratch/` (`format-scratch.sh`, `luks-scratch.service`, `kata-agent.service.d/10-override.conf`, `usr/lib/repart.d/30-scratch.conf`) |
| **True parent** | `confidential-devhub/coco-podvm-scripts` same path. RH `create-scratch.sh` uses `systemd-repart --key-file` with a temporary definition. Unit has `After=systemd-repart.service`. The drop-in mounts `/dev/mapper/scratch` on `/run/kata-containers` |
| **Upstream state** | CAA scratch removed (#3356). RH documents scratch as downstream-only: OSC #3232 and coco-podvm-scripts #319, both open. Fail-closed. Confidentiality only, no integrity |
| **Our differences to keep in mind** | The O-1 size cap is reverted, so we use all free space (RH reserves 2500 MiB at image build). O-3 swaps the KDF to pbkdf2/1000 and uses lazy mkfs. O-4 and O-5 change unit dependencies. `format-scratch.sh` scans `/dev/vda` and `/dev/sda` by position |

**Steps**
1. Re-audit O-1..O-5 against the RH files above. Rewrite the "Upstream" text of each entry, and drop any entry where RH already matches us. This is the first action and nothing else in DES1 depends on opinion until it is done.
2. Replace the `/dev/vda` / `/dev/sda` scan with a match on the partition label or the by-partuuid. #3297 passes customer volumes as `/dev/disk/by-id/virtio-*`, and a customer volume could take the position `format-scratch.sh` scans.
3. Watch OSC #3232 and coco-podvm-scripts #319. If RH merges a design that covers fail-closed, key handling and sizing, Align and delete our delta.
4. Long term option: adopt CDH `secure_mount` if guest-components gains persistent/ephemeral LUKS support (guest-components #1648, #1715, #1678). Not available on `main` today.

**Revert/exit condition.** O-3 is the one most likely to stay: it is a measured timing fix for IBM storage. Keep it unless RH's `create-scratch.sh` shows equal timings in our environment. Test with `test_scratch_backing` and the large-image-pull test in `scripts/test-podvm.sh`.

**Risk if we do nothing.** The audit drifts further from RH. A later RH change to the unit ordering could silently conflict with our drop-in.

### DES2: `podvm-nessus-disk` (not in the deviation table yet)

| | |
|---|---|
| **Exit type** | Keep (internal-only tool; low priority) |
| **Scope (user, 2026-11-16)** | Internal only. Used to launch an image and register it in Nessus. Not customer facing. If it breaks completely, that is acceptable as long as it does not break the rest of confidential containers |
| **Our files** | `scripts/coco/podvm/podvm-nessus-disk`, `podvm-nessus-disk.service`, `services/podvm-nessus-disk.service`; docs `docs/PODVM_NESSUS_DISK_SERVICE.md`, `docs/DMVERITY_AND_NESSUS_DISK_VALIDATION_2026-11-16.md` |
| **Upstream state** | No equivalent in RH `coco-podvm-scripts` or CAA. The disk comes from our own initdata flag |
| **Why it conflicts with upstream work** | It takes `/dev/vdb` by position. CAA #3297 attaches customer persistent volumes at instance create, also as virtio disks |

**The only requirement that matters for everyone else.** With the initdata flag absent, the service must do nothing. Read 2026-11-16: it exits 0 at the gate (script lines 45-48) before touching any disk. The unit orders itself `Before=kata-agent.service` but does not `Require` it, so a failure with the flag on leaves the unit failed and does not by itself stop kata-agent. Not checked: whether any other unit pulls it in.

**Steps (all low priority)**
1. Keep the boolean initdata gate. Do not add behavior that needs a CAA change.
2. Optional: match the disk by by-id or label instead of `vdb`. The collision with a customer volume (CAA #3297) only matters if a pod has both the Nessus flag and a customer PVC, which is not a supported use. The `blkid -p` guard refuses only already-formatted disks, so a blank disk at `vdb` would be formatted (read from the script, not tested).
3. Add a "flag absent: service is idle and `/opt` unchanged" check and a Nessus `/opt` case to `scripts/test-podvm.sh` so we notice if it ever stops being idle.

**Exit condition.** There is no upstream exit. Revisit if upstream provides a generic "extra disk with a role" mechanism.

### DES3: payload / CAA volume path (`PAYLOAD_TAG`)

| | |
|---|---|
| **Exit type** | Wait / Align. Priority: highest (dnwe's #3297 work is the first consumer of persistent volumes) |
| **Our setting (corrected 2026-11-16)** | `build-rhel10-overlay.sh` line 62: default `PODVM_BINARY` = `quay.io/redhat-user-workloads/ose-osc-tenant/osc-podvm-payload@sha256:5ddecbd46f55...` (v1.14, built 2026-09-30, `vcs-ref` `3c1e6dd4` in `openshift/cloud-api-adaptor` `osc-release`). `PAYLOAD_TAG=1.13.1` is used only if `PODVM_BINARY` is cleared. An earlier version of this entry wrongly said the default was 1.13.1 |
| **Verified payload contents** | At `3c1e6dd4`: #3037 passthrough present (`formatAndMount`, `cloudVolumeMountBase`). **Absent**: `findDataDiskByPath`, `cloud-provider` field in `apf.json`, IBM volume-attach code, `cdh_client`. Still ships upstream's `setup-scratch-storage`. Source: `scratch/logs/survey-payload-code.log` |
| **What #3297 needs from our image** | An agent-protocol-forwarder that has #3297 (reads `Device`, `cloud-provider`); udev producing `/dev/disk/by-id/virtio-*` for data disks; `mount`, `blkid`, `mkfs.ext4`/`mkfs.xfs`, `udevadm`, `lsblk` present; nothing else mounting or claiming the data disk before CAA's mount. See investigation log Batch 5 |
| **Newer refs** | `osc-release-v1.14` operator pin `bd819a99` and `devel` carry `cdh_client.go` (the LUKS code upstream reverted in #3416). Our current digest does **not**. #3297 and #3299 are in **no** OSC ref |

**Steps**
1. Done 2026-11-16: inspected the default payload (above). It cannot resolve #3297's by-id path.
2. Done 2026-11-16: dnwe's team does not use the RH payload's forwarder. `github.ibm.com/cdp/coco-podvm-image/forwarder/Dockerfile` builds upstream CAA **v0.23.0** and applies patches 0001/0002/0003/0008/0010 (0003 = #3297, 0002 = #3299). The matching host side is the `coco-cloud-api-adaptor` chart built with the same patches. Agree one combination to validate against: the cdp forwarder plus that adaptor. Clone is in `ibm_cloud_rhel9/upstream-repos/ibm-internal/` (tracker 5.1, Batches 8-10).
3. Get a forwarder with #3297 guest code. Options: (a) reuse the cdp `forwarder/patches` on v0.23.0 for a test-only build of `agent-protocol-forwarder` swapped into our image; (b) RH Konflux build of a newer `osc-release` that includes it. Do not ship a test binary. Note (a) carries `secureMount` (reverted upstream in #3416), see R7.
4. Run a PVC test on our image with that payload; add a PVC case to `scripts/test-podvm.sh`. Test version skew: new CAA with the current payload, and the reverse.
5. Do not move to a payload that carries `cdh_client` until R2 in `docs/STORAGE_RESPONSE_DRAFTS.md` is answered. **OSC 1.14 as it stands (2026-11-16) carries `cdh_client` and lacks #3297**, and no `v1.14.*` tag exists yet. The user is an OSC developer; OSC 1.14 is in code freeze (user, 2026-11-16). #3297, #3299 and the upstream #3416 revert are all upstream of Red Hat, so the post-1.14 rebase of `osc-release` onto upstream CAA should bring them in together and drop `cdh_client`. In 1.14 the IBM provider attaches nothing, so `cdh_client` is inert on IBM Cloud there. Mechanism (verified 2026-11-16, investigation log Batch 7): OSC merges upstream CAA **release tags** into `osc-release` (v0.21.1, v0.22.0, v0.23.0), then cherry-picks fixes. #3155 came in with v0.23.0. #3299, #3356, #3416 and #3297 are in no upstream tag yet (latest is v0.23.0, 2026-09-23). All four are merged on main, so the next tag (likely late Nov to Dec) contains them together. Check when that tag is cut and when OSC merges it: `cdh_client.go` absent, `findDataDiskByPath` present. It is only a problem if OSC cherry-picks #3297 alone or keeps #3155 as a downstream patch.

**Exit condition.** An OSC payload that contains #3297 and #3299 and not the reverted LUKS code.

### Review cadence

Re-check DES1-DES3 and the tracker whenever `PAYLOAD_TAG` changes, and at least monthly. Record each re-check in the change log of `docs/STORAGE_UPSTREAM_TRACKING.md`.

### DES4: generic initramfs with overlay.ko (dracut `hostonly=no`) — added 2026-11-18

| | |
|---|---|
| **Exit type** | Keep (our boot cmdline uses `systemd.volatile=overlay`; upstream does not) |
| **What upstream does** | `dnf update` inside the virt-customize appliance lets kernel-install run dracut in host-only mode |
| **What we do** | `rhel10/scripts/patches/coco-components.sh` writes `/etc/dracut.conf.d/91-podvm-generic.conf` (`hostonly=no`, `add_drivers+=" overlay "`) BEFORE the update, then runs `dracut -f --regenerate-all` AFTER it, before verity/roothash stamping |
| **Why** | rhel10-2026111814 booted to emergency mode in IBM Cloud: the host-only initramfs had no `overlay.ko`, so `systemd-volatile-root` failed in the initrd |
| **Gates** | `scripts/verify-qcow2.sh` asserts `overlay.ko` is in the initramfs and gate [7] boots the image in QEMU; `build-rhel10-overlay.sh` Step 5 fails the build if gate [7] did not report a passing boot |
| **Revert condition** | Drop the config if the cmdline stops using `systemd.volatile=overlay`, or if the initramfs is built outside the appliance |
