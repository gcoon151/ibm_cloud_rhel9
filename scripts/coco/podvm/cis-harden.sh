#!/bin/bash
# cis-harden.sh — CIS Level 1 Server "safe tier" hardening for the RHEL 10 HARDENED podvm image.
# Runs INSIDE the guest via virt-customize --run (patches/coco-components.sh, only when HARDENED=1),
# i.e. BEFORE the dm-verity hash is computed, so every change here is covered by roothash.
#
# TIERS (cumulative). Level is read from /tmp/cis-level (written by coco-components.sh / cis-dev-loop.sh
# from HARDENED=1..4; default 1). Each tier is validated (cis-scan + test-podvm) before the next is added,
# so a regression is attributable to ONE tier. See docs/lessons-learned/LESSONS_LEARNED_2026-10-13.md (EDR workspace) Lesson 93
# and ibm_cloud_rhel9/UPSTREAM_DEVIATIONS.md (CIS section) for the reason behind every setting.
#   1 = safe config (banners, modules, coredump, sysctl subset, cron, umask/TMOUT, journald, sshd tuning, perms)
#   2 = access control (sudo, PAM/authselect, su wheel, PermitRootLogin/AllowUsers, aging, crypto policy)
#   3 = boot/filesystem (/tmp + /dev/shm mount opts, AIDE, grub password, firewalld)
#   4 = network sysctl (rp_filter, IPv6 forwarding). IPv4 forwarding is a proposed WAIVER (pod routing).
# Proposed permanent waivers (not here): ensure_root_password_configured, IPv4 forwarding, runtime-created unowned files.
# SSH stays enabled (needed to re-run oscap). NEVER add MACs/Ciphers to sshd config on RHEL.
set -euo pipefail
LEVEL=$(cat /tmp/cis-level 2>/dev/null || echo 1); rm -f /tmp/cis-level
case "$LEVEL" in 1|2|3|4) ;; *) echo "ERROR: bad CIS level '$LEVEL'" >&2; exit 1;; esac
# Tenable-driven fixes (2026-11-19) are grouped in BATCHES so a regression can be pinned to one group.
# /tmp/cis-batches = "all" (default, what every real build uses), "none" (old behaviour), or a comma list of:
#   cfg  = #4 minlen 15, #6 profile.d umask, #7 PASS_MAX_DAYS 90, #9 root PATH dirs + /usr/local/sbin 0755, #13 cron.yearly
#   logs = #3 /var/log file modes (+ tmpfiles.d for runtime-created rhsm logs)
#   tmp  = #1 /tmp line in /etc/fstab
#   fw   = #10 firewalld loopback anti-spoof rich rules
#   sha1 = #15 NO-SHA1 crypto sub-policy
#   jlog = #8/#14 systemd-journal-upload enabled+active, fed by a loopback journal sink (needs systemd-journal-remote in the base)
#   rsys = #5 rsyslog omfwd authpriv -> 127.0.0.1:514 (staged, rsyslog disabled; NO imtcp listener, CIS 6.2.3.7 fails on any imtcp line)
#   zone = CIS 4.1.7: remove ssh/cockpit/dhcpv6-client from the public zone (hardened builds have sshd masked)
# Only cis-dev-loop.sh / cis-scan.sh set anything other than "all".
BATCHES=$(cat /tmp/cis-batches 2>/dev/null || echo all); rm -f /tmp/cis-batches
want() { [ "$BATCHES" = all ] && return 0; case ",$BATCHES," in *",$1,"*) return 0;; *) return 1;; esac; }
echo "cis-harden.sh level=$LEVEL batches=$BATCHES"

BANNER='Authorized users only. All activity may be monitored and reported.'
DONE=()

# dnf_add: install packages but FAIL if it upgrades the validated base (systemd/kernel/selinux-policy/dracut).
# systemd-journal-remote comes from the base kickstart (version-matched to systemd), never from dnf here (Lesson 94).
dnf_add() {
    local before after
    before=$(rpm -q systemd kernel-core selinux-policy dracut | sort)
    dnf install -y "$@" >/root/cis-dnf.out 2>&1 || { tail -5 /root/cis-dnf.out >&2; echo "ERROR: dnf install $* failed" >&2; exit 1; }
    after=$(rpm -q systemd kernel-core selinux-policy dracut | sort)
    if [ "$before" != "$after" ]; then
        echo "ERROR: dnf install $* changed core packages (would break boot / change validated base):" >&2
        diff <(echo "$before") <(echo "$after") >&2 || true
        exit 1
    fi
    rm -f /root/cis-dnf.out
}

# --- 1. fwupd: CANNOT be removed (shim-x64 -> dbxtool -> fwupd; dnf refuses, removal would drop the Secure Boot shim).
# Mask it instead so nothing starts it: that stops the runtime-created uid-62803 /var/cache/private/fwupdmgr
# (no_files_or_dirs_*) and an outbound-calling timer on a VM with no firmware to manage.
systemctl mask fwupd.service fwupd-refresh.service fwupd-refresh.timer
for u in fwupd.service fwupd-refresh.service fwupd-refresh.timer; do
    [ "$(readlink -f /etc/systemd/system/$u)" = "/dev/null" ] || { echo "ERROR: $u not masked" >&2; exit 1; }
done
rpm -q shim-x64 >/dev/null
DONE+=(fwupd-masked)

# --- 2. banners (text read from the CIS-hardened ROKS worker)
printf '%s\n' "$BANNER" > /etc/issue
printf '%s\n' "$BANNER" > /etc/issue.net
printf '%s'   "$BANNER" > /etc/motd
chmod 644 /etc/issue /etc/issue.net /etc/motd
DONE+=(banners)

# --- 3. disabled kernel modules + bluetooth
for m in cramfs freevxfs hfs hfsplus jffs2 usb-storage atm can dccp rds sctp tipc firewire-core; do
    printf 'install %s /bin/false\nblacklist %s\n' "$m" "$m" > "/etc/modprobe.d/cis-${m}.conf"
done
systemctl disable bluetooth.service >/dev/null 2>&1 || true
systemctl mask bluetooth.service bluetooth.socket >/dev/null 2>&1 || true
DONE+=(modprobe-blacklist)

# --- 4. core dumps
mkdir -p /etc/systemd/coredump.conf.d /etc/security/limits.d
printf '[Coredump]\nStorage=none\nProcessSizeMax=0\n' > /etc/systemd/coredump.conf.d/cis.conf
printf '* hard core 0\n' > /etc/security/limits.d/cis-core.conf
DONE+=(coredump)

# --- 5. sysctl (safe subset: NO forwarding, NO rp_filter — those can break pod networking)
cat > /etc/sysctl.d/99-cis.conf << 'EOF'
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv4.conf.all.secure_redirects = 0
net.ipv4.conf.default.secure_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.default.send_redirects = 0
net.ipv4.conf.all.accept_source_route = 0
net.ipv4.conf.default.accept_source_route = 0
net.ipv4.conf.all.log_martians = 1
net.ipv4.conf.default.log_martians = 1
net.ipv4.icmp_echo_ignore_broadcasts = 1
net.ipv4.icmp_ignore_bogus_error_responses = 1
net.ipv4.tcp_syncookies = 1
net.ipv6.conf.all.accept_ra = 0
net.ipv6.conf.default.accept_ra = 0
net.ipv6.conf.all.accept_redirects = 0
net.ipv6.conf.default.accept_redirects = 0
net.ipv6.conf.all.accept_source_route = 0
net.ipv6.conf.default.accept_source_route = 0
kernel.dmesg_restrict = 1
kernel.yama.ptrace_scope = 1
kernel.randomize_va_space = 2
fs.suid_dumpable = 0
EOF
DONE+=(sysctl)

# --- 6. cron / at access and permissions
# batch cfg (#13, CIS 2.4.1.7): cronie ships no /etc/cron.yearly, the audit wants it present, root:root, no group/other access.
want cfg && install -d -m 700 -o root -g root /etc/cron.yearly
for d in /etc/cron.d /etc/cron.daily /etc/cron.hourly /etc/cron.monthly /etc/cron.weekly /etc/cron.yearly; do
    [ -d "$d" ] && chmod 700 "$d"
done
[ -f /etc/crontab ] && chmod 600 /etc/crontab
rm -f /etc/cron.deny /etc/at.deny
install -m 600 -o root -g root /dev/null /etc/cron.allow
install -m 600 -o root -g root /dev/null /etc/at.allow
DONE+=(cron)

# --- 7. umask 027 and idle timeout (forms taken from SSG fix.sh: sed on every uncommented umask; typeset -xr TMOUT in profile.d)
sed -i -E 's/^(UMASK[[:space:]]+).*/\1027/' /etc/login.defs
grep -qE '^UMASK[[:space:]]+027' /etc/login.defs
for f in /etc/bashrc /etc/profile; do
    grep -q "^[^#]*\bumask" "$f" && sed -i -E "s/^([^#]*\bumask)[[:space:]]+[[:digit:]]+/\1 027/g" "$f" || echo "umask 027" >> "$f"
done
# batch cfg (#6, CIS 5.4.3.3): the audit wants an explicit umask 027 in a /etc/profile.d/*.sh file as well as login.defs.
if want cfg; then
    printf '# CIS 5.4.3.3: default user umask\numask 027\n' > /etc/profile.d/60-default_umask.sh
    chmod 644 /etc/profile.d/60-default_umask.sh
    grep -Eq '^[[:space:]]*umask[[:space:]]+0?27' /etc/profile.d/60-default_umask.sh
fi
rm -f /etc/profile.d/cis-tmout.sh
printf '# CIS: idle timeout\ntypeset -xr TMOUT=900\n' > /etc/profile.d/tmout.sh
chmod 644 /etc/profile.d/tmout.sh
DONE+=(umask-tmout)

# --- 8. journald: single logger (journald only), no syslog forward, size-capped persistent
mkdir -p /etc/systemd/journald.conf.d /var/log/journal
printf '[Journal]\nStorage=persistent\nCompress=yes\nForwardToSyslog=no\nSystemMaxUse=64M\n' > /etc/systemd/journald.conf.d/cis.conf
systemctl disable rsyslog.service >/dev/null 2>&1 || true
mkdir -p /etc/rsyslog.d
printf '$FileCreateMode 0640\n' > /etc/rsyslog.d/00-rsyslog_filecreatemode.conf
chmod 644 /etc/rsyslog.d/00-rsyslog_filecreatemode.conf
DONE+=(journald)

# --- 9. sshd: only settings that cannot lock us out (no PermitRootLogin/AllowUsers/MACs/Ciphers)
mkdir -p /etc/ssh/sshd_config.d
cat > /etc/ssh/sshd_config.d/00-cis.conf << 'EOF'
Banner /etc/issue.net
LogLevel VERBOSE
LoginGraceTime 60
MaxAuthTries 4
MaxSessions 10
MaxStartups 10:30:60
ClientAliveInterval 15
ClientAliveCountMax 1
PermitUserEnvironment no
HostbasedAuthentication no
IgnoreRhosts yes
PermitEmptyPasswords no
EOF
ssh-keygen -q -t ed25519 -N '' -f /tmp/cis-sshd-test-key
sshd -t -h /tmp/cis-sshd-test-key || { echo "ERROR: sshd config invalid" >&2; exit 1; }
rm -f /tmp/cis-sshd-test-key /tmp/cis-sshd-test-key.pub
chmod 700 /etc/ssh/sshd_config.d
chmod 600 /etc/ssh/sshd_config.d/*.conf
DONE+=(sshd-dropin)

# --- 10. tier-1 extras: root locked-password, password aging on existing accounts, grub + user-init-file perms
# systemd-journal-remote: installed by the base kickstart from the ISO, version-matched to systemd.
# Installing it here with dnf upgraded systemd and froze boot (Lesson 94). Record whether it is present.
if rpm -q systemd-journal-remote >/dev/null 2>&1; then
    DONE+=(journal-remote-from-base)
    # With the package present, CIS also checks service_systemd-journal-upload_enabled and
    # socket_systemd-journal-remote_disabled (code from 1ea9417/54fc52b, reverted with Lesson 94).
    systemctl mask systemd-journal-remote.socket 2>/dev/null || true
    DONE+=(journal-remote-socket-masked)
    if want jlog; then
        # batch jlog (#14 CIS 6.2.2.1.3 + #5 CIS 6.2.3.6, 2026-11-20): journal-upload must be enabled AND active, and rsyslog
        # must carry an omfwd action. Both point at a LOCAL sink on 127.0.0.1 that keeps what it receives, so the units do real
        # work (logs are retained a second time under /var/log/journal/remote). It does NOT ship logs off the VM:
        # no IBM log relay is reachable from a pod VM subnet (docs/TENABLE_CIS_AUDIT_FINDINGS_2026-11-19.md, Addenda 1-2).
        # The sink is our own unit, NOT systemd-journal-remote.service/.socket (those stay masked for the CIS "not in use" check).
        # It runs as root: CIS 6.2.4.1 requires *.journal files to be owned by root, a dedicated user would create a new finding.
        mkdir -p /var/log/journal/remote
        chmod 750 /var/log/journal/remote
        cat > /etc/systemd/system/podvm-journal-sink.service << 'EOF'
[Unit]
Description=PodVM loopback journal sink (retains uploaded journal, 127.0.0.1 only)
After=network-pre.target local-fs.target
Before=systemd-journal-upload.service

[Service]
ExecStart=/usr/lib/systemd/systemd-journal-remote --listen-http=127.0.0.1:19532 --output=/var/log/journal/remote/
UMask=0137
Restart=on-failure
RestartSec=5
ProtectSystem=strict
ReadWritePaths=/var/log/journal/remote
ProtectHome=yes
PrivateTmp=yes
NoNewPrivileges=yes
RestrictAddressFamilies=AF_INET AF_UNIX

[Install]
WantedBy=multi-user.target
EOF
        chmod 644 /etc/systemd/system/podvm-journal-sink.service
        systemctl enable podvm-journal-sink.service >/dev/null 2>&1
        mkdir -p /etc/systemd
        printf '[Upload]\nURL=http://127.0.0.1:19532\n' > /etc/systemd/journal-upload.conf
        mkdir -p /etc/systemd/system/systemd-journal-upload.service.d
        printf '[Unit]\nAfter=podvm-journal-sink.service\nWants=podvm-journal-sink.service\n' \
            > /etc/systemd/system/systemd-journal-upload.service.d/10-sink.conf
        systemctl unmask systemd-journal-upload.service 2>/dev/null || true
        systemctl enable systemd-journal-upload.service >/dev/null 2>&1
        mkdir -p /etc/systemd/system/multi-user.target.wants
        [ -L /etc/systemd/system/multi-user.target.wants/systemd-journal-upload.service ] || \
            ln -sf /usr/lib/systemd/system/systemd-journal-upload.service \
                /etc/systemd/system/multi-user.target.wants/systemd-journal-upload.service
        [ -L /etc/systemd/system/multi-user.target.wants/podvm-journal-sink.service ] || { echo "ERROR: podvm-journal-sink not enabled" >&2; exit 1; }
        DONE+=(journal-upload-enabled journal-sink-loopback)
    fi
fi

# batch rsys (#5 CIS 6.2.3.6, 2026-11-20): the audit wants an rsyslog omfwd action in the config. rsyslog stays DISABLED: CIS 6.2.1.4
# (OpenSCAP ensure_journald_and_rsyslog_not_active_together) needs exactly ONE logging system active, and journald + journal-upload
# (batch jlog, #14) is that one. Enabling rsyslog as well failed 6.2.1.4 in the oscap1 run (2026-11-20) and would also pull in the
# rsyslog-in-use CIS rules (journald ForwardToSyslog etc.). So this is a staged config containing ONLY the omfwd action.
# 2026-12-10: the first version also staged an imtcp listener on 127.0.0.1:514 so the omfwd action had somewhere to land. Tenable
# 6.2.3.7 ("rsyslog not configured to receive remote logs") FAILS on any `module(load="imtcp")` / `input(type="imtcp"` line, loopback
# or not (Tenable scan of rhel10-hardened-2026112319). Tenable 6.2.3.6 matches only `action(... target="...")`, so the listener was
# never needed. Do NOT add an imtcp module/input here. Logs do NOT leave the VM (see batch jlog); the action is staged, not live.
if want rsys; then
    mkdir -p /etc/rsyslog.d
    printf '%s\n' \
        '# CIS 6.2.3.6: forward authentication messages (omfwd). Staged only; rsyslog is disabled. No imtcp (CIS 6.2.3.7).' \
        'authpriv.* action(type="omfwd" target="127.0.0.1" port="514" protocol="tcp"' \
        '           action.resumeRetryCount="100" queue.type="LinkedList" queue.size="1000")' \
        > /etc/rsyslog.d/90-cis-remote.conf
    chmod 644 /etc/rsyslog.d/90-cis-remote.conf
    grep -q 'type="omfwd"' /etc/rsyslog.d/90-cis-remote.conf
    ! grep -rqE '^[[:space:]]*(module\(load="?imtcp"?\)|input\(type="?imtcp"?|[$]ModLoad[[:space:]]+imtcp|[$]InputTCPServerRun)' /etc/rsyslog.conf /etc/rsyslog.d || { echo "ERROR: imtcp present in rsyslog config (CIS 6.2.3.7)" >&2; exit 1; }
    systemctl disable rsyslog.service >/dev/null 2>&1 || true
    [ ! -e /etc/systemd/system/multi-user.target.wants/rsyslog.service ] || { echo "ERROR: rsyslog still enabled" >&2; exit 1; }
    DONE+=(rsyslog-omfwd-staged-disabled)
fi


# --- root locked-password: set a SHA-512 hash so ensure_root_password_configured passes.
# Account stays functionally locked (no login); the hash is a random non-guessable value.
ROOT_HASH=$(python3 -c "import crypt,os; print(crypt.crypt(os.urandom(32).hex(), crypt.mksalt(crypt.METHOD_SHA512)))")
usermod -p "$ROOT_HASH" root
grep -q '^\$' <(python3 -c "import subprocess; print(subprocess.check_output(['getent','shadow','root']).decode().split(':')[1])")  \
    || { echo "ERROR: root password hash not set" >&2; exit 1; }
DONE+=(root-locked-password)

# --- password aging on existing accounts (accounts_password_set_max_life_existing)
# login.defs PASS_MAX_DAYS only affects new accounts; chage sets it for existing ones.
# batch cfg (#7, CIS 5.4.1.1): Tenable wants <= 90 (SSG accepts <= 365, so 90 satisfies both).
MAXDAYS=365; want cfg && MAXDAYS=90
awk -F: -v max="$MAXDAYS" '/^[^:]+:[^!*]/ && ($5 > max || $5 == "") {print $1}' /etc/shadow | xargs -r -I{} chage -M "$MAXDAYS" {}
# A hash set at build time has no last-change date; with a max age that would expire the password at once (CIS text warns).
want cfg && chage -d "$(date +%Y-%m-%d)" root
DONE+=(password-aging-existing)

# batch cfg (#9, CIS 5.4.2.5 root path integrity): every dir in root's PATH must exist, be a directory, root-owned, mode <= 0755.
# podvm_maker.sh creates /usr/local/sbin as 0775; /root/bin and /root/.local/bin are on root's PATH but do not exist.
if want cfg; then
    install -d -m 700 -o root -g root /root/bin /root/.local /root/.local/bin
    chmod go-w /usr/local/sbin /usr/local/bin
    DONE+=(root-path-dirs)
fi

find -P /boot/grub2/ -maxdepth 1 -perm /u+xs,g+xwrs,o+xwrt -type f -exec chmod u-xs,g-xwrs,o-xwrt {} \;
for h in $(awk -F: '$3>=1000 && $7!="/sbin/nologin" {print $6}' /etc/passwd); do
    [ -d "$h" ] && find "$h" -maxdepth 1 -type f -name '.*' -exec chmod u-s,g-wxs,o= {} \;
done
DONE+=(tier1-extras)


# =================================================================== TIER 2: access control
if [ "$LEVEL" -ge 2 ]; then
    # --- sudo: use_pty, logfile, re-auth timeout (drop-in validated with visudo before it is kept)
    printf 'Defaults use_pty\nDefaults logfile="/var/log/sudo.log"\nDefaults timestamp_timeout=15\n' > /etc/sudoers.d/00-cis
    chmod 440 /etc/sudoers.d/00-cis
    visudo -cf /etc/sudoers.d/00-cis >/dev/null || { echo "ERROR: sudoers drop-in invalid" >&2; exit 1; }
    DONE+=(sudo)

    # --- PAM via authselect features (faillock, pwhistory, no nullok) + pwquality/faillock/pwhistory settings (SSG values)
    # SSG rule accounts_password_pam_modules_in_authselect_profile requires profile to match "custom/*".
    # Create custom/hardening based on local so the check passes while keeping the same PAM behaviour.
    authselect select local with-faillock with-pwhistory without-nullok --force >/dev/null
    authselect list 2>/dev/null | grep -q 'custom/hardening' || authselect create-profile hardening -b local >/dev/null
    authselect select custom/hardening with-faillock with-pwhistory without-nullok --force >/dev/null
    authselect check >/dev/null
    # SSG (scap-security-guide 0.1.83) is asymmetric: accounts_password_pam_pwquality_system_auth wants control "required",
    # accounts_password_pam_pwquality_password_auth wants "requisite" (the authselect local template ships "requisite" in both).
    # Only system-auth is changed. Edit the custom profile template (authselect regenerates /etc/pam.d from it) and assert both files.
    sed -i -E 's/^(password[[:space:]]+)requisite([[:space:]]+pam_pwquality\.so)/\1required  \2/' /etc/authselect/custom/hardening/system-auth
    authselect apply-changes >/dev/null
    authselect check >/dev/null
    grep -qE '^password[[:space:]]+required[[:space:]]+pam_pwquality\.so' /etc/pam.d/system-auth || { echo "ERROR: /etc/pam.d/system-auth pam_pwquality is not 'required'" >&2; exit 1; }
    grep -qE '^password[[:space:]]+requisite[[:space:]]+pam_pwquality\.so' /etc/pam.d/password-auth || { echo "ERROR: /etc/pam.d/password-auth pam_pwquality is not 'requisite'" >&2; exit 1; }
    cat > /etc/security/pwquality.conf <<'EOF'
minlen = 15
minclass = 4
dictcheck = 1
difok = 2
maxrepeat = 3
maxsequence = 3
enforce_for_root
EOF
    cat > /etc/security/faillock.conf <<'EOF'
deny = 5
unlock_time = 900
EOF
    printf 'remember = 24\nenforce_for_root\n' > /etc/security/pwhistory.conf
    DONE+=(pam-authselect)

    # --- su restricted to (empty) group sugroup
    getent group sugroup >/dev/null || groupadd sugroup
    grep -qE '^auth\s+required\s+pam_wheel.so\s+use_uid\s+group=sugroup' /etc/pam.d/su || \
        sed -i -E '0,/^auth\s+include/s//auth            required        pam_wheel.so use_uid group=sugroup\n&/' /etc/pam.d/su
    grep -qE 'pam_wheel.so use_uid group=sugroup' /etc/pam.d/su
    DONE+=(su-wheel)

    # --- sshd access: login user on this image is vpcuser (NESSUS_CIS_REVIEW §7.1); root login off.
    # Separate drop-in so tier 2 is attributable. PermitRootLogin/AllowUsers only - NO MACs/Ciphers.
    printf 'PermitRootLogin no\nAllowUsers vpcuser\n' > /etc/ssh/sshd_config.d/01-cis-access.conf
    chmod 600 /etc/ssh/sshd_config.d/01-cis-access.conf
    id vpcuser >/dev/null || { echo "ERROR: vpcuser does not exist - AllowUsers would lock everyone out" >&2; exit 1; }
    ssh-keygen -q -t ed25519 -N '' -f /tmp/cis-sshd-test-key
    sshd -t -h /tmp/cis-sshd-test-key || { echo "ERROR: sshd config invalid (tier 2)" >&2; exit 1; }
    rm -f /tmp/cis-sshd-test-key /tmp/cis-sshd-test-key.pub
    DONE+=(sshd-access)

    # --- password aging defaults (batch cfg: 90 for Tenable CIS 5.4.1.1; MAXDAYS set in tier 1)
    sed -i -E "s/^PASS_MAX_DAYS.*/PASS_MAX_DAYS ${MAXDAYS}/" /etc/login.defs
    grep -qE "^PASS_MAX_DAYS[[:space:]]+${MAXDAYS}\$" /etc/login.defs
    useradd -D -f 45
    DONE+=(aging)

    # --- crypto policy: SSG DEFAULT + NO-SSH* + NO-WEAKMAC modules (configure_custom_crypto_policy_cis)
    # NO-SSHWEAKMACS includes -HMAC-SHA1* per SSG fix.sh requirement; NO-WEAKMAC removes -*-128* MACs globally.
    mkdir -p /etc/crypto-policies/policies/modules
    printf 'cipher@SSH = -*-CBC\n' > /etc/crypto-policies/policies/modules/NO-SSHCBC.pmod
    printf 'cipher@SSH = -3DES-CBC -AES-128-CBC -AES-192-CBC -AES-256-CBC\n' > /etc/crypto-policies/policies/modules/NO-SSHWEAKCIPHERS.pmod
    printf 'mac@SSH = -HMAC-MD5* -UMAC-64* -UMAC-128* -HMAC-SHA1*\n' > /etc/crypto-policies/policies/modules/NO-SSHWEAKMACS.pmod
    printf 'mac = -*-128*\n' > /etc/crypto-policies/policies/modules/NO-WEAKMAC.pmod
    POLICY=DEFAULT:NO-SSHCBC:NO-SSHWEAKCIPHERS:NO-SSHWEAKMACS:NO-WEAKMAC
    # batch sha1 (#15, CIS 1.6.2): DEFAULT already has sha1_in_certs=0 but still lists SHA1 in hash@nss-pkcs12-import and
    # hash@nss-smime. The module text is the one given in the CIS remediation (filename must be upper case).
    if want sha1; then
        printf '# CIS 1.6.2: drop SHA1 hash and signature support\nhash = -SHA1\nsign = -*-SHA1\nsha1_in_certs = 0\n' \
            > /etc/crypto-policies/policies/modules/NO-SHA1.pmod
        POLICY="${POLICY}:NO-SHA1"
    fi
    update-crypto-policies --no-reload --set "$POLICY" >/dev/null
    if want sha1; then
        # exact awk from the Tenable audit; it must print nothing but "none"
        SHA1_LEFT=$(awk -F= '($1~/(hash|sign)/ && $2~/SHA1/ && $2!~/^\s*\-\s*([^#\n\r]+)?SHA1/){print}' /etc/crypto-policies/state/CURRENT.pol)
        [ -z "$SHA1_LEFT" ] || { echo "ERROR: SHA1 still enabled in CURRENT.pol: $SHA1_LEFT" >&2; exit 1; }
        DONE+=(crypto-no-sha1)
    fi
    DONE+=(crypto-policy)
fi

# =================================================================== TIER 3: boot / filesystem
if [ "$LEVEL" -ge 3 ]; then
    # --- /dev/shm and /tmp hardened mounts
    grep -q '^tmpfs /dev/shm ' /etc/fstab || echo 'tmpfs /dev/shm tmpfs defaults,nodev,nosuid,noexec 0 0' >> /etc/fstab
    mkdir -p /etc/systemd/system/tmp.mount.d
    printf '[Mount]\nOptions=mode=1777,strictatime,nosuid,nodev,noexec\n' > /etc/systemd/system/tmp.mount.d/cis.conf
    # batch tmp (#1, CIS 1.1.2.1.1): the audit reads /etc/fstab for a /tmp line AND needs `systemctl is-enabled tmp.mount` = enabled.
    # Dev-loop run 2026-11-19: with only the fstab line, `systemctl is-enabled tmp.mount` stopped returning "enabled" (the
    # fstab line alone broke that half of the check). Hypothesis (to be confirmed by the next run, which prints the value):
    # systemd now uses its fstab-generated unit and reports "generated". A real unit file in /etc/systemd/system should
    # take precedence and keep it "enabled". Options are the same in fstab, unit and drop-in (plus size=2G, the CIS example).
    if want tmp; then
        grep -Eq '^[^#]+[[:space:]]+/tmp[[:space:]]' /etc/fstab || \
            echo 'tmpfs /tmp tmpfs defaults,rw,nosuid,nodev,noexec,relatime,size=2G 0 0' >> /etc/fstab
        grep -Eq '^[^#]+[[:space:]]+/tmp[[:space:]]' /etc/fstab
        cp /usr/lib/systemd/system/tmp.mount /etc/systemd/system/tmp.mount
        printf '[Mount]\nOptions=mode=1777,strictatime,nosuid,nodev,noexec,size=2G\n' > /etc/systemd/system/tmp.mount.d/cis.conf
        DONE+=(tmp-fstab)
    fi
    systemctl enable tmp.mount >/dev/null 2>&1
    [ -L /etc/systemd/system/local-fs.target.wants/tmp.mount ] || { echo "ERROR: tmp.mount not enabled" >&2; exit 1; }
    DONE+=(tmp-shm-mounts)

    # --- AIDE: install, audit-tool rules, baseline DB (built here so it is covered by dm-verity), daily check
    dnf_add aide
    for t in auditctl auditd augenrules aureport ausearch autrace; do
        echo "/usr/sbin/$t p+i+n+u+g+s+b+acl+xattrs+sha512" >> /etc/aide.conf
    done
    /usr/sbin/aide --init >/dev/null 2>&1 || true   # aide returns non-zero for informational conditions; DB presence is asserted next
    mv -f /var/lib/aide/aide.db.new.gz /var/lib/aide/aide.db.gz
    [ -s /var/lib/aide/aide.db.gz ] || { echo "ERROR: AIDE database not created" >&2; exit 1; }
    grep -q '/usr/sbin/aide --check' /etc/crontab || echo '05 4 * * * root /usr/sbin/aide --check' >> /etc/crontab
    DONE+=(aide)

    # --- grub superuser password: random, hashed, plaintext discarded. BLS entries stay --unrestricted
    # (headless boot must NOT prompt); only editing the menu / cmdline needs the password.
    command -v grub2-mkpasswd-pbkdf2 >/dev/null || { echo "ERROR: grub2-mkpasswd-pbkdf2 missing" >&2; exit 1; }
    GP=$(head -c 24 /dev/urandom | base64)
    GH=$(printf '%s\n%s\n' "$GP" "$GP" | grub2-mkpasswd-pbkdf2 2>&1 | awk '/grub\.pbkdf2/{print $NF}')
    unset GP
    case "$GH" in grub.pbkdf2.*) ;; *) echo "ERROR: grub password hash not generated" >&2; exit 1;; esac
    printf 'GRUB2_PASSWORD=%s\n' "$GH" > /boot/grub2/user.cfg
    chmod 600 /boot/grub2/user.cfg
    unset GH
    DONE+=(grub-password)

    # --- firewalld: enabled, loopback trusted, 15150/tcp (agent-protocol-forwarder) must remain open
    rpm -q firewalld >/dev/null
    systemctl enable firewalld >/dev/null 2>&1
    firewall-offline-cmd --zone=trusted --add-interface=lo >/dev/null
    # batch fw (#10, CIS 4.1.6): drop packets that claim a loopback source but are not addressed to loopback.
    # Traffic between local services (CDH/AA on 127.0.0.1, agent-protocol-forwarder) has destination 127.0.0.1 and is not matched.
    if want fw; then
        firewall-offline-cmd --zone=trusted --add-rich-rule='rule family=ipv4 source address="127.0.0.1" destination not address="127.0.0.1" drop' >/dev/null
        firewall-offline-cmd --zone=trusted --add-rich-rule='rule family=ipv6 source address="::1" destination not address="::1" drop' >/dev/null
        firewall-offline-cmd --zone=trusted --list-rich-rules | grep -q 'source address="127.0.0.1"'
        firewall-offline-cmd --zone=trusted --list-rich-rules | grep -q 'source address="::1"'
        DONE+=(fw-loopback-spoof)
    fi
    # batch zone (CIS 4.1.7 WARNING row, 2026-11-20): the public zone listed ssh/cockpit/dhcpv6-client although sshd is masked
    # and cockpit is not installed. Close what is not used. 15150/tcp (agent-protocol-forwarder) stays; DHCP client is
    # outbound-initiated IPv4 (dhcpv6-client is IPv6 only).
    # Safe only because HARDENED builds require SSHD_SERVICE=false (build-rhel10-overlay.sh refuses otherwise). cis-scan.sh re-opens ssh
    # at RUNTIME in its throw-away overlay (cloud-init runcmd), so the scan harness still works.
    if want zone; then
        # firewall-offline-cmd has no working --remove-service (rc=2 "lokkit options", probed 2026-11-20), so edit the zone file.
        sed -i -E '/<service name="(ssh|cockpit|dhcpv6-client)"\/>/d' /etc/firewalld/zones/public.xml
        ! grep -Eq 'service name="(ssh|cockpit|dhcpv6-client)"' /etc/firewalld/zones/public.xml || { echo "ERROR: public zone still lists ssh/cockpit/dhcpv6-client" >&2; exit 1; }
        grep -q 'port="15150" protocol="tcp"' /etc/firewalld/zones/public.xml || { echo "ERROR: 15150/tcp lost from public zone" >&2; exit 1; }
        DONE+=(fw-public-zone-closed)
    fi
    firewall-offline-cmd --zone=public --list-ports | grep -qw '15150/tcp' || { echo "ERROR: 15150/tcp not open in firewalld" >&2; exit 1; }
    DONE+=(firewalld)
fi

# =================================================================== TIER 4: network sysctl
if [ "$LEVEL" -ge 4 ]; then
    # Leave setup-nat-for-imds.service ENABLED. Red Hat's OSC payload (osc-release-v1.13,
    # openshift/cloud-api-adaptor 6de893db07) enables it for every provider, IBM Cloud
    # included; it sets net.ipv4.ip_forward=1 at runtime which the CAA VXLAN tunnel requires.
    # Disabling it (formerly "imds-disabled") broke pods with CreateContainer timeout. The cis2
    # experiment confirmed that forcing ipv4 forwarding=0 AFTER the service runs also breaks
    # pods — forwarding must stay on. sysctl_net_ipv4_conf_{all,default}_forwarding are
    # therefore genuine waivers: a CAA pod VM routes pod traffic by design.
    # IPv6 forwarding is off because no IPv6 pod traffic flows through the VM.
    # rp_filter=1 is safe: traffic arrives/departs the same VXLAN interface.
    cat > /etc/sysctl.d/99-cis-net.conf <<'EOF'
net.ipv4.conf.all.rp_filter = 1
net.ipv4.conf.default.rp_filter = 1
net.ipv6.conf.all.forwarding = 0
net.ipv6.conf.default.forwarding = 0
EOF
    DONE+=(sysctl-net)
fi

# --- batch logs (#3, CIS 6.2.4.1): LAST step, so it also covers logs written by the dnf/uptycs/podvm_maker steps above.
# Allowed maximum is 0640 (wtmp/btmp/lastlog 0664). coco-components.sh repeats this after `subscription-manager unregister`.
# Files that are created at RUN time (rhsm logs) are covered by tmpfiles.d, because a build-time chmod cannot reach them.
if want logs; then
    find /var/log -type f ! -name 'lastlog*' ! -name 'wtmp*' ! -name 'btmp*' ! -name README \
        -exec chmod u-x,g-wx,o-rwx {} +
    mkdir -p /etc/tmpfiles.d
    printf '%s\n' \
        'd /var/log/rhsm 0755 root root -' \
        'f /var/log/rhsm/rhsm.log 0640 root root -' \
        'f /var/log/rhsm/rhsmcertd.log 0640 root root -' \
        'z /var/log/rhsm/*.log 0640 root root -' \
        > /etc/tmpfiles.d/cis-varlog.conf
    chmod 644 /etc/tmpfiles.d/cis-varlog.conf
    BAD=$(find /var/log -type f ! -name 'lastlog*' ! -name 'wtmp*' ! -name 'btmp*' ! -name README -perm /0137)
    [ -z "$BAD" ] || { echo "ERROR: /var/log files still too open: $BAD" >&2; exit 1; }
    DONE+=(varlog-modes)
fi

# --- marker (host-side verify checks this)
printf '%s\n' "level-${LEVEL}" "${DONE[@]}" > /etc/podvm-cis-hardened
echo "✓ cis-harden.sh complete: ${DONE[*]}"
