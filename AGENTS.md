# Contributor and agent guidance

## Scope and file map

Before editing, read the [warning](README.md),
[owner memo](README.md#memo-for-the-owner), [historical baseline](BASELINE.md),
and [CI coverage and limits](tests/ci/README.md).

| Entry point | Scope |
| --- | --- |
| [vps-bootstrap-ubuntu24.sh](vps-bootstrap-ubuntu24.sh) | Stable single-file installer for Ubuntu Server 24.04 LTS (noble) and 26.04 LTS (resolute). Keep its name and keep test machinery outside it. |
| [update-sshid](update-sshid) | Standalone SSH keys and hardening menu for those Ubuntu releases and Debian 13 (trixie). Debian support applies only here. |
| [openwrt/passwall2-apk-repo.sh](openwrt/passwall2-apk-repo.sh) | Independent PassWall2 manager for OpenWrt 25.12.x, APK 3 and BusyBox ash. Follow the [OpenWrt guide](openwrt/README.md). |

The bootstrap requires root, live systemd and OpenSSH service/socket listeners,
kernel and networking facilities, and network access for APT, public keys and
services. CI exercises amd64 Cloud Images. Preserve the exact OS gate and
absence of an architecture gate.

Run integration only in the existing disposable QEMU guests. Never run the
installer on the development host. A live install requires explicit authorization.
Keep host firewall, networking and services out of tests and never reboot a runner.
Use syntax, help and isolated mocks locally. Keep all safety checks and mandatory
guest assertions.
Never install or update on a real router from development or CI.

## Bootstrap order and recovery

1. Parse arguments or offer the one-shot Pro/reboot menu only with no arguments
   and TTY stdin/stdout. Choose swap before setup. Exit/EOF before dispatch changes nothing. Menu 5 and standalone `--swap` only manage swap. Noninteractive no-argument
   runs start directly. Any argument bypasses the menu. `--help`/`-h` shows usage.
2. Validate root, inputs and the exact version/codename. Wait read-only for
   cloud-init and APT/dpkg locks before the single Pro token prompt or system
   changes. Preserve lock files and holder processes. Use the existing flock
   only for bootstrap serialization, then create private temporary state.
3. On amd64 normalize Ubuntu mirrors after the lock and before provisioning keys. Keep third-party repositories and verify APT indexes before committing the file transaction. Preserve other architectures. Provision and check keys with recovery backups, prepare optional swap, run
   the no-remove dist-upgrade, install base packages, probe connectivity and set
   the timezone, then configure Pro. Refresh indexes after Pro and run
   `upgrade --with-new-pkgs --no-remove` only if ESM repositories were newly enabled
   and confirmed in this run. Finish APT cleanup before systemd/SSH validation,
   DNS, sysctl, unattended updates, UFW, Fail2ban and journald.
4. Report actual results before EXIT cleanup. Preserve `FAILED_CHECKS`, the
   existing exit path, and the ERR trap with command redaction. On abnormal exit
   retain the secret-free `BOOTSTRAP STOPPED` stage and recovery guidance. Summary
   state is presentation only and warnings retain their severity.
5. `--reboot` opts into one fixed-name 30-second transient timer after successful
   main/report and complete EXIT cleanup, even without reboot-required, with no errors,
   signals, failed checks, pending transaction/recovery or IPv6 guard. Preserve
   an active timer. Scheduling failure is non-zero. Use only the timer to request
   the reboot and test the flag only with mocks.

Preserve original files and allowed symlinks until validation and runtime activation
succeed. Use the same listener helper for SSH rollback. DNS/Fail2ban restart
failure returns non-zero and retains recovery snapshots and transaction state.
Keep UFW's independent activation guard alongside file rollback. Reuse the
existing transactions and preserve recovery data for incomplete rollback.

## SSH and keys

- Manage root's `authorized_keys` exclusively with validated public data from the
  configured SSH ID source, one required personal Ed25519 identity and two
  required FIDO identities. Back up replaced provider/unknown keys for console
  recovery. Preserve ownership/modes, symlink checks, locking, same-filesystem
  atomic replacement and type+blob deduplication with personal identity priority
  in generated `/usr/local/sbin/update-sshid-proms`. Execute only local updater code
  and retrieve public data from the key source.
- Hardening requires key-only root login, disables password, keyboard-interactive
  and empty-password authentication and X11 forwarding, and restricts effective
  root `AuthorizedKeysFile` to `.ssh/authorized_keys` alone. Use `sshd -t` and effective
  `sshd -T` base/root contexts including the live connection or conservative fallback.
  Preserve ports, unrelated settings and listener architecture. Reload an active
  `ssh.service` even with `ssh.socket` active. Leave inactive socket-activated services
  inactive and fail safely if no listener can be confirmed.
- The read-only authority audit warns on effective command/CA authorities and
  hostbased/GSSAPI alternatives under `AuthenticationMethods=any`. Preserve them.
  Source lines are hints. Conditional Match notices and missing source diagnostics
  are informational. PAM alone is insufficient for a finding. Distinguish managed
  file ownership from server-wide authentication.
- Standalone key-only mode preserves authorization sources. Only menu option 2
  waits before keys, then hardens after updating them. Poll every five seconds for
  up to 300 seconds for cloud-init, POSIX/fcntl APT/dpkg locks and active, settled SSH
  units. Skip missing cloud-init/lock files, fail on unreadable state, and on
  timeout refuse before updating keys and report unchanged authentication settings.
  Retry only unconfirmed listeners (status 75) or post-reload activity, at most
  five attempts two seconds apart. Preserve both `ss` flag sets, failure redaction
  and quiet stderr on success. Keep TLS limits and three curl retries two seconds apart.
- Both updater modes report actual key/config state and fresh base/root password
  settings from disk. Prepare the summary runtime directory without `die` and
  report unknown if it fails. External access requires separate verification.
  Disable TTY color whenever `NO_COLOR` is set. Keep `finish_update` recovery and
  exit status independent of presentation.

## Packages and system settings

- Route every `apt-get` through `apt_run`. Disable APT's internal dpkg lock wait and
  retry only if every `E:` line is a lock error, with at most three attempts.
  `APT_WAIT_TIMEOUT` (1800 seconds by default) sets the startup wait and separate
  lock-wait/retry budgets per command. Zero permits an immediate check and one
  attempt if free. Let started package operations finish.
- Keep inherited Pro tokens shell-local from startup and out of child APT
  environments, traces and logs. Protect token attachment files. Empty/EOF skips
  attachment without a repeat prompt. Attach only when unattached and a token is
  supplied. A missing token on an unattached host is an optional warning. Enable
  available ESM/Livepatch services and distinguish unavailability from failure.
  `--nopro` skips prompt/setup and token use while preserving the subscription,
  base packages and read-only final reporting.
- `--no-upgrade` skips both upgrades while preserving install, refreshes and Pro.
  `--autoremove` enables one removal pass after packages/upgrades, even with
  `--no-upgrade`. Mark installed critical packages manual first, skipping missing
  ones. Fatal dpkg-query or mark failures fail the check and skip removal. The
  default skip is informational. Always keep independent `apt-get clean` and
  preserve periodic autoclean.
- Preserve external VPM update policies and inactive managed UFW. Guard APT hooks before the first refresh.
- Preserve standalone unattended update/security/ESM origins, persistent 02:40/02:50
  Europe/Moscow timers without randomized delay, and the 03:13 unattended reboot
  time, independent of the installer's `--reboot`. The default timezone is
  Europe/Moscow. Capture all five APT units,
  including the unattended-upgrades shutdown helper. Allow nginx.org Stable after index refresh only when the official stable source is configured without Mainline. Keep the root-only local vps-tools copy current. Unmask persistent/runtime
  masks before activation. Verify exact enabled/active rollback state, preserve
  running APT workers, and retain recovery files if restoration fails.
- Keep the managed global systemd-resolved DoT drop-in, uncached verification
  and more-specific link/VPN routes. Restore original resolver files/symlinks on
  validation failure. `--skip-dns` preserves the existing resolver setup. Respect TFO and qdisc, larger buffers and explicit sysctl policies. Use BBR from default CUBIC when available. Clean only the bootstrap-owned
  temporary IPv6 fallback on EXIT and leave administrator routes intact.
- Audit active UFW without rewriting rules and retain validation failures. For
  inactive activation require safe rule files, conservative live SSH discovery,
  IPv4/IPv6 SSH allows, deny incoming/allow outgoing, and the independent guard.
  Preserve foreign firewall owners, forwarding and routed policy. If forwarding
  is enabled with restrictive routed policy, warn and continue activation. `--ssh-port PORT`
  selects Fail2ban ports (default auto) and leaves sshd ports alone. Keep the sshd
  jail in normal mode with systemd/nftables multiport. Keep recidive disabled, stop
  only a surviving legacy recidive jail, and leave foreign jails untouched.
- Swap is optional and nonfatal. Preserve active swap and leave existing inactive
  files, symlinks and fstab entries for manual review. Only ext4/XFS with the requested size plus
  2 GiB free qualifies for a 1 to 3 GiB (half-GiB steps, default 1 GiB) root:root 0600 `/swapfile`. Allocate before
  publishing without overwrite, unlink its temporary hard link before activation,
  and track device/inode for cleanup. Back up fstab and append one entry atomically.
  Warn and retain active swap if persistence fails. Only explicit management can disable a verified fstab partition or replace a confirmed standard file, alternating /swapfile and /swapfile.vps-tools on resize. Confirm deletion. Avoid swappiness
  changes. Keep partition UUID and original fstab options for reversal. `--noswap` leaves swap and fstab untouched.
- Manage journald via `90-proms-limits.conf` with `SystemMaxUse=128M` and
  `SystemKeepFree=1G`. Preserve administrator limits and storage mode, restart only
  on managed changes and avoid vacuuming. The summary reports APT cache cleanup,
  journald status and time elapsed since argument parsing or menu selection.

## PassWall2

Keep [source and package plans](openwrt/README.md#sources-and-package-plans)
independent. Use the signed feed for `install` and ASU recovery, an official
GitHub Release APK with SHA-256 verification for `update`, and GitHub Latest
plus local state for read-only `check`. Preserve actual Xray runtime detection,
narrow plans, explicit confirmation, and [configuration and service recovery](openwrt/README.md#preservation-and-verification).

## Validation, privacy and Git

- Before subsystem edits read the affected functions and generated files,
  [basic mocks](tests/ci/basic.py), [guest assertions](tests/ci/guest.sh) and
  [CI coverage](tests/ci/README.md). For CI/Git changes also read the
  [workflow](.github/workflows/ci.yml), [VM driver](tests/ci/vm.py),
  [metadata checker](tests/ci/check_commit_metadata.py) and
  [checker tests](tests/ci/test_commit_metadata.py).
- Run the relevant workflow checks locally and `git diff --check`. Keep the
  bootstrap's existing ShellCheck SC2004 exclusion as the sole exception.
  Require Basic checks, OpenWrt offline checks and their Required aggregation.
  Use [OpenWrt offline tests](openwrt/README.md#tests) for router changes. Keep
  [VM triggers, exact-HEAD coverage, KVM/TCG fallback and evidence limits](tests/ci/README.md)
  as documented. Run hosted VM tests manually after bootstrap changes and before
  release. Distinguish offline simulations and harness errors from runtime evidence.
- Keep credentials, private keys, key bodies, operational addresses/allowlists,
  private contacts, subscription data and private configs out of commits, docs,
  PRs and logs. Publish only sanitized diagnostics. Pass personal IP addresses at
  runtime via `IGNORE_IPS`. Discuss privacy findings privately and obtain separate
  authorization for production value changes or credential rotation.
- Use a feature branch from current main and a reviewed draft PR. Get explicit
  approval for merge, release, settings changes or any force push/history rewrite.
  Preserve the immutable baseline and treat ShadowRocket-Rules and 3x-ui-pro as
  read-only. Set Git identity repo-locally and verify author, committer, message
  and attribution trailers before push. Use the exact approved public noreply
  address for Proms or xPROMSx, and the other permitted formats in the checker.
  Follow the [PR metadata range and privacy rules](tests/ci/README.md).
