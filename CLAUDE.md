# Claude Code repository guide

## Purpose, environment and file map

Ubuntu VPS Tools initializes and maintains a personal Ubuntu server through one
production entry point, `vps-bootstrap-ubuntu24.sh`. Keep that filename stable.
Support is Ubuntu Server 24.04 LTS (`noble`) and 26.04 LTS (`resolute`), running
as root with a real systemd manager, active OpenSSH socket/service listener,
live kernel/network facilities and network access for APT, public-key retrieval
and configured services. CI uses amd64 official Cloud Images; there is no
production architecture gate, and other architectures/providers are not proven.

| File | Responsibility |
| --- | --- |
| `vps-bootstrap-ubuntu24.sh` | Installer, generated key updater, validations, transactions and final reporting. |
| `README.md` | Warning and owner command memo. |
| `update-sshid` | Standalone SSH key and hardening manager. |
| `openwrt/` | Independent PassWall2 manager and its documentation. |
| `tests/openwrt/` | Offline OpenWrt and CI scope regressions. |
| `BASELINE.md` | Immutable provenance of the original historical import. |
| `AGENTS.md` / `CLAUDE.md` | Canonical contributor instructions and this independent Claude guide; maintain both together. |
| `.github/workflows/ci.yml` | Basic checks, OpenWrt offline checks, two manually or tag-triggered Ubuntu VM jobs and Required aggregation. |
| `tests/ci/README.md` | Coverage contract, diagnostics and limitations. |
| `tests/ci/basic.py` | Isolated CLI/OS, swap, redaction, Pro and reboot regressions. |
| `tests/ci/vm.py` | Official image verification and disposable QEMU orchestration. |
| `tests/ci/guest.sh` | Real installer execution and guest system assertions, plus labelled DNS fault injection. |
| `tests/ci/check_commit_metadata.py` | PR-only public Git metadata policy, not an ownership/security credential verifier. |
| `tests/ci/sshid_incident.py` and `tests/ci/test_sshid_*.py` | SSH incident harness and offline updater regressions. |
| `tests/ci/test_update_sshid.py` | Standalone updater regressions. |
| `tests/ci/test_commit_metadata.py` | Standard-library synthetic Git policy regressions, executed by Basic checks. |

Read README.md (warning and owner memo), BASELINE.md, AGENTS.md and tests/ci/README.md before changing
anything. Before a subsystem edit, read its actual functions/generated files
and matching basic/guest tests. Before changing CI or Git validation, also read
the workflow, VM driver, metadata checker and its synthetic tests. Do not infer
current behavior from the older baseline. Keep both guides consistent.

## Standalone SSH updater reliability

Only menu option 2 waits before key updates: cloud-init running, POSIX/fcntl
APT/dpkg locks or transitional SSH unit states, at most 300 seconds with 5-second
checks. Missing cloud-init/lock files are skipped; unreadable state fails safely.
No active SSH unit is a wait condition in the same window; timeout refuses
before keys and reports unchanged authentication settings. Preserve keys-before-hardening order.
Retry only unconfirmed listeners (Python status 75) and post-reload activity,
at most five attempts two seconds apart; never retry malformed/context errors.
Key download uses three curl retries with a two-second delay and the same TLS limits.
Preserve both ss flag sets. Keep sanitized diagnostics on failure, suppress
successful ss stderr, and never publish endpoints, PIDs or key bodies.
Both options finish with actual key/configuration state and fresh base/root SSH
password settings. The summary prepares the runtime directory without die and
uses unknown on failure; it is disk configuration, not proof of external access.
Presentation flags must not change finish_update recovery decisions or exit codes.
TTY color is disabled whenever NO_COLOR is set. Offline reliability tests do not
prove VM behavior; harness failures are distinct from production regressions.

## Installation sequence and failure boundaries

The Ubuntu contracts below apply to `vps-bootstrap-ubuntu24.sh`.
Standalone `update-sshid` supports Debian 13 (`trixie`) alongside Ubuntu
24.04/26.04. Bootstrap support remains Ubuntu-only. Key-only mode does not
change SSH authorization sources; hardening verifies a single
`.ssh/authorized_keys` in effective root `AuthorizedKeysFile`, excluding
`authorized_keys2`.
`openwrt/passwall2-apk-repo.sh` is independent, for OpenWrt 25.12.x / APK 3 /
BusyBox ash. Read `openwrt/README.md`; preserve signed feeds, read-only checks,
separate APK/runtime Xray versions, confirmation, narrow package plans and
configuration/service states. Do not integrate with Ubuntu or run real router
installation from development/CI. Use ash syntax, ShellCheck and the isolated
`tests/openwrt` suite, which does not prove real OpenWrt behavior.
Use the signed APK feed for `install`/ASU recovery, official GitHub Release
APKs with SHA-256 verification for `update`, and GitHub Latest plus local state
for read-only `check`. Keep these paths independent.

The script parses arguments, requires root, validates inputs and the exact OS
version/codename, acquires the existing flock and creates its temporary state
directory. Managed key provisioning, checks and backups precede swap and the
initial no-remove dist-upgrade. Base packages, provider connectivity, timezone
and Pro follow. Refresh APT indexes after Pro and run a no-remove upgrade with
new packages only for newly enabled and confirmed ESM repositories. APT cleanup,
systemd verification, SSH, resolver, sysctl, unattended
updates, UFW and Fail2ban follow. The detailed report and colored summary precede
EXIT cleanup. `FAILED_CHECKS` and the original exit path decide success; the
summary registry is presentation only. Expected warnings remain warnings.

File transactions preserve originals, including symlinks where allowed, until
validation/runtime activation succeeds. SSH rollback uses the same listener
helper. DNS/Fail2ban restart failure returns non-zero and retains recovery
snapshots; it must not claim completion or clear transaction state. APT timer
rollback restores captured unit state. UFW's independent activation guard is
not a replacement for ordinary file rollback. Do not generalize this into a
new transaction framework or erase recovery state to make a fixture pass.

**Never run a real installation on the development host or a live server
without explicit authorization.** It changes root access and system state.
Syntax checking, `--help` and isolated function mocks are safe validation paths.
Full execution belongs only in the existing disposable guest workflow. Do not
weaken safety checks, run host firewall/network commands or reboot a runner.

APT update activation captures all five units, including the unattended-upgrades
shutdown helper, and removes persistent/runtime masks before enabling it.
The existing apt-timers transaction verifies exact enabled/active state on
rollback, preserves running APT workers, and retains recovery files on failure.

## Access and subsystem invariants

Root authorized_keys is exclusively owned by the updater: validated public data
from the configured SSH ID source, one mandatory personal Ed25519 identity and
two mandatory FIDO identities. Unknown/provider keys are replaced with console
recovery backups. Preserve root ownership/modes, symlink checks, flock, atomic
same-filesystem rename and deduplication by type+blob, with the personal identity
preferred over a dynamic duplicate. The generated local updater must retain the
same behavior on every refresh. Never execute remotely downloaded installer code.

SSH requires key-only root login, no password/keyboard-interactive/empty-password
authentication or X11 forwarding, and only `.ssh/authorized_keys` in
AuthorizedKeysFile. `sshd -t` and effective base/root/current-or-conservative
contexts are authority, not grep of raw config. Preserve listener ports and
socket/service activation. Reload an active ssh.service under socket activation;
leave an inactive socket-activated service inactive. No listener is a safe failure.
The read-only authority audit warns about effective command/CA authorities and
hostbased/GSSAPI alternatives with AuthenticationMethods=any. It does not disable
provider mechanisms. Source locations are hints; same-file Match notices and
source-scan limitations are informational. PAM alone is not a security finding.
Exclusive managed file contents do not imply exclusive server-wide access.

DNS uses the managed systemd-resolved global DoT configuration and uncached
checks. Preserve link/VPN routes and restore prior resolver files/symlinks when
validation fails. Global DoT need not override more-specific routing domains.
Keep incomplete restart recovery explicit. The narrowly owned temporary IPv6
fallback is cleaned on EXIT; never remove administrator routes.

Active UFW is audited and preserved, with failed validation still a failed
check. Inactive activation requires safe existing files, conservatively detected
live SSH context, IPv4/IPv6 SSH allows, deny incoming/allow outgoing and a
transient rollback guard. Preserve routed policy and foreign firewall owners.
Enabled kernel forwarding with restrictive UFW routed policy is a warning, not
an activation blocker; the script does not rewrite forwarding or routed defaults.
Fail2ban keeps sshd in normal mode with systemd backend/nftables multiport action.
Recidive stays disabled; stop only a surviving legacy recidive jail, not other
jails. Do not add replacements or assume the external application jails exist.

The initial no-remove dist-upgrade precedes base packages and Pro. A second
no-remove upgrade with new packages runs only when this run enabled and confirmed
ESM repositories. Index refreshes and `apt-get clean` remain enabled with
`--no-upgrade`. The periodic autoclean is unchanged. Autoremove is opt-in and
runs at most once after base packages and required upgrades, including with
`--no-upgrade`. Its default skip does not count as a warning. Keep unattended
updates and update/security/ESM origins, persistent APT timers at 02:30/02:50
Europe/Moscow with no randomized delay, default timezone Europe/Moscow and the
04:38 unattended reboot time. Package-triggered reboot policy remains separate
from the installer's opt-in immediate post-install scheduling.

Journald uses a managed `90-proms-limits.conf` drop-in with `SystemMaxUse=128M`
and `SystemKeepFree=1G`. Preserve existing administrator limits and storage
mode. Restart journald only when the managed drop-in changes. Do not explicitly
vacuum journals. The final summary includes APT cache cleanup, journald status
and elapsed time measured after argument parsing or menu selection.

Normal Ubuntu Pro setup checks attachment, can attach with a supplied token and
enable available ESM/Livepatch services. No token on an unattached system is an
optional warning; unavailable services and actual failures remain distinct.
`--nopro` skips setup without a prompt, token use or subscription changes. It
does not remove ubuntu-pro-client, change repositories or stop read-only final
status reporting. Never trace tokens or expose token attachment files.

After the menu and OS validation, wait read-only for cloud-init and APT/dpkg
locks before the Ubuntu Pro token prompt and any system changes. Never remove
lock files, touch holder processes or use flock for this wait. All apt-get
commands go through apt_run; retry at most three times only when every E: line
is a lock error. APT_WAIT_TIMEOUT (default 1800 seconds) limits startup waiting
and gives each apt-get command a separate budget for lock waiting and retries.
APT's internal dpkg lock wait is disabled. Zero allows an immediate lock check
and one attempt when free. Started package operations run to completion. On abnormal
exit, BOOTSTRAP STOPPED identifies the stage and recovery guidance without secrets;
preserve the existing ERR trap line and its command redaction.

Ubuntu Pro token input occurs once after root/input/OS validation, before bootstrap
work. Keep inherited tokens shell-local from startup; never export them to early
APT children. Empty/EOF input skips attachment without a later prompt. Pro status,
attachment and service activation stay after the initial upgrade/base packages;
already attached systems never reattach even with a pre-collected token.

Any active swap, regardless of type/size/location, is preserved untouched. Only
ext4/XFS with at least 4 GiB free can receive a new 1 GiB root:root 0600
`/swapfile`. Existing inactive files, symlinks or fstab entries need manual review.
Use allocated blocks and no-overwrite publication, unlink the temporary hard
link before swapon, retain device/inode identity for owned-file failure cleanup,
and back up fstab before an atomic single-entry append. Errors are non-fatal;
retain active swap if persistence fails, report the limitation, never swapoff
and do not change swappiness.

## Flags and reboot

With no arguments and TTY stdin/stdout, a one-shot menu selects the existing
Pro/reboot flags before system changes; exit/EOF performs no installation.
Any argument bypasses it. Non-interactive no-argument runs still start directly.

`--help`/`-h` show usage. `--ssh-port PORT` selects Fail2ban ports (default auto),
not sshd listeners. `--no-upgrade` skips both package upgrades, not base
installation, index refreshes or Pro; `--autoremove` opts into removal once after
base installation and upgrades, after every installed critical package is marked
manual. A fatal dpkg-query error or failed mark records a failed check and skips
autoremove while cache cleanup proceeds independently. Missing packages are
skipped. `--skip-dns` preserves resolver configuration.
`--noswap` skips
automatic swap creation and changes no existing swap/fstab. `--nopro` is an
informational Pro skip. Argument order is arbitrary.

No installer reboot is automatic by default. `--reboot` requests a 30-second
transient systemd timer only after successful main/final_report and complete
EXIT cleanup, with reboot-required present and no errors/signals/failed checks,
pending transaction/recovery or remaining IPv6 guard. Preserve an already active
fixed-name timer; a systemd-run failure is explicit and non-zero, with no direct
reboot. No persistent unit/cron/session-bound background process is added.
Test this flag only with mocks, not new real runner/guest reboot scenarios.

## Testing and confidentiality

Run `bash -n` for the tracked shell scripts, then
`shellcheck --exclude=SC2004 vps-bootstrap-ubuntu24.sh`,
`shellcheck tests/ci/guest.sh`, `python3 tests/ci/basic.py`,
`python3 tests/ci/test_commit_metadata.py` and `git diff --check`.
CI jobs are `Basic checks`, `OpenWrt offline checks`, `Ubuntu 24.04 VM`,
`Ubuntu 26.04 VM` and `Required`. Basic checks also run `bash -n update-sshid`,
`shellcheck update-sshid`, `python3 tests/ci/test_update_sshid.py`,
`python3 tests/ci/test_sshid_incident.py` and `python3 tests/ci/test_sshid_reliability.py`.
OpenWrt offline checks run `busybox ash -n openwrt/passwall2-apk-repo.sh`,
`shellcheck -s sh openwrt/passwall2-apk-repo.sh` and
`python3 -m unittest discover -s tests/openwrt -p 'test_*.py'`. Each VM runs
`python3 tests/ci/vm.py` with its release argument. The VM jobs run only on a
manual `workflow_dispatch` (release `both`, `24.04` or `26.04`) or a pushed `v*`
tag, not on pull requests or main pushes.

Keep the known production SC2004 style exclusion; other findings block CI.
Fast tests simulate failure/idempotence, Pro skipping, diagnostic redaction and
reboot scheduling; they do not replace system integration.

Перед релизом и после изменений vps-bootstrap-ubuntu24.sh запускайте VM-тесты вручную (Actions, CI, Run workflow).
VM-тесты в CI всегда используют KVM, когда доступен, с явным предупреждением при откате на TCG.
The CI udev rule grants the runner user KVM device access without changing its
firewall, networking or services.
QEMU jobs SHA256-check official current Ubuntu 24.04/26.04 amd64 images,
execute exact HEAD with the default full upgrade,
validate real SSH/DoT/kernel/UFW/Fail2ban/update/swap state, rerun, reboot and rerun.
The DNS recovery scenario is labelled fault simulation with real restoration.
The guest-generated private test key never leaves the disposable disk; its
guest-only AuthorizedKeysCommand is an explicit expected authority warning and
the key is excluded from managed authorized_keys. Only sanitized diagnostics
are uploaded. Full bootstrap logs/configurations and private keys are not artifacts.
CI does not prove provider networking, XFS swap activation, paid Pro attachment
or real FIDO authentication; accepted FIDO public keys are not proof of a login.

Do not put operational addresses/allowlists, private emails, credentials,
subscription data or SSH bodies in documentation, PR descriptions or test output.
Public SSH keys are intentional public material, not leaked private keys, but
should not be duplicated here. Discuss existing privacy concerns privately with
the maintainer; do not silently delete production defaults or attempt an
incomplete secret cleanup without a separate authorized rotation decision.

Personal IP addresses must not be stored in the repository; pass your own addresses at run time through the IGNORE_IPS variable.

## History, identity and PR boundaries

BASELINE.md is an immutable
historical reference, not a claim that main is still byte-identical to the first
import. Source repositories ShadowRocket-Rules and 3x-ui-pro are read-only.
Use feature branches and reviewed PRs against main. Do not merge/release, change
settings/rulesets, force-push or rewrite published commits implicitly.

Set local Git identity before commits, never global configuration. Maintainer
display names are Proms or xPROMSx with the exact agreed public noreply address
in `tests/ci/check_commit_metadata.py`. Other accepted identities are standard
GitHub noreply users and narrowly matched web/bot identities. A matching name
alone never permits a private email. Review author, committer, messages and
attribution trailers; preserve honest attribution and exclude private contacts.
Email syntax does not cryptographically authenticate the person or bot.

PR metadata validation uses trusted full base/head SHAs, complete commit history
and at most 1000 new commits; commits reachable from base are not revalidated.
Missing/shallow history fails safely and rejected values never enter failure
messages. Push events explicitly skip historical metadata validation; synthetic
policy tests still run. Basic checks and OpenWrt offline checks feed
`CI / Required`; the VM jobs are not part of it and do not run on PRs or main
pushes. Basic checks still run the scope rule `tests/openwrt/ci_scope.py`, but
its `ubuntu_vm` output is no longer used by any job. Require `CI / Required` to
pass for review; do not assume GitHub Settings
currently list those contexts as protected required checks, or change settings.
