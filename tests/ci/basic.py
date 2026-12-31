"""Fast argument/validation tests: no bootstrap execution or system changes."""
import contextlib
import errno
import io
import os
import pathlib
import pty
import re
import select
import shlex
import subprocess
import tempfile
import time

ROOT = pathlib.Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "vps-bootstrap-ubuntu24.sh"
SOURCE = SCRIPT.read_text()


def run(code, success=True, env=None, timeout=None):
    result = subprocess.run(["bash", "-c", code], capture_output=True, text=True,
                            env={**os.environ, **(env or {})}, cwd=ROOT, timeout=timeout)
    assert (result.returncode == 0) == success, result.stderr
    assert "CI_SECRET_CANARY" not in result.stdout + result.stderr
    return result


for option in ("--help", "-h"):
    assert "Supported: Ubuntu Server 24.04 LTS and Ubuntu Server 26.04 LTS" in run(
        f"bash -x {SCRIPT} {option}", env={"UBUNTU_PRO_TOKEN": "CI_SECRET_CANARY"}).stdout
for args in ("--unknown", "--ssh-port", "--ssh-port ''"):
    run(f"bash {SCRIPT} {args}", success=False)
# Sourcing defines functions only; disable the EXIT cleanup before unit calls.
prefix = f"source {SCRIPT}; trap - EXIT; "
for ports in ("auto", "ssh", "22", "1,65535", "022"):
    run(prefix + f"parse_args --ssh-port {ports}; validate_inputs")
for ports in ("0", "65536", "22,", "-1", "bad"):
    run(prefix + f"parse_args --ssh-port '{ports}'; validate_inputs", success=False)
for value in ("00:00", "23:59", "03:13"):
    run(prefix + f"AUTO_REBOOT_TIME={value}; validate_inputs")
for value in ("24:00", "1:00", "00:60"):
    run(prefix + f"AUTO_REBOOT_TIME={value}; validate_inputs", success=False)
for tz in ("../etc/passwd", "/etc/passwd", "Not/AZone"):
    run(prefix + f"TIMEZONE='{tz}'; validate_inputs", success=False)
run(prefix + "IGNORE_IPS=$'127.0.0.1\\nother'; validate_inputs", success=False)
run(prefix + "parse_args --no-upgrade --autoremove --skip-dns; "
    "[[ $RUN_UPGRADE == 0 && $RUN_AUTOREMOVE == 1 && $CONFIGURE_DNS == 0 ]]")
run(prefix + "parse_args --noswap; [[ $CONFIGURE_SWAP == 0 ]]")
assert "--noswap" in run(f"bash {SCRIPT} --help").stdout
# Isolate OS validation against fixture os-release files, not runner's identity.
check = re.search(r"^check_os\(\) \{\n.*?^\}", SOURCE, re.M | re.S).group()
with tempfile.TemporaryDirectory() as directory:
    fixture = pathlib.Path(directory) / "os-release"
    isolated = check.replace("/etc/os-release", str(fixture))
    for version, codename, supported in (("24.04", "noble", True), ("26.04", "resolute", True),
                                         ("22.04", "jammy", False), ("26.04", "noble", False)):
        fixture.write_text(f"ID=ubuntu\nVERSION_ID={version}\nVERSION_CODENAME={codename}\n")
        run(prefix + isolated + "\ncheck_os", success=supported)
assert not re.search(r"^\s*set\s+-(?:[^\s]*x)", SOURCE, re.M)
print("PASS: help, argument values, OS compatibility and trace/token canary")

for elapsed, expected in ((0, '00:00'), (1471, '24:31'), (3599, '59:59'),
                          (3600, '01:00:00'), (7541, '02:05:41')):
    summary = run(prefix + f'SECONDS={elapsed + 100}; BOOTSTRAP_STARTED_AT=100; final_summary').stdout
    assert f' Execution time: {expected}\n Failed checks: 0' in summary
    assert 'Autoremove' not in summary
print('PASS: execution time formatting at and beyond one hour')

# Exercise the real policy and transactions with temporary files and systemd doubles.
journald = re.search(r'^configure_journald\(\) \{\n.*?^\}', SOURCE, re.M | re.S).group()
with tempfile.TemporaryDirectory() as directory:
    path = pathlib.Path(directory)
    dropin = path / 'journald.conf.d/90-proms-limits.conf'
    restarts = path / 'restarts'
    code = prefix + journald.replace('/etc/systemd/journald.conf.d/90-proms-limits.conf', str(dropin)) + r'''
STATE_DIR=$JOURNAL_TEST_DIR
backup_file() { :; }
systemd-analyze() {
  printf '# /etc/systemd/journald.conf\n%s\n' "$JOURNAL_CONFIG"
  local dropin=$JOURNAL_TEST_DIR/journald.conf.d/90-proms-limits.conf
  if [[ -f "$dropin" ]]; then printf '\n# %s\n' "$dropin"; cat "$dropin"; fi
  printf '%s\n' "${JOURNAL_EXTRA:-}"
}
systemctl() {
  case "$*" in
    'restart systemd-journald')
      printf 'restart\n' >> "$JOURNAL_TEST_DIR/restarts"
      [[ ${FAIL_RESTART:-0} == 0 ]];;
    'is-active --quiet systemd-journald') [[ ${SERVICE_ACTIVE:-1} == 1 ]];;
    *) exit 99;;
  esac
}
'''
    for config, extra, expected in (
        ('[Journal]\n  SystemMaxUse = 64M', '', 'existing limits preserved'),
        ('[Journal]', '# /run/systemd/journald.conf.d/10-local.conf\n[Journal]\nSystemKeepFree=2G',
         'existing limits preserved'),
        ('[Journal]\nStorage=persistent', '# /run/systemd/journald.conf.d/95-local.conf\n[Journal]\nStorage = volatile',
         'persistent storage disabled'),
        ('[Journal]\nStorage=none', '', 'persistent storage disabled'),
    ):
        result = run(code + '\nconfigure_journald; final_summary',
                     env={'JOURNAL_TEST_DIR': directory, 'JOURNAL_CONFIG': config, 'JOURNAL_EXTRA': extra})
        assert re.search(r'\[i\] Journald\s+' + expected, result.stdout)
        assert 'Warnings:      0' in result.stdout and not dropin.exists() and not restarts.exists()

    env = {'JOURNAL_TEST_DIR': directory, 'JOURNAL_CONFIG': '[Journal]\n#SystemMaxUse=64M'}
    dropin.parent.mkdir()
    foreign = '[Journal]\nSystemMaxUse=96M\n'
    dropin.write_text(foreign)
    result = run(code + '\nconfigure_journald; final_summary', env=env)
    assert '[i] Journald' in result.stdout and dropin.read_text() == foreign and not restarts.exists()
    dropin.unlink()

    result = run(code + '\nconfigure_journald; configure_journald; final_summary', env=env)
    assert re.search(r'\[✓\] Journald\s+limit 128 MiB', result.stdout)
    assert dropin.read_text().splitlines()[1:] == ['[Journal]', 'SystemMaxUse=128M', 'SystemKeepFree=1G']
    assert restarts.read_text().splitlines() == ['restart']

    result = run(code + '\nconfigure_journald; final_summary', env={**env, 'SERVICE_ACTIVE': '0'})
    assert '[✗] Journald' in result.stdout and 'Failed checks: 1' in result.stdout
    assert restarts.read_text().splitlines() == ['restart']

    result = run(code + '\nconfigure_journald; final_summary',
                 env={**env, 'JOURNAL_CONFIG': '[Journal]\nSystemMaxUse=64M'})
    assert re.search(r'\[i\] Journald\s+existing limits preserved', result.stdout)
    assert not dropin.exists() and restarts.read_text().splitlines() == ['restart', 'restart']

    result = run(code + '\ntrap \'rc=$?; FAIL_RESTART=0; rollback_transaction; exit "$rc"\' EXIT; '
                 'configure_journald; final_summary', env={**env, 'FAIL_RESTART': '1'}, success=False)
    assert 'ERROR at line' in result.stderr and '[✓] Journald' not in result.stdout and not dropin.exists()
print('PASS: journald MOCK configuration, preservation, idempotence and failed restart rollback')


# Exercise the actual UFW pre-activation gate with mocked firewall commands.
# This stops before the transaction; no host firewall or sysctl changes are made.
ufw_gate = re.search(r"^configure_ufw\(\) \{\n.*?^\}", SOURCE, re.M | re.S).group()
with tempfile.TemporaryDirectory() as directory:
    root = pathlib.Path(directory)
    defaults = root / "default-ufw"
    isolated = ufw_gate.replace("/etc/default/ufw", '"$UFW_TEST_DEFAULTS"')
    for hook in ("before.init", "after.init"):
        isolated = isolated.replace(f"/etc/ufw/{hook}", f'"$UFW_TEST_ROOT/{hook}"')
    for name, forwarding, routed, expect_warning, reach_transaction in (
        ("off-drop", "0\\n0", "DROP", False, True),
        ("ipv4-drop", "1\\n0", "DROP", True, True),
        ("ipv6-drop", "0\\n1", "DROP", True, True),
        ("both-accept", "1\\n1", "ACCEPT", False, True),
        ("unavailable", "", "DROP", False, False),
    ):
        original = f'MANAGE_BUILTINS=no\nIPV6=yes\nDEFAULT_FORWARD_POLICY="{routed}"\n'
        defaults.write_text(original)
        mocks = r'''
ufw() { [[ $1 != status ]] || { printf 'Status: inactive\n'; return; }; }
detect_ssh_ports() { DETECTED_SSH_PORTS=(22); CURRENT_SSH_PORT=22; }
cmp() { :; }
sysctl() {
  [[ $FORWARD_TEST_CASE != unavailable ]] || return 1
  printf '%b\n' "$FORWARD_TEST_VALUES"
}
begin_transaction() { echo ACTIVATION_REACHED; exit 0; }
'''
        result = run(prefix + isolated + '\n' + mocks + 'configure_ufw',
                     env={'UFW_TEST_ROOT': str(root), 'UFW_TEST_DEFAULTS': str(defaults),
                          'FORWARD_TEST_CASE': name, 'FORWARD_TEST_VALUES': forwarding})
        output = result.stdout + result.stderr
        assert ('ACTIVATION_REACHED' in output) == reach_transaction
        assert ('Kernel IP forwarding is enabled while UFW routed policy is restrictive'
                in output) == expect_warning
        assert ('FAILED CHECK: Cannot check forwarding before UFW activation' in output) == (
            name == 'unavailable')
        assert defaults.read_text() == original
        print(f'PASS: UFW pre-activation MOCK {name}')

# Isolated swap simulations: redirect only this helper's paths to a disposable
# directory. No real mkswap/swapon or host configuration writes are performed.
swap = re.search(r"^swap_configured\(\) \{\n.*?^\}", SOURCE, re.M | re.S).group() + "\n" + re.search(r"^configure_swap\(\) \{\n.*?^\}", SOURCE, re.M | re.S).group()
cases = (
    ("size3", "swap_size 5; FREE=5368709120", "ok", "3 GiB active; persistent"),
    ("create", "", "ok", "1 GiB active; persistent"),
    ("xfs", "FS=xfs", "ok", "1 GiB active; persistent"),
    ("unit", "", "info", "configured swap preserved"),
    ("uuid", "echo 'UUID=fixture none swap noauto 0 0' >> \"$SWAP_TEST_FSTAB\"", "info", "configured swap preserved"),
    ("active", "ACTIVE=/dev/zram0", "info", "existing swap preserved"),
    ("noswap", "parse_args --noswap", "info", "skipped by --noswap"),
    ("space", "FREE=3221225471", "warn", "need 1 GiB plus 2 GiB free"),
    ("filesystem", "FS=btrfs", "warn", "unsupported filesystem"),
    ("mkswap", "FAIL_MKSWAP=1", "warn", "creation/activation failed"),
    ("swapon", "FAIL_SWAPON=1", "warn", "creation/activation failed"),
    ("inactive", 'printf foreign > "$SWAP_TEST_FILE"', "warn", "existing inactive"),
    ("symlink", 'ln -s "$SWAP_TEST_DIR/foreign" "$SWAP_TEST_FILE"', "warn", "existing inactive"),
    ("fstab", "printf '%s none swap sw 0 0\\n' \"$SWAP_TEST_FILE\" >> \"$SWAP_TEST_FSTAB\"",
     "warn", "fstab entry"),
    ("persistence", "FAIL_BACKUP=1", "warn", "persistence failed"),
    ("active-unlink", "BLOCK_ACTIVE_UNLINK=1", "ok", "1 GiB active; persistent"),
)
with tempfile.TemporaryDirectory() as directory:
    for name, setup, state, detail in cases:
        path = pathlib.Path(directory) / name
        path.mkdir()
        helper = swap.replace("/swapfile", str(path / "swapfile"))
        helper = helper.replace("/etc/fstab", str(path / "fstab"))
        helper = helper.replace("/.swapfile-bootstrap.", str(path / ".swapfile-bootstrap."))
        helper = helper.replace("/etc/.fstab-swap.", str(path / ".fstab-swap."))
        mocks = r'''
systemctl() {
  [[ $1 == list-unit-files ]] || return 1
  if [[ $SWAP_TEST_CASE == unit ]]; then echo 'example.swap enabled enabled'; fi
}
FS=ext4 FREE=4294967296 ACTIVE=''
printf '# preserved fstab\n' > "$SWAP_TEST_FSTAB"
printf foreign > "$SWAP_TEST_DIR/foreign"
swapon() {
  if [[ "$*" == '--show=NAME --noheadings' ]]; then printf '%s' "$ACTIVE"; return 0; fi
  printf 'activate\n' >> "$SWAP_TEST_DIR/calls"
  [[ ${FAIL_SWAPON:-0} == 0 ]] || return 1
  ACTIVE=$1
}
findmnt() { printf '%s\n' "$FS"; }
df() { printf 'Avail\n%s\n' "$FREE"; }
fallocate() { [[ $2 == "$SWAP_BYTES" ]] || exit 99; printf allocated > "${@: -1}"; }
chown() { :; }
stat() {
  if [[ ${2:-} == '%s:%u:%g:%a' ]]; then printf '%s:0:0:600\n' "$SWAP_BYTES";
  else command stat "$@"; fi
}
rm() {
  if [[ ${BLOCK_ACTIVE_UNLINK:-0} == 1 && -n "$ACTIVE" ]]; then
    for file in "$@"; do
      if [[ -e "$file" && "$file" -ef "$ACTIVE" ]]; then return 1; fi
    done
  fi
  command rm "$@"
}
mkswap() { printf 'mkswap\n' >> "$SWAP_TEST_DIR/calls"; [[ ${FAIL_MKSWAP:-0} == 0 ]]; }
backup_file() { [[ ${FAIL_BACKUP:-0} == 0 ]] && cp "$1" "$SWAP_TEST_DIR/backup"; }
'''
        result = run(prefix + helper + mocks + setup + r'''
cp "$SWAP_TEST_FSTAB" "$SWAP_TEST_DIR/before"
configure_swap
[[ ${#FAILED_CHECKS[@]} == 0 ]]
[[ ${SUMMARY_STATE[swap]} == "$SWAP_TEST_STATE" ]]
[[ ${SUMMARY_DETAIL[swap]} == *"$SWAP_TEST_DETAIL"* ]]
final_summary
[[ $(cat "$SWAP_TEST_DIR/foreign") == foreign ]]
if [[ ${SUMMARY_STATE[swap]} == ok ]]; then
  [[ "$ACTIVE" == "$SWAP_TEST_FILE" ]]
  [[ $(command stat -c %h "$SWAP_TEST_FILE") == 1 ]]
  [[ $(grep -Fc "$SWAP_TEST_FILE none swap sw 0 0" "$SWAP_TEST_FSTAB") == 1 ]]
  cp "$SWAP_TEST_FSTAB" "$SWAP_TEST_DIR/after"
  inode=$(command stat -c %i "$SWAP_TEST_FILE")
  configure_swap
  [[ ${SUMMARY_STATE[swap]} == info && $(command stat -c %i "$SWAP_TEST_FILE") == "$inode" ]]
  cmp "$SWAP_TEST_DIR/after" "$SWAP_TEST_FSTAB"
  [[ $(grep -c activate "$SWAP_TEST_DIR/calls") == 1 ]]
else
  cmp "$SWAP_TEST_DIR/before" "$SWAP_TEST_FSTAB"
  [[ ${#WARNINGS[@]} -le 1 ]]
  case "$SWAP_TEST_CASE" in
    active|noswap|space|filesystem|inactive|symlink|fstab) [[ ! -e "$SWAP_TEST_DIR/calls" ]] ;;
  esac
  if [[ "$SWAP_TEST_CASE" == inactive ]]; then [[ $(cat "$SWAP_TEST_FILE") == foreign ]];
  elif [[ "$SWAP_TEST_CASE" == symlink ]]; then [[ -L "$SWAP_TEST_FILE" ]];
  elif [[ "$SWAP_TEST_CASE" == persistence ]]; then [[ -f "$SWAP_TEST_FILE" && "$ACTIVE" == "$SWAP_TEST_FILE" ]];
  else [[ ! -e "$SWAP_TEST_FILE" ]]; fi
fi
[[ -z $(find "$SWAP_TEST_DIR" -name '.swapfile-bootstrap.*' -o -name '.fstab-swap.*') ]]
''', env={"SWAP_TEST_DIR": str(path), "SWAP_TEST_FILE": str(path / "swapfile"),
          "SWAP_TEST_FSTAB": str(path / "fstab"), "SWAP_TEST_STATE": state,
          "SWAP_TEST_DETAIL": detail, "SWAP_TEST_CASE": name})
        token = {"ok": "[✓]", "info": "[i]", "warn": "[!]"}[state]
        assert re.search(re.escape(token) + r" Swap\s+.*" + re.escape(detail), result.stdout)
        assert "RESULT: FAILED" not in result.stdout
        print(f"PASS: swap SIMULATION {name}; summary and non-fatal result")

# Exercise the actual guest log assertions without VM commands or raw-log output.
guest = (ROOT / "tests/ci/guest.sh").read_text()
assertions = re.search(r'python3 - "/root/\$name.log" <<\'PY\'\n(.*?)\nPY', guest, re.S).group(1)
with tempfile.TemporaryDirectory() as directory:
    fixture = pathlib.Path(directory) / "initial.log"
    clean = ('Full upgrade and APT cache cleanup completed\n[✓] Swap  1 GiB active; persistent\n'
             '[✓] APT cache  cleaned\n[✓] Journald  limit 128 MiB\n'
             ' Execution time: 24:31\n Failed checks: 0\n RESULT: SUCCESS\n')
    samples = (
        (clean, True, 'PASS: bootstrap result'),
        (clean.replace('RESULT: SUCCESS\n', ''), False, 'success RESULT assertion'),
        (clean + 'FAILED CHECK: redacted fixture\n', False, 'absence of FAILED CHECK assertion'),
        (clean.replace('Full upgrade and APT cache cleanup completed', ''), False, 'package upgrade completion assertion'),
        (clean.replace('[✓] Swap  1 GiB active; persistent',
                       '[!] Swap  skipped; creation/activation failed'), False, 'swap initial provisioning assertion'),
        (clean + 'WARN: PRIVATE_DIAG_CANARY\n', False, 'warning allowlist assertion'),
        (clean.replace('[✓] Swap  1 GiB active; persistent',
                       '[!] Swap  PRIVATE_DIAG_CANARY'), False, 'swap initial provisioning assertion'),
    )
    for content, success, expected in samples:
        fixture.write_text(content)
        isolated = ('import subprocess,sys,types; '
                    'subprocess.run=lambda *a,**kw: types.SimpleNamespace(returncode=0,stdout="PRIVATE_DIAG_CANARY"); '
                    f'sys.argv=["fixture",{str(fixture)!r}]; exec({assertions!r})')
        output = run("python3 -c " + shlex.quote(isolated), success=success).stdout
        assert expected in output and 'PRIVATE_DIAG_CANARY' not in output
    print('PASS: guest assertion labels, strict swap success requirement and diagnostic redaction')

for args in ('--reboot', '--nopro', '--reboot --nopro', '--nopro --reboot'):
    run(prefix + f'parse_args {args}; '
        f'[[ $RUN_REBOOT == {int("--reboot" in args)} && $CONFIGURE_PRO == {int("--nopro" not in args)} ]]')
help_text = run(f'bash {SCRIPT} --help').stdout
assert '--reboot' in help_text and '--nopro' in help_text
run(prefix + 'parse_args --reboot --nopro --noswap --no-upgrade --autoremove --skip-dns; '
    '[[ $RUN_REBOOT == 1 && $CONFIGURE_PRO == 0 && $CONFIGURE_SWAP == 0 && '
    '$RUN_UPGRADE == 0 && $RUN_AUTOREMOVE == 1 && $CONFIGURE_DNS == 0 ]]')
with tempfile.TemporaryDirectory() as directory:
    state = pathlib.Path(directory) / 'pro-state'
    state.write_text('existing subscription')
    run(prefix + 'pro() { printf changed > "$PRO_TEST_STATE"; return 99; }; '
        'read() { exit 99; }; parse_args --nopro; configure_ubuntu_pro; '
        '[[ ${SUMMARY_STATE[pro]} == info && ${SUMMARY_DETAIL[pro]} == "skipped by --nopro" && '
        '${#WARNINGS[@]} == 0 && ${#FAILED_CHECKS[@]} == 0 && -z ${UBUNTU_PRO_TOKEN+x} ]]; unset -f read; final_summary',
        env={'UBUNTU_PRO_TOKEN': 'CI_SECRET_CANARY', 'PRO_TEST_STATE': str(state)})
    assert state.read_text() == 'existing subscription'
print('PASS: reboot/nopro arguments and non-interactive Pro preservation')

# Execute the real EXIT handler with only mock cleanup/systemd operations.
finish = re.search(r'^finish\(\) \{\n.*?^\}', SOURCE, re.M | re.S).group()
cases = (
    ('default', 'RUN_REBOOT=0', 0, False),
    ('success', '', 0, True),
    ('warnings', 'WARNINGS=(optional)', 0, True),
    ('unfinished', 'BOOTSTRAP_COMPLETED=0', 0, False),
    ('failed-check', 'FAILED_CHECKS=(failed)', 0, False),
    ('error', 'set +e; false; set -e', 0, False),
    ('exit-failure', 'exit 1', 1, False),
    ('sigint', 'kill -s INT $$', 130, False),
    ('sigterm', 'kill -s TERM $$', 143, False),
    ('cleanup-failure', 'FAIL_CLEANUP=1', 1, False),
    ('cleanup-marker', 'touch "$STATE_DIR/ipv6-route-owned"', 0, False),
    ('remove-failure', 'FAIL_REMOVE=1', 1, False),
    ('rollback-failure', 'TX_SERVICE=dns; FAIL_ROLLBACK=1', 1, False),
    ('pending-transaction', 'TX_SERVICE=dns', 0, False),
    ('pending-files', 'TX_FILES=(config)', 0, False),
    ('incomplete-recovery', 'TX_RECOVERY_INCOMPLETE=1', 0, False),
    ('not-required', 'rm -f "$REBOOT_TEST_DIR/required"', 0, True),
    ('schedule-failure', 'FAIL_SCHEDULE=1', 1, True),
)
with tempfile.TemporaryDirectory() as directory:
    for name, setup, rc, schedules in cases:
        path = pathlib.Path(directory) / name
        path.mkdir()
        (path / 'required').touch()
        handler = finish.replace('/run/reboot-required', str(path / 'required'))
        mocks = r'''
RUN_REBOOT=1 BOOTSTRAP_COMPLETED=1
STATE_DIR="$REBOOT_TEST_DIR/state"
mkdir -p "$STATE_DIR"
cleanup_ipv6_guard() { echo cleanup >> "$REBOOT_TEST_DIR/calls"; [[ ${FAIL_CLEANUP:-0} == 0 ]]; }
rollback_transaction() {
  echo rollback >> "$REBOOT_TEST_DIR/calls"
  [[ ${FAIL_ROLLBACK:-0} == 0 ]] || return 1
  TX_SERVICE=''; TX_FILES=()
}
rm() { [[ ${FAIL_REMOVE:-0} == 0 ]] || return 1; command rm "$@"; }
systemctl() { [[ "$*" == 'is-active --quiet vps-bootstrap-reboot.timer' ]]; [[ -f "$REBOOT_TEST_DIR/timer" ]]; }
systemd-run() {
  [[ "$*" == '--unit=vps-bootstrap-reboot --on-active=30s --timer-property=AccuracySec=1s /usr/bin/systemctl reboot' ]] || exit 99
  [[ ! -e "$STATE_DIR" ]] || exit 99
  echo schedule >> "$REBOOT_TEST_DIR/calls"
  [[ ${FAIL_SCHEDULE:-0} == 0 ]] || return 1
  touch "$REBOOT_TEST_DIR/timer"
}
'''
        code = prefix + handler + mocks + 'trap finish EXIT; ' + (setup or ':') + '; :'
        result = run(code, success=(rc == 0), env={'REBOOT_TEST_DIR': str(path)})
        assert result.returncode == rc
        calls = (path / 'calls').read_text().splitlines()
        assert ('schedule' in calls) == schedules
        if name == 'schedule-failure':
            assert 'Could not schedule' in result.stderr and 'scheduled in 30 seconds' not in result.stdout
        elif schedules:
            assert 'Automatic reboot scheduled in 30 seconds.' in result.stdout
            again = run(code, env={'REBOOT_TEST_DIR': str(path)})
            assert 'existing timer preserved' in again.stdout
            assert (path / 'calls').read_text().splitlines().count('schedule') == 1
        print(f'PASS: reboot MOCK {name}; cleanup gating and timer behavior')

# Exercise real main/APT/Pro logic with isolated paths and mocked host operations.
main = re.search(r'^main\(\) \{\n.*?^\}', SOURCE, re.M | re.S).group()
pro_function = re.search(
    r'^configure_ubuntu_pro\(\) \{\n.*?(?=^[a-z_]+\(\) \{|\Z)',
    SOURCE, re.M | re.S).group().rstrip()

# Real TTY selection and main dispatch; every installation step is a mock.
with tempfile.TemporaryDirectory() as directory:
    path = pathlib.Path(directory)
    calls = path / 'calls'
    lock = path / 'lock'
    isolated = main.replace('/run/lock/vps-bootstrap-proms.lock', str(lock))
    isolated = isolated.replace('/run/vps-bootstrap-proms.XXXXXX', directory + '/state.XXXXXX')
    mocks = ''.join(f'{name}() {{ :; }}; ' for name in '''
        configure_ubuntu_archives install_vps_tools refresh_nginx_policy validate_inputs check_os flock provision_proms_ssh_keys migrate_legacy_backups
        check_root_authorized_keys configure_swap initial_full_upgrade apt_install_base_packages
        configure_bootstrap_ipv4_fallback set_timezone apt_update apt_cleanup
        check_systemd_manager configure_ssh configure_resolved configure_sysctl
        configure_unattended_upgrades configure_ufw configure_fail2ban configure_journald wait_package_manager
    '''.split())
    code = prefix + isolated + '\n' + mocks + f'''
swap_configured() {{ return 1; }}
configure_ubuntu_pro() {{ :; }}
read() {{
  if [[ ${{*: -1}} == choice ]]; then SECONDS=120; fi
  builtin read "$@"
}}
require_root() {{
  [[ $BOOTSTRAP_STARTED_AT -ge 60 && $((SECONDS - BOOTSTRAP_STARTED_AT)) -lt 2 ]]
  printf 'start %s %s\n' "$CONFIGURE_PRO" "$RUN_REBOOT" >> {calls};
}}
final_report() {{ printf 'report\n' >> {calls}; }}
unset NO_COLOR; TERM=xterm-256color; SECONDS=60
'''

    def terminal(command, answer=b'', token_answer=b'\n'):
        pid, fd = pty.fork()
        if pid == 0:
            os.execvp('bash', ['bash', '-c', command])
        output = b''
        sent = False
        token_sent = False
        finished = False
        deadline = time.monotonic() + 10
        try:
            while time.monotonic() < deadline:
                if select.select([fd], [], [], 0.1)[0]:
                    try:
                        chunk = os.read(fd, 4096)
                    except OSError as exc:
                        if exc.errno == errno.EIO:
                            finished = True
                            break
                        raise
                    if not chunk:
                        finished = True
                        break
                    output += chunk
                    assert b'CI_SECRET_CANARY' not in output
                    if not token_sent and b'Ubuntu Pro token (Enter to skip):' in output:
                        assert not lock.exists()  # Input precedes lock/installation.
                        os.write(fd, token_answer)
                        token_sent = True
                    if not sent and b'[0-5]:' in output:
                        # No preflight, lock or installation before selection.
                        assert calls.read_text() == '' and not lock.exists()
                        os.write(fd, answer + (b'1\n' if answer.endswith(b'\n') else b''))
                        sent = True
            else:
                raise AssertionError(f'bootstrap menu test timed out: {output!r}')
        finally:
            os.close(fd)
            if not finished:
                os.kill(pid, 9)
            _, status = os.waitpid(pid, 0)
        assert os.waitstatus_to_exitcode(status) == 0, output.decode(errors='replace')
        return output.decode()

    for answer, flags, retries in (
        (b'1\n', '1 0', 0), (b'2\n', '1 1', 0),
        (b'3\n', '0 0', 0), (b'4\n', '0 1', 0),
        (b'0\n', None, 0), (b'\x04', None, 0),
        (b'wrong\n7\n6\n\n4\n', '0 1', 4),
    ):
        calls.write_text('')
        lock.unlink(missing_ok=True)
        output = terminal(code + 'main; printf "completed=%s\\n" "$BOOTSTRAP_COMPLETED"', answer)
        assert calls.read_text() == (f'start {flags}\nreport\n' if flags else '')
        assert lock.exists() == bool(flags)
        assert f'completed={int(bool(flags))}' in output
        assert output.count('UBUNTU VPS TOOLS') == 1
        assert output.count('[0-5]:') == retries + 1
        assert output.count('Неверный выбор') == retries
        assert '\033[1;36m' in output and '\033[1;37m' in output and '\033[2m' in output
    for args in ('--reboot', '--nopro', '--nopro --reboot', '--noswap', '--no-upgrade',
                 '--autoremove', '--skip-dns', '--ssh-port 2222', '--help', '-h'):
        calls.write_text('')
        lock.unlink(missing_ok=True)
        output = terminal(code + f'main {args}')
        flags = f'{int("--nopro" not in args)} {int("--reboot" in args)}'
        assert calls.read_text() == ('' if args in ('--help', '-h') else f'start {flags}\nreport\n')
        assert 'UBUNTU VPS TOOLS' not in output and '[0-5]:' not in output
        if args in ('--help', '-h'):
            assert 'Usage:' in output and not lock.exists()
    for invoke in ('main', 'main </dev/null'):
        calls.write_text('')
        output = run(code + invoke).stdout
        assert calls.read_text() == 'start 1 0\nreport\n'
        assert 'UBUNTU VPS TOOLS' not in output and '[0-5]:' not in output
    calls.write_text('')
    output = terminal(code + 'main </dev/null')
    assert calls.read_text() == 'start 1 0\nreport\n' and '[0-5]:' not in output
    calls.write_text('')
    lock.unlink(missing_ok=True)
    terminal(code + f'main > {path / "redirected"}')
    assert calls.read_text() == 'start 1 0\nreport\n'
    assert '[0-5]:' not in (path / 'redirected').read_text()
print('PASS: bootstrap menu 1-5, flags, CLI/help bypass and timer start after dispatch MOCKS')

with tempfile.TemporaryDirectory() as directory:
    isolated = main.replace('/run/lock/vps-bootstrap-proms.lock', directory + '/lock')
    isolated = isolated.replace('/run/vps-bootstrap-proms.XXXXXX', directory + '/state.XXXXXX')
    mocks = r'''
record() { printf '%s\n' "$*" >> "$APT_TEST_DIR/calls"; }
require_root() { record root; }
validate_inputs() { record inputs; }
check_os() { record os; }
# Startup wait is recorded; per-command waits inside apt_run are no-ops here.
wait_package_manager() { [[ ${2:-} != cloud-init ]] || record startup-wait; }
configure_ubuntu_archives() { record archives; }
provision_proms_ssh_keys() { record keys; }
migrate_legacy_backups() { record backups; }
check_root_authorized_keys() { record key-check; }
install_vps_tools() { :; }
refresh_nginx_policy() { :; }
configure_swap() { record swap; }
configure_bootstrap_ipv4_fallback() { record network; }
set_timezone() { record timezone; }
check_systemd_manager() { record systemd; }
configure_ssh() { record ssh; }
configure_resolved() { record dns; }
configure_sysctl() { record sysctl; }
configure_unattended_upgrades() { record unattended; }
configure_ufw() { record ufw; }
configure_fail2ban() { record fail2ban; }
configure_journald() { record journald; }
final_report() { record report; final_summary; [[ ${#FAILED_CHECKS[@]} == 0 ]]; }
dpkg-query() { printf 'install ok installed\n'; }
apt-mark() { record "mark $*"; }
apt-get() {
  record "apt $*"
  [[ -z ${FAIL_APT:-} || " $* " != *" $FAIL_APT "* ]]
}
pro() {
  record "pro $*"
  if [[ $1 == enable ]]; then
    [[ ${PRO_MODE:-} != enable-failure && ! ( ${PRO_MODE:-} == partial-failure && $3 == esm-apps ) ]] || return 1
    [[ ${PRO_MODE:-} == unconfirmed ]] || touch "$APT_TEST_DIR/$3"
    return 0
  fi
  [[ $1 == status ]] || return 99
  if [[ ${PRO_MODE:-} == verify-failure && -e "$APT_TEST_DIR/esm-infra" ]]; then return 1; fi
  local infra=disabled apps=disabled live=unavailable attached=true
  case ${PRO_MODE:-} in
    existing) infra=enabled apps=enabled ;;
    livepatch-only) infra=enabled apps=enabled live=disabled ;;
    infra-only) apps=unavailable ;;
    apps-only) infra=unavailable ;;
    unattached) attached=false ;;
  esac
  [[ ! -e "$APT_TEST_DIR/esm-infra" ]] || infra=enabled
  [[ ! -e "$APT_TEST_DIR/esm-apps" ]] || apps=enabled
  [[ ! -e "$APT_TEST_DIR/livepatch" ]] || live=enabled
  printf '{"attached":%s,"services":[{"name":"esm-infra","status":"%s"},{"name":"esm-apps","status":"%s"},{"name":"livepatch","status":"%s"}]}' "$attached" "$infra" "$apps" "$live"
}
'''
    for name, args, mode, fail_apt, success, second in (
        ('new-esm', '', '', '', True, True),
        ('infra-only', '', 'infra-only', '', True, True),
        ('apps-only', '', 'apps-only', '', True, True),
        ('existing-esm', '', 'existing', '', True, False),
        ('livepatch-only', '', 'livepatch-only', '', True, False),
        ('unattached', '', 'unattached', '', True, False),
        ('enable-failure', '', 'enable-failure', '', False, False),
        ('partial-failure', '', 'partial-failure', '', False, True),
        ('unconfirmed', '', 'unconfirmed', '', False, False),
        ('verify-failure', '', 'verify-failure', '', False, False),
        ('no-upgrade', '--no-upgrade', '', '', True, False),
        ('nopro', '--nopro', '', '', True, False),
        ('autoremove', '--autoremove', '', '', True, True),
        ('no-upgrade-autoremove', '--no-upgrade --autoremove', '', '', True, False),
        ('nopro-autoremove', '--nopro --autoremove', '', '', True, False),
        ('all-skips', '--nopro --no-upgrade --autoremove', '', '', True, False),
        ('initial-failure', '', '', 'dist-upgrade', False, False),
        ('esm-upgrade-failure', '', '', 'upgrade', False, True),
        ('index-failure', '', '', 'update', False, False),
        ('base-failure', '', '', 'install', False, False),
        ('autoremove-failure', '--autoremove', '', 'autoremove', False, True),
        ('cleanup-failure', '', '', 'clean', False, True),
    ):
        path = pathlib.Path(directory) / name
        path.mkdir()
        result = run(prefix + isolated + mocks + f'\nmain {args}', success=success,
                     env={'APT_TEST_DIR': str(path), 'PRO_MODE': mode, 'FAIL_APT': fail_apt,
                          'UBUNTU_PRO_TOKEN': ''})
        assert 'Automatic package removal skipped' not in result.stderr
        assert 'Autoremove' not in result.stdout
        assert bool(re.search(r'\[✓\] APT cache\s+cleaned', result.stdout)) == (not fail_apt)
        if name == 'nopro':
            assert 'Warnings:      0' in result.stdout and 'RESULT: SUCCESS\n' in result.stdout
        if '--no-upgrade' in args:
            assert 'Package upgrades were skipped by --no-upgrade' in result.stderr
        calls = (path / 'calls').read_text().splitlines()
        apt = [c for c in calls if c.startswith('apt ')]
        expected = ([] if '--no-upgrade' in args else ['update', 'dist-upgrade'])
        expected += ['update', 'install', 'update']
        if second:
            expected += ['upgrade']
        if '--autoremove' in args:
            expected += ['autoremove']
        expected += ['clean']
        if fail_apt:
            expected = expected[:expected.index(fail_apt) + 1]
        kinds = ('update', 'dist-upgrade', 'install', 'upgrade', 'autoremove', 'clean')
        assert [next(k for k in kinds if k in c.split()) for c in apt] == expected

        full = [c for c in apt if ' dist-upgrade' in c]
        extra = [c for c in apt if ' upgrade ' in c]
        assert len(full) == int('--no-upgrade' not in args and fail_apt != 'update')
        assert len(extra) == int(second)
        for call in full + extra:
            for option in ('--no-remove', '-y', 'DPkg::Lock::Timeout=0',
                           'Dpkg::Options::=--force-confdef', 'Dpkg::Options::=--force-confold'):
                assert option in call
        if extra:
            assert '--with-new-pkgs' in extra[0]
        if success or mode in ('enable-failure', 'partial-failure', 'unconfirmed', 'verify-failure'):
            install = next(c for c in apt if ' install ' in c)
            assert 'ubuntu-pro-client' in install
            assert calls.index('key-check') < calls.index('swap') < calls.index(apt[0])
            assert calls[calls.index('os') + 1] == 'startup-wait' and calls.index('startup-wait') < calls.index('archives') < calls.index('keys')
            if full:
                assert calls.index(full[0]) < calls.index(install)
            assert calls.index(install) < calls.index('network') < calls.index('timezone')
            if '--nopro' in args:
                assert not any(c.startswith('pro ') for c in calls)
            else:
                pro_calls = [i for i, c in enumerate(calls) if c.startswith('pro ')]
                assert calls.index('timezone') < min(pro_calls)
                post_update = next(i for i in range(max(pro_calls) + 1, len(calls))
                                   if calls[i].startswith('apt ') and calls[i].endswith(' update'))
                if extra:
                    assert post_update < calls.index(extra[0])
            removals = [c for c in apt if ' autoremove ' in c]
            assert len(removals) == int('--autoremove' in args)
            clean = next(c for c in apt if c.endswith(' clean'))
            assert apt[-1] == clean
            if removals:
                assert calls.index(install) < calls.index(removals[0]) < calls.index(clean)
                assert any(c.startswith('mark manual ') for c in calls[:calls.index(removals[0])])
                if extra:
                    assert calls.index(extra[0]) < calls.index(removals[0])
            assert calls[-9:] == ['systemd', 'ssh', 'dns', 'sysctl', 'unattended', 'ufw', 'fail2ban', 'journald', 'report']
        else:
            assert 'report' not in calls and 'ssh' not in calls
            assert apt[-1].split().count(fail_apt) == 1
        print(f'PASS: APT/Pro MOCK {name}; order, upgrade/removal gates and errors')

# Exercise cleanup through main, including the final failed-check exit path.
with tempfile.TemporaryDirectory() as directory:
    isolated = main.replace('/run/lock/vps-bootstrap-proms.lock', directory + '/lock')
    isolated = isolated.replace('/run/vps-bootstrap-proms.XXXXXX', directory + '/state.XXXXXX')
    database = pathlib.Path(directory, 'dpkg')
    database.mkdir()
    status = database / 'status'
    if os.geteuid() == 0:
        status.mkdir()  # A read error even when running as root.
    else:
        status.touch(mode=0)
    removal_mocks = r'''
dpkg-query() {
  local pkg=${@: -1} wanted=install
  if [[ $pkg == systemd ]]; then
    case $QUERY_ERROR in
      read) command dpkg-query --admindir="$TEST_DPKG_DB" "$@"; return $? ;;
      fatal) printf 'install ok installed\n'
             printf 'CI_SECRET_CANARY\n' >&2
             return 126 ;;
    esac
    wanted=hold
  fi
  case " $INSTALLED_PACKAGES " in
    *" $pkg "*) printf '%s ok installed\n' "$wanted"; return 0 ;;
  esac
  case $pkg in
    curl) printf 'deinstall ok config-files\n' ;;
    *) return 1 ;;
  esac
}
apt-mark() {
  record "mark $*"
  if [[ $2 == "$FAIL_MARK" ]]; then
    printf 'apt-mark failure with CI_SECRET_CANARY\n' >&2
    return 42
  fi
}
apt-get() {
  case " $* " in
    *' autoremove --purge '*) record remove ;;
    *' autoremove '*) record remove-without-purge ;;
    *' clean '*) record clean ;;
  esac
}
'''
    for name, opt_in, installed, mark_failure, query_error, query_rc in (
        ('failed-single', True, 'systemd', 'systemd', '', 0),
        ('failed-among-several', True, 'openssh-server systemd curl', 'systemd', '', 0),
        ('database-read-error', True, 'openssh-server curl', '', 'read', 2),
        ('unexpected-query-error', True, 'openssh-server curl', '', 'fatal', 126),
        ('several-marked', True, 'openssh-server systemd curl', '', '', 0),
        ('none-installed', True, '', '', '', 0),
        ('omitted-flag', False, 'systemd', '', '', 0),
    ):
        path = pathlib.Path(directory, name)
        path.mkdir()
        args = '--nopro --no-upgrade' + (' --autoremove' if opt_in else '')
        failed = bool(mark_failure or query_rc)
        result = run(prefix + isolated + mocks + removal_mocks + f'\nmain {args}',
                     success=not failed,
                     env={'APT_TEST_DIR': str(path), 'INSTALLED_PACKAGES': installed,
                          'FAIL_MARK': mark_failure, 'QUERY_ERROR': query_error,
                          'TEST_DPKG_DB': str(database), 'UBUNTU_PRO_TOKEN': ''})
        marks = [f'mark manual {pkg}' for pkg in installed.split()] if opt_in else []
        expected = marks + (['remove'] if opt_in and not failed else []) + ['clean', 'report']
        calls = (path / 'calls').read_text().splitlines()
        assert [c for c in calls if c.startswith(('mark ', 'remove')) or c in ('clean', 'report')] == expected
        assert re.search(r'\[✓\] APT cache\s+cleaned', result.stdout)
        assert result.returncode == int(failed)
        assert ('RESULT: FAILED' if failed else 'RESULT: SUCCESS') in result.stdout
        if mark_failure:
            assert f'FAILED CHECK: apt-mark manual failed for {mark_failure} (exit 42)' in result.stderr
        if query_rc:
            assert f'FAILED CHECK: dpkg-query failed for systemd (exit {query_rc})' in result.stderr
        if failed:
            assert 'autoremove skipped' in result.stderr
        else:
            assert 'FAILED CHECK:' not in result.stderr
        print(f'PASS: critical package protection MOCK {name}')

# A later vendor-unit repair also installs a package and needs to clean its cache.
with tempfile.TemporaryDirectory() as directory:
    repair = re.search(r'^ensure_apt_units\(\) \{\n.*?^\}', SOURCE, re.M | re.S).group()
    repair = re.sub(r'/(?:usr/)?lib/systemd/system/', directory + '/', repair)
    code = prefix + repair + r'''
apt_run() {
  case " $* " in
    *' install apt '*)
      local unit
      for unit in apt-daily.timer apt-daily-upgrade.timer apt-daily.service apt-daily-upgrade.service; do
        printf 'unit\n' > "$APT_TEST_DIR/$unit"
      done
      ;;
    *' clean '*) return "$CACHE_RC" ;;
    *) return 99 ;;
  esac
}
summary_set apt_cache ok cleaned
ensure_apt_units
final_summary
'''
    for rc, status in (('0', r'\[✓\] APT cache\s+cleaned'), ('100', r'\[✗\] APT cache\s+cleanup failed')):
        for fixture in pathlib.Path(directory).iterdir():
            fixture.unlink()
        result = run(code, env={'APT_TEST_DIR': directory, 'CACHE_RC': rc})
        assert re.search(status, result.stdout)
print('PASS: APT cache cleanup after vendor-unit repair MOCK success and failure')

# Real hidden TTY input feeding the real Pro function, with host/APT mocks above.
with tempfile.TemporaryDirectory() as directory:
    path = pathlib.Path(directory)
    calls = path / 'calls'
    lock = path / 'lock'
    machine_id = path / 'machine-id'
    isolated = main.replace('/run/lock/vps-bootstrap-proms.lock', str(lock))
    isolated = isolated.replace('/run/vps-bootstrap-proms.XXXXXX', directory + '/state.XXXXXX')
    isolated_pro = pro_function.replace('/etc/machine-id', str(machine_id))
    token_mocks = r'''
# Every mocked stage checks a real child's environment, without printing secrets.
systemd-machine-id-setup() {
  printf 'setup\n' >> "$APT_TEST_DIR/calls"
  case ${MACHINE_ID_MODE:-success} in
    success) printf '%s\n' '00112233445566778899aabbccddeeff' > "$MACHINE_ID_PATH" ;;
    no-file) : ;;
    fail) return 1 ;;
    *) exit 99 ;;
  esac
}
record() {
  python3 -c 'import os; assert "UBUNTU_PRO_TOKEN" not in os.environ'
  printf '%s\n' "$*" >> "$APT_TEST_DIR/calls"
}
eval "$(declare -f pro | sed '1s/^pro /original_pro /')"
pro() {
  if [[ $1 == attach ]]; then
    [[ "$*" == "attach --no-auto-enable --attach-config $STATE_DIR/pro-attach.yaml" ]] || exit 99
    python3 - "$STATE_DIR/pro-attach.yaml" <<'CHECK'
import json, pathlib, sys
p = pathlib.Path(sys.argv[1])
assert json.loads(p.read_text()) == {"token": "CI_SECRET_CANARY"}
assert p.stat().st_mode & 0o077 == 0
CHECK
    record attach
    touch "$APT_TEST_DIR/pro-attached"
  elif [[ -e "$APT_TEST_DIR/pro-attached" ]]; then
    printf '{"attached":true,"services":[{"name":"esm-infra","status":"enabled"},{"name":"esm-apps","status":"enabled"},{"name":"livepatch","status":"enabled"}]}'
  else
    original_pro "$@"
  fi
}
final_report() {
  [[ -z ${UBUNTU_PRO_TOKEN+x} && ! -e "$STATE_DIR/pro-attach.yaml" ]] || exit 99
  [[ ${#FAILED_CHECKS[@]} == 0 ]] || exit 98
  record report
}
'''
    for name, args, answer, inherited, mode, prompts, attaches in (
        ('typed', '--reboot', b'CI_SECRET_CANARY\n', '', 'unattached', 1, 1),
        ('empty', '--reboot', b'\n', '', 'unattached', 1, 0),
        ('eof', '--reboot', b'\x04', '', 'unattached', 1, 0),
        ('partial-eof', '--reboot', b'partial\x04\x04', '', 'unattached', 1, 0),
        ('environment', '--reboot', b'wrong\n', 'CI_SECRET_CANARY', 'unattached', 0, 1),
        ('attached', '--reboot', b'CI_SECRET_CANARY\n', '', 'existing', 1, 0),
        ('nopro', '--nopro', b'', 'CI_SECRET_CANARY', 'unattached', 0, 0),
        ('nopro-reboot', '--nopro --reboot', b'', '', 'unattached', 0, 0),
        ('help', '--help', b'', '', 'unattached', 0, 0),
        ('short-help', '-h', b'', '', 'unattached', 0, 0),
        ('noninteractive', '--reboot </dev/null', b'', '', 'unattached', 0, 0),
    ):
        calls.write_text('')
        lock.unlink(missing_ok=True)
        (path / 'pro-attached').unlink(missing_ok=True)
        machine_id.unlink(missing_ok=True)
        code = (prefix + isolated_pro + '\n' + isolated + mocks + token_mocks +
                f'\nexport APT_TEST_DIR={shlex.quote(directory)}; '
                f'export MACHINE_ID_PATH={shlex.quote(str(machine_id))}; '
                f'PRO_MODE={mode}; main {args}')
        # Set inherited token before sourcing, just as with a process environment.
        code = f'export UBUNTU_PRO_TOKEN={shlex.quote(inherited)}; ' + code
        output = terminal(code, token_answer=answer)
        trace = calls.read_text().splitlines()
        assert 'CI_SECRET_CANARY' not in output + calls.read_text()
        assert output.count('Ubuntu Pro token (Enter to skip):') == prompts
        assert trace.count('attach') == attaches
        assert (path / 'pro-attached').exists() == bool(attaches)
        assert machine_id.exists() == bool(attaches)
        if attaches:
            assert trace.index('timezone') < trace.index('attach')
        if prompts:
            assert trace[:3] == ['root', 'inputs', 'os']
        print(f'PASS: early Pro token MOCK {name}')

# Pro attachment must initialize a missing machine ID before writing a token or attaching.
with tempfile.TemporaryDirectory() as directory:
    machine_id = pathlib.Path(directory) / 'machine-id'
    calls = pathlib.Path(directory) / 'calls'
    isolated_pro = pro_function.replace('/etc/machine-id', str(machine_id))
    pro_mock = r'''
pro_field() {
  python3 -c 'import json,sys; data=json.load(sys.stdin); name=sys.argv[1]; value=data["attached"] if name == "attached" else next((service["status"] for service in data["services"] if service["name"] == name), "unavailable"); print(str(value).lower() if isinstance(value, bool) else value)' "$1"
}
pro() {
  printf '%s\n' "$1" >> "$PRO_TEST_CALLS"
  if [[ $1 == attach ]]; then
    [[ -s "$PRO_TEST_MACHINE_ID" ]] || exit 91
    [[ -e "$STATE_DIR/pro-attach.yaml" ]] || exit 92
    touch "$STATE_DIR/attached"
    printf 'attach\n' >> "$PRO_TEST_ORDER"
    return 0
  fi
  if [[ -e "$STATE_DIR/attached" ]]; then
    printf '{"attached":true,"services":[{"name":"esm-infra","status":"enabled"},{"name":"esm-apps","status":"enabled"},{"name":"livepatch","status":"enabled"}]}'
  else
    printf '{"attached":false,"services":[]}'
  fi
}
systemd-machine-id-setup() {
  printf 'setup\n' >> "$PRO_TEST_CALLS"
  printf 'setup\n' >> "$PRO_TEST_ORDER"
  case ${MACHINE_ID_MODE:-create} in
    create) printf '%s\n' '00112233445566778899aabbccddeeff' > "$PRO_TEST_MACHINE_ID" ;;
    fail) return 1 ;;
    no-file) : ;;
    *) exit 99 ;;
  esac
}
configure_ubuntu_pro
printf '%s\n' "${#FAILED_CHECKS[@]}" > "$PRO_TEST_FAILED_COUNT"
printf '%s\n' "${SUMMARY_STATE[pro]:-}" > "$PRO_TEST_PRO_STATE"
printf '%s\n' "${FAILED_CHECKS[@]}" > "$PRO_TEST_FAILURES"
'''
    def invoke_pro(name, *, existing=None, setup='create', token='CI_SECRET_CANARY',
                   configure=True, attached=False):
        machine_id.unlink(missing_ok=True)
        if existing is not None:
            machine_id.write_text(existing)
        calls.write_text('')
        order = pathlib.Path(directory) / 'order'
        order.unlink(missing_ok=True)
        state_dir = pathlib.Path(directory) / name
        state_dir.mkdir(exist_ok=True)
        for item in state_dir.iterdir():
            item.unlink()
        if attached:
            (state_dir / 'attached').touch()
        env = {'PRO_TEST_DIR': str(state_dir), 'PRO_TEST_CALLS': str(calls),
               'PRO_TEST_ORDER': str(order), 'PRO_TEST_MACHINE_ID': str(machine_id),
               'MACHINE_ID_MODE': setup,
               'PRO_TEST_FAILED_COUNT': str(state_dir / 'failed-count'),
               'PRO_TEST_PRO_STATE': str(state_dir / 'pro-state'),
               'PRO_TEST_FAILURES': str(state_dir / 'failures')}
        shell = (isolated_pro + '\n' +
                 f'CONFIGURE_PRO={int(configure)}; UBUNTU_PRO_TOKEN={shlex.quote(token)}; '
                 'STATE_DIR=$PRO_TEST_DIR;\n' + pro_mock)
        shell = ("source /dev/null; trap - EXIT; "
                 + "declare -a FAILED_CHECKS=() WARNINGS=(); declare -A SUMMARY_STATE=() SUMMARY_DETAIL=(); "
                 + "fail_check() { printf 'FAILED CHECK: %s\\n' \"$*\" >&2; printf '%s\\n' \"$*\" >> \"$PRO_TEST_FAILURES\"; FAILED_CHECKS+=(\"$*\"); }; "
                 + "warn() { :; }; log() { :; }; pass_check() { :; }; summary_set() { SUMMARY_STATE[$1]=$2; SUMMARY_DETAIL[$1]=$3; }; "
                 + shell)
        result = run(shell, env=env)
        trace = calls.read_text().splitlines()
        return (result, trace, order.read_text().splitlines() if order.exists() else [],
                int((state_dir / 'failed-count').read_text()),
                (state_dir / 'pro-state').read_text().strip(),
                (state_dir / 'failures').read_text().splitlines())

    result, trace, order, failed_count, pro_state, failures = invoke_pro(
        'existing', existing='original-machine-id\n', token='CI_SECRET_CANARY')
    assert 'setup' not in trace and machine_id.read_text() == 'original-machine-id\n'
    assert trace.count('attach') == 1
    assert failed_count == 0 and (pathlib.Path(directory) / 'existing/attached').exists()
    print('PASS: existing machine-id is preserved')

    for name in ('missing', 'empty'):
        result, trace, order, failed_count, pro_state, failures = invoke_pro(
            name, existing='' if name == 'empty' else None)
        assert trace.count('setup') == 1 and trace.count('attach') == 1
        assert order.index('setup') < order.index('attach')
        assert machine_id.read_text() == '00112233445566778899aabbccddeeff\n'
        assert failed_count == 0 and (pathlib.Path(directory) / name / 'attached').exists()
        print(f'PASS: {name} machine-id initialized before Pro attachment')

    for name, setup in (('setup-failure', 'fail'), ('setup-no-file', 'no-file')):
        result, trace, order, failed_count, pro_state, failures = invoke_pro(name, setup=setup)
        assert trace == ['status', 'setup'] and 'attach' not in trace
        expected = 'Failed to initialize machine ID before Ubuntu Pro attachment'
        assert expected in result.stderr and failures == [expected]
        assert failed_count == 1 and pro_state == 'fail'
        assert not (pathlib.Path(directory) / name / 'pro-attach.yaml').exists()
        print(f'PASS: {name} prevents registration and attach-config creation')

    for name, token, configure, attached in (
            ('nopro', 'CI_SECRET_CANARY', False, False),
            ('no-token', '', True, False),
            ('already-attached', 'CI_SECRET_CANARY', True, True)):
        result, trace, order, failed_count, pro_state, failures = invoke_pro(
            name, token=token, configure=configure, attached=attached)
        assert 'setup' not in trace and 'attach' not in trace and not machine_id.exists()
        assert failed_count == 0
        assert (pathlib.Path(directory) / name / 'attached').exists() == attached
        if name in ('nopro', 'no-token'):
            assert pro_state == {'nopro': 'info', 'no-token': 'warn'}[name]
        print(f'PASS: {name} skips machine-id initialization')

# Exercise the real APT transaction and unit helpers with disposable paths and
# a stateful systemctl double. No host units, APT configuration or packages change.
update_helpers = '\n'.join(
    re.search(r'^' + name + r'\(\) \{\n.*?(?=^[a-z_]+\(\) \{|\Z)', SOURCE, re.M | re.S).group()
    for name in ('configure_unattended_upgrades', 'configure_apt_timers', 'verify_apt_timer'))
update_mocks = r'''
declare -A enabled=() active=()
units=(apt-daily.timer apt-daily-upgrade.timer apt-daily.service apt-daily-upgrade.service unattended-upgrades.service)
for unit in "${units[@]}"; do
  enabled[$unit]=$INITIAL_ENABLED
  active[$unit]=$INITIAL_ACTIVE
done
# APT workers normally have static enablement and must never be stopped.
if [[ $INITIAL_ENABLED == enabled* ]]; then
  enabled[apt-daily.service]=static
  enabled[apt-daily-upgrade.service]=static
fi
ensure_apt_units() { :; }
backup_file() { :; }
python3() {
  if [[ ${2:-} == 03:13 ]]; then
    cat >/dev/null
    [[ $FAULT != config ]]
  else
    command python3 "$@"
  fi
}
systemctl() {
  printf '%s\n' "$*" >> "$UPDATE_TEST_DIR/calls"
  local action=$1 unit=${@: -1} runtime=0 quiet=0
  shift
  case " $* " in *' --runtime '*) runtime=1 ;; esac
  case " $* " in *' --quiet '*) quiet=1 ;; esac
  case "$action" in
    daemon-reload) return 0 ;;
    is-enabled)
      (( quiet )) || printf '%s\n' "${enabled[$unit]}"
      [[ ${enabled[$unit]} == enabled* || ${enabled[$unit]} == static ]]
      return ;;
    is-active)
      (( quiet )) || printf '%s\n' "${active[$unit]}"
      [[ ${active[$unit]} == active ]]
      return ;;
    show)
      unit=$1
      case "$3" in
        LoadState) printf 'loaded\n' ;;
        RandomizedDelayUSec) printf '0\n' ;;
        Persistent) printf 'yes\n' ;;
        AccuracyUSec) printf '1s\n' ;;
        TimersCalendar)
          local clock=02:40
          [[ $unit != apt-daily-upgrade.timer ]] || clock=02:50
          printf '{ OnCalendar=*-*-* %s:00 Europe/Moscow ; next_elapse=unused }\n' "$clock" ;;
        TimersMonotonic) : ;;
        NextElapseUSecRealtime)
          local clock=02:40
          [[ $unit != apt-daily-upgrade.timer ]] || clock=02:50
          printf '2030-01-01 %s:00 +0300\n' "$clock" ;;
        *) return 99 ;;
      esac
      return 0 ;;
  esac
  for unit in "$@"; do
    [[ $unit != --* ]] || continue
    case "$action" in
      unmask)
        if [[ ${enabled[$unit]} == masked && $runtime == 0 ||
              ${enabled[$unit]} == masked-runtime && $runtime == 1 ]]; then
          enabled[$unit]=disabled
        fi ;;
      enable)
        [[ ${enabled[$unit]} != masked* ]] || return 1
        if [[ $unit == unattended-upgrades.service && " $* " == *' --now '* ]]; then
          [[ $FAULT != unmask-failure ]] || return 1
          if [[ $FAULT == concurrent ]]; then active[apt-daily.service]=active; fi
        fi
        enabled[$unit]=enabled
        (( ! runtime )) || enabled[$unit]=enabled-runtime
        if [[ " $* " == *' --now '* ]]; then active[$unit]=active; fi
        if [[ $unit == unattended-upgrades.service && " $* " == *' --now '* ]]; then
          [[ $FAULT != enable && $FAULT != restore && $FAULT != silent-restore && $FAULT != concurrent ]] || return 1
          [[ $FAULT != inactive ]] || active[$unit]=inactive
          [[ $FAULT != disabled ]] || enabled[$unit]=disabled
        fi ;;
      disable) enabled[$unit]=disabled ;;
      mask)
        if [[ $unit == unattended-upgrades.service && $FAULT == restore ]]; then return 1; fi
        if [[ $unit == unattended-upgrades.service && $FAULT == silent-restore ]]; then continue; fi
        enabled[$unit]=masked
        (( ! runtime )) || enabled[$unit]=masked-runtime ;;
      restart|start) active[$unit]=active ;;
      stop)
        [[ $unit != apt-daily.service && $unit != apt-daily-upgrade.service ]] || return 99
        active[$unit]=inactive ;;
      *) return 99 ;;
    esac
  done
  return 0
}
'''
with tempfile.TemporaryDirectory() as directory:
    for name, initial_enabled, initial_active, fault, recovered in (
        ('masked-success', 'masked', 'inactive', '', True),
        ('noble-masked-success', 'masked', 'inactive', '', True),
        ('runtime-success', 'masked-runtime', 'inactive', '', True),
        ('masked-enable-failure', 'masked', 'inactive', 'enable', True),
        ('runtime-enable-failure', 'masked-runtime', 'inactive', 'enable', True),
        ('failure-after-unmask', 'masked', 'inactive', 'unmask-failure', True),
        ('inactive-after-enable', 'masked', 'inactive', 'inactive', True),
        ('disabled-after-enable', 'masked', 'inactive', 'disabled', True),
        ('enabled-active', 'enabled', 'active', '', True),
        ('enabled-active-failure', 'enabled', 'active', 'enable', True),
        ('runtime-enabled-failure', 'enabled-runtime', 'active', 'enable', True),
        ('config-failure', 'masked', 'inactive', 'config', True),
        ('restore-command-failure', 'masked', 'inactive', 'restore', False),
        ('restore-state-mismatch', 'masked', 'inactive', 'silent-restore', False),
        ('concurrent-apt-preserved', 'masked', 'inactive', 'concurrent', False),
    ):
        path = pathlib.Path(directory) / name
        for sub in ('etc/apt/apt.conf.d', 'etc/systemd/system', 'state'):
            (path / sub).mkdir(parents=True, exist_ok=True)
        original = path / 'etc/apt/apt.conf.d/20auto-upgrades'
        original.write_text('# original fixture\n')
        isolated = update_helpers.replace('/etc/', str(path / 'etc') + '/')
        result = run(prefix + isolated + update_mocks + r'''
STATE_DIR=$UPDATE_TEST_DIR/state
VERSION_CODENAME=$UPDATE_CODENAME
verify_update_result() {
  if [[ -z $FAULT ]]; then
    [[ ${#FAILED_CHECKS[@]} == 0 && ${SUMMARY_STATE[updates]} == ok && -z $TX_SERVICE ]]
    for unit in apt-daily.timer apt-daily-upgrade.timer unattended-upgrades.service; do
      [[ ${enabled[$unit]} == enabled && ${active[$unit]} == active ]]
    done
    configure_unattended_upgrades
    [[ ${#FAILED_CHECKS[@]} == 0 && -z $TX_SERVICE ]]
  else
    [[ ${#FAILED_CHECKS[@]} -gt 0 && ${SUMMARY_STATE[updates]} == fail ]]
    [[ $(cat "$UPDATE_TEST_DIR/etc/apt/apt.conf.d/20auto-upgrades") == '# original fixture' ]]
    if [[ $RECOVERED == True ]]; then
      [[ -z $TX_SERVICE && $TX_RECOVERY_INCOMPLETE == 0 ]]
      for unit in "${units[@]}"; do
        [[ ${enabled[$unit]} == "${APT_UNIT_ENABLED[$unit]}" ]]
        [[ ${active[$unit]} == "${APT_UNIT_ACTIVE[$unit]}" ]]
      done
    else
      [[ $TX_SERVICE == apt-timers && $TX_RECOVERY_INCOMPLETE == 1 ]]
      [[ -f $STATE_DIR/tx-0 ]]
      [[ ${FAILED_CHECKS[*]} == *'rollback incomplete'* ]]
    fi
  fi
  printf 'RESULT_VERIFIED\n'
}
# A failed recovery must exit before subsequent stages can overwrite snapshots.
# Keep errexit enabled for the actual activation, including enable --now failure.
trap 'verify_update_result' EXIT
configure_unattended_upgrades
printf 'CONFIGURATION_RETURNED\n'
''', success=recovered, env={'UPDATE_TEST_DIR': str(path), 'INITIAL_ENABLED': initial_enabled,
          'INITIAL_ACTIVE': initial_active, 'FAULT': fault, 'RECOVERED': str(recovered),
          'UPDATE_CODENAME': 'noble' if name.startswith('noble-') else 'resolute'})
        output = result.stdout + result.stderr
        calls = (path / 'calls').read_text()
        assert 'RESULT_VERIFIED' in output
        assert ('CONFIGURATION_RETURNED' in output) == recovered
        assert ('ERROR at line' in output) == (not recovered)
        assert not re.search(r'^(stop|restart) apt-daily(?:-upgrade)?\.service$', calls, re.M)
        if fault:
            assert ('Rollback completed: apt-timers' in output) == recovered
        else:
            config = (path / 'etc/apt/apt.conf.d/90-proms-unattended-upgrades').read_text()
            assert 'Automatic-Reboot-Time "03:13"' in config
            assert 'vps-tools --refresh-nginx-policy' in config
            for origin in ('-security', '-updates', '-apps-security', '-infra-security'):
                assert origin in config
            for unit, clock in (('apt-daily.timer', '02:40'), ('apt-daily-upgrade.timer', '02:50')):
                config = (path / f'etc/systemd/system/{unit}.d/90-proms-schedule.conf').read_text()
                assert f'OnCalendar=*-*-* {clock}:00 Europe/Moscow' in config
                assert 'RandomizedDelaySec=0' in config and 'Persistent=true' in config
        print(f'PASS: unattended-upgrades transaction MOCK {name}')

# Real read-only lock probe with disposable lock paths and a real fcntl holder.
probe = re.search(r'^package_manager_busy\(\) \{\n.*?^\}', SOURCE, re.M | re.S).group()
with tempfile.TemporaryDirectory() as directory:
    root = pathlib.Path(directory)
    isolated = probe
    for name in ('/var/lib/dpkg/lock-frontend', '/var/lib/dpkg/lock',
                 '/var/lib/apt/lists/lock', '/var/cache/apt/archives/lock'):
        isolated = isolated.replace(f"'{name}'", repr(str(root / name.strip('/').replace('/', '_'))))
    lists = root / 'var_lib_apt_lists_lock'
    fake = root / 'bin'
    fake.mkdir()
    (fake / 'cloud-init').write_text('#!/bin/sh\nprintf \'%s\' "$CLOUD_INIT_JSON"\n')
    (fake / 'cloud-init').chmod(0o755)

    def probe_run(scope='', cloud=None):
        code = prefix + isolated + f'\nPATH={shlex.quote(str(fake))}:$PATH\n' if cloud else prefix + isolated + '\n'
        code += f'rc=0; package_manager_busy {scope} || rc=$?; printf "rc=%s\\n" "$rc"'
        return run(code, env={'CLOUD_INIT_JSON': cloud or ''}).stdout

    assert 'rc=0' in probe_run()  # Missing lock files are skipped.
    lists.touch()
    assert 'rc=0' in probe_run()
    holder = subprocess.Popen(['python3', '-c', 'import fcntl,sys; f=open(sys.argv[1],"r+b"); '
                               'fcntl.lockf(f,fcntl.LOCK_EX); print("ready",flush=True); sys.stdin.read()',
                               str(lists)], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    try:
        assert holder.stdout.readline().strip() == 'ready'
        output = probe_run()
        assert 'rc=75' in output and f'apt lock {lists} held by python3' in output, output
    finally:
        holder.stdin.close()
        holder.wait(timeout=10)
    assert 'rc=0' in probe_run()
    for status, rc in (('running', 75), ('done', 0), ('disabled', 0), ('error', 0), ('surprise', 1)):
        output = probe_run('cloud-init', '{"status": "%s"}' % status)
        assert f'rc={rc}' in output, (status, output)
        assert ('cloud-init (still running)' in output) == (rc == 75)
    assert 'rc=1' in probe_run('cloud-init', 'not json')
    lists.unlink()
    lists.mkdir()  # Unexpected lock path type: fail safely.
    assert 'rc=1' in probe_run()
    lists.rmdir()
    lists.symlink_to(root / 'elsewhere')
    assert 'rc=1' in probe_run()
print('PASS: real fcntl lock probe, holder name, cloud-init states and fail-safe paths')

# Wait loop with a scripted probe; no sleeping beyond zero-second polls.
wait_mock = r'''
APT_WAIT_POLL=0
package_manager_busy() {
  local n; n=$(cat "$WAIT_TEST_DIR/n" 2>/dev/null || echo 0); echo $((n + 1)) > "$WAIT_TEST_DIR/n"
  case "$WAIT_MODE" in
    error) return 1 ;;
    always) echo 'apt lock /var/lib/apt/lists/lock held by unattended-upgr'; return 75 ;;
    *) (( n >= 2 )) && return 0; echo 'apt lock /var/lib/apt/lists/lock held by unattended-upgr'; return 75 ;;
  esac
}
'''
with tempfile.TemporaryDirectory() as directory:
    for mode, timeout, stage, success, expected in (
        ('release', '1800', '', True, 'Package manager is free after'),
        ('always', '0', '', False, 'No system changes were made.'),
        ('always', '0', 'Base packages', False, 'This command was not started.'),
        ('error', '1800', '', False, 'Cannot inspect cloud-init/APT lock state'),
    ):
        pathlib.Path(directory, 'n').unlink(missing_ok=True)
        result = run(prefix + wait_mock + f'APT_WAIT_TIMEOUT={timeout}; CURRENT_STAGE={shlex.quote(stage)}; '
                     'wait_package_manager "the test step" cloud-init; echo WAIT_RETURNED',
                     success=success, env={'WAIT_TEST_DIR': directory, 'WAIT_MODE': mode})
        output = result.stdout + result.stderr
        assert expected in output, output
        assert ('WAIT_RETURNED' in output) == success
        if mode != 'error':
            assert 'Waiting for apt lock /var/lib/apt/lists/lock held by unattended-upgr before: the test step' in output
            assert 'Worst case for a whole run' in output
        if mode == 'always':
            assert 'Timed out after 0s waiting for apt lock' in output and 'APT_WAIT_TIMEOUT' in output
        print(f'PASS: wait MOCK {mode} {stage or "startup"}')

# Exercise the real wait and retry loops together with an external apt-get double.
with tempfile.TemporaryDirectory() as directory:
    path = pathlib.Path(directory)
    fake_apt = path / 'apt-get'
    fake_apt.write_text(r'''#!/bin/bash
printf 'apt\n' >> "$APT_TEST_DIR/calls"
if [[ " $* " != *' DPkg::Lock::Timeout=0 '* ]]; then
  printf 'E: APT internal lock wait was not disabled\n' >&2
  exit 99
fi
if [[ $WAIT_MODE == race* && ! -e "$APT_TEST_DIR/raced" ]]; then
  touch "$APT_TEST_DIR/raced"
  printf 'E: Could not get lock /var/lib/dpkg/lock-frontend\n' >&2
  exit 100
fi
if [[ $WAIT_MODE == slow ]]; then
  trap 'echo interrupted >> "$APT_TEST_DIR/calls"; exit 99' TERM INT
  /bin/sleep 2
fi
printf 'completed\n' >> "$APT_TEST_DIR/calls"
''')
    fake_apt.chmod(0o700)
    integration_mock = r'''
PATH=$APT_TEST_DIR:$PATH
STATE_DIR=$APT_TEST_DIR
APT_WAIT_POLL=1
package_manager_busy() {
  local n; n=$(grep -c '^probe' "$APT_TEST_DIR/calls" || :)
  printf 'probe\n' >> "$APT_TEST_DIR/calls"
  case "$WAIT_MODE:$n" in
    held:*|release:0|deadline:0|race-release:1|race-held:[1-9]*|race-shared:0|race-shared:[2-9]*)
      echo 'apt lock /var/lib/dpkg/lock-frontend held by unattended-upgr'
      return 75 ;;
  esac
}
sleep() {
  printf 'wait %s\n' "$1" >> "$APT_TEST_DIR/calls"
  SECONDS=$((SECONDS + $1))
}
SECONDS=0
apt_run -y install curl
echo next >> "$APT_TEST_DIR/calls"
'''
    for mode, budget, expected, success in (
        ('free', 0, ['probe', 'apt', 'completed', 'next'], True),
        ('release', 3, ['probe', 'wait 1', 'probe', 'apt', 'completed', 'next'], True),
        ('held', 1, ['probe', 'wait 1', 'probe'], False),
        ('deadline', 1, ['probe', 'wait 1', 'probe'], False),
        ('race-release', 4, ['probe', 'apt', 'probe', 'wait 1', 'probe', 'apt', 'completed', 'next'], True),
        ('race-held', 1, ['probe', 'apt', 'probe', 'wait 1', 'probe'], False),
        ('race-shared', 2, ['probe', 'wait 1', 'probe', 'apt', 'probe', 'wait 1', 'probe'], False),
        ('race-zero', 0, ['probe', 'apt'], False),
        ('slow', 1, ['probe', 'apt', 'completed', 'next'], True),
    ):
        calls = path / 'calls'
        calls.write_text('')
        (path / 'raced').unlink(missing_ok=True)
        started = time.monotonic()
        result = run(prefix + integration_mock, success=success, timeout=8,
                     env={'APT_TEST_DIR': directory, 'APT_WAIT_TIMEOUT': str(budget), 'WAIT_MODE': mode})
        assert calls.read_text().splitlines() == expected, (mode, calls.read_text())
        if not success:
            assert 'APT_WAIT_TIMEOUT' in result.stderr
        if mode.startswith('race'):
            assert 'E: Could not get lock' in result.stderr
        if mode == 'slow':
            assert time.monotonic() - started > budget
        print(f'PASS: shared APT lock budget MOCK {mode}')

# Real apt_run retry policy with a mocked apt-get; the real ERR trap stays active.
apt_mock = r'''
STATE_DIR=$APT_RUN_DIR
wait_package_manager() { echo "wait $3" >> "$APT_RUN_DIR/calls"; }
apt-get() {
  local n; n=$(grep -c '^apt ' "$APT_RUN_DIR/calls" 2>/dev/null || :)
  echo "apt $*" >> "$APT_RUN_DIR/calls"
  IFS=, read -ra plan <<< "$APT_PLAN"
  case "${plan[$n]:-ok}" in
    ok) echo 'Reading package lists... Done'; return 0 ;;
    lists) echo 'E: Could not get lock /var/lib/apt/lists/lock. It is held by process 1 (apt-get)' >&2
           echo 'E: Unable to lock directory /var/lib/apt/lists/' >&2; return 100 ;;
    frontend) echo 'E: Unable to acquire the dpkg frontend lock (/var/lib/dpkg/lock-frontend), is another process using it?' >&2; return 100 ;;
    archives) echo 'E: Could not get lock /var/cache/apt/archives/lock. It is held by process 1 (apt-get)' >&2
              echo 'E: Unable to lock directory /var/cache/apt/archives/' >&2; return 100 ;;
    release) echo "E: The repository 'http://example.invalid noble Release' does not have a Release file." >&2; return 100 ;;
    download) echo 'E: Failed to fetch http://example.invalid/InRelease  404  Not Found' >&2; return 100 ;;
    mixed) echo 'E: Could not get lock /var/lib/apt/lists/lock. It is held by process 1 (apt-get)' >&2
           echo 'E: Failed to fetch http://example.invalid/InRelease  404  Not Found' >&2; return 100 ;;
    silent) return 1 ;;
  esac
}
'''
with tempfile.TemporaryDirectory() as directory:
    for name, command, plan, success, attempts in (
        ('update-lock-retry', 'apt_update', 'lists', True, 2),
        ('install-frontend-retry', 'apt_run -y install curl', 'frontend', True, 2),
        ('archives-two-retries', 'apt_run -y dist-upgrade', 'archives,archives', True, 3),
        ('clean-archives-retry', 'apt_clean_cache', 'archives', True, 2),
        ('lock-limit', 'apt_update', 'lists,lists,lists,ok', False, 3),
        ('permanent', 'apt_update', 'release', False, 1),
        ('download', 'apt_update', 'download', False, 1),
        ('mixed', 'apt_update', 'mixed', False, 1),
        ('no-apt-error', 'apt_run -y clean', 'silent', False, 1),
    ):
        calls = pathlib.Path(directory) / 'calls'
        calls.write_text('')
        result = run(prefix + apt_mock + 'CURRENT_STAGE="Base packages"; ' + command + '; echo APT_RUN_OK',
                     success=success, env={'APT_RUN_DIR': directory, 'APT_PLAN': plan,
                                           'UBUNTU_PRO_TOKEN': 'CI_SECRET_CANARY'})
        output = result.stdout + result.stderr
        lines = calls.read_text().splitlines()
        apt = [line for line in lines if line.startswith('apt ')]
        assert len(apt) == attempts, (name, lines)
        assert len([line for line in lines if line.startswith('wait ')]) == attempts
        for call in apt:
            for option in ('DPkg::Lock::Timeout=0', 'Acquire::Retries=3',
                           'Acquire::http::Timeout=30', 'Acquire::https::Timeout=30'):
                assert option in call
        if command == 'apt_update':
            assert all('APT::Update::Error-Mode=any' in c for c in apt)
        assert result.returncode == (0 if success else 1 if plan == 'silent' else 100)
        assert ('APT_RUN_OK' in output) == success
        # A retried lock error is not an abort; any final failure uses the existing ERR trap.
        assert ('ERROR at line' in output) == (not success)
        assert ('waiting and retrying' in output) == (attempts > 1)
        if attempts > 1:
            assert 'Base packages (apt-get ' in output
        print(f'PASS: apt_run MOCK {name}')

# Failure context after the real ERR trap and EXIT handler; reboot path disabled.
with tempfile.TemporaryDirectory() as directory:
    for name, code, rc, stopped, incomplete in (
        ('error', 'CURRENT_STAGE="Base packages"; false', 1, True, False),
        ('signal', 'CURRENT_STAGE="UFW"; kill -s TERM $$', 143, True, False),
        ('incomplete', f'STATE_DIR={shlex.quote(directory)}; CURRENT_STAGE="Fail2ban"; '
                       'TX_SERVICE=fail2ban; TX_RECOVERY_INCOMPLETE=1; exit 1', 1, True, True),
        ('preflight', 'die "preflight refusal"', 1, False, False),
        ('failed-checks', 'CURRENT_STAGE=""; exit 1', 1, False, False),
        ('success', 'CURRENT_STAGE="Final report"; BOOTSTRAP_COMPLETED=1; exit 0', 0, False, False),
    ):
        result = run(prefix + 'trap finish EXIT; ' + code, success=(rc == 0),
                     env={'UBUNTU_PRO_TOKEN': 'CI_SECRET_CANARY'})
        assert result.returncode == rc, (name, result.returncode)
        assert ('BOOTSTRAP STOPPED' in result.stderr) == stopped
        if name == 'error':
            assert re.search(r'^ERROR at line [0-9]+ \(command omitted to protect secrets\)$', result.stderr, re.M)
        if stopped:
            assert 'Stopped during stage: ' in result.stderr
            assert 'No automatic full rollback was performed.' in result.stderr
            assert ('Do not re-run' in result.stderr) == incomplete
            assert ('second SSH session' in result.stderr) == (not incomplete)
        print(f'PASS: failure context MOCK {name}')

# Parse real APT sources in isolation, without fetching packages or changing host policy.
with tempfile.TemporaryDirectory() as directory:
    path = pathlib.Path(directory)
    policy = re.search(r"^refresh_nginx_policy\(\) \{\n.*?^\}", SOURCE, re.M | re.S).group()
    policy = policy.replace('/etc/apt/apt.conf.d', directory)
    conf = path / 'test.conf'
    sources = path / 'sources.list'
    conf.write_text(f'Dir::Etc::sourcelist "{sources}";\nDir::Etc::sourceparts "-";\n')
    stable = 'deb https://nginx.org/packages/ubuntu noble nginx\n'
    mainline = stable.replace('/ubuntu', '/mainline/ubuntu')
    for value, allowed in [(stable, True), (stable + mainline, False), (mainline, False),
                           (stable.replace('noble', 'resolute'), True), ('', False)]:
        sources.write_text(value)
        run(prefix + policy + '\nrefresh_nginx_policy', env={'APT_CONFIG': str(conf)})
        rule = path / '91-proms-nginx'
        assert rule.exists() == allowed
        if allowed:
            assert 'site=nginx.org,component=nginx' in rule.read_text()
    print('PASS: isolated nginx stable, mixed, mainline and absent sources')

# Exercise the actual manual file transaction against temporary files and
# simulated kernel / systemd state. No real swap commands may escape the double.
def file_transaction(before, size, fault='', target=0, adjacent=0, reverse=False, partition=True, pinned=False):
    with tempfile.TemporaryDirectory() as directory:
        root = pathlib.Path(directory)
        tab = root / 'fstab'
        old = root / 'swapfile'
        new = root / 'swapfile.vps-tools' if before else old
        device = str(root / 'disk') if partition else ''
        if partition:
            (root / 'uuid').symlink_to(device)
        if before:
            old.write_bytes(b'x' * before)
            old.chmod(0o600)
        identity = f'{old.stat().st_dev}:{old.stat().st_ino}' if before else ''
        initial = '# preserved\n'
        if partition and before:
            options = 'sw 0 0 # vps-tools GPT swap' if pinned else 'sw,pri=7 0 0'
            initial += f'UUID=fixture none swap {options}\n'
        if before:
            initial += f'{old} none swap sw 0 0\n'
        tab.write_text(initial)
        mem = root / 'meminfo'
        mem.write_text('MemAvailable: 307200 kB\n')
        devices = {}
        if partition:
            devices[device] = adjacent * 2**20
        if before:
            devices[str(old)] = target * 2**20
        saved = devices.copy()
        calls = []
        loaded = {}
        installed = []

        def command(*args):
            op = args[0]
            if op == 'findmnt':
                return 'ext4'
            if op == 'blkid':
                return 'fixture'
            if op == 'swapon' and args[1] == '--show=PRIO':
                return '-2'
            if op == 'swapon' and args[1] == '--show=NAME,USED':
                rows = [f'{name} {used}' for name, used in devices.items()]
                if fault == 'duplicate':
                    rows += rows
                return '\n'.join(reversed(rows) if reverse else rows)
            calls.append(op)
            if op == 'swapon':
                devices[str(args[1])] = 0
            elif op == 'swapoff':
                if fault == 'swapoff' and args[1] == old:
                    raise RuntimeError('swapoff')
                devices.pop(str(args[1]))
            elif op == 'cp':
                args[-1].write_bytes(args[-2].read_bytes())
            elif op == 'systemctl' and args[1] == 'daemon-reload':
                installed.append(tab.read_text())
                if fault == 'concurrent':
                    tab.write_text('# external change\n')
                if fault in ('incomplete', 'concurrent') or (fault == 'reload' and len(installed) == 1):
                    raise RuntimeError('reload')
                for link in loaded.values():
                    link.unlink()
                loaded.clear()
                for row in tab.read_text().splitlines():
                    if not row or row.startswith('#'):
                        continue
                    name = row.split()[0]
                    path = device if name.startswith('UUID=') else name
                    loaded[path] = root / 'generator/swap.target.wants' / (pathlib.Path(path).name + '.swap')
                if device and device not in loaded:
                    loaded[device] = root / 'generator.late/swap.target.wants/disk.swap'
                for link in loaded.values():
                    link.parent.mkdir(parents=True, exist_ok=True)
                    link.touch()
            elif op == 'systemctl' and args[1] == 'show':
                if fault == 'verify' and len(installed) == 1:
                    return 'LoadState=failed'
                path, link = next((p, l) for p, l in loaded.items() if l.name == args[2])
                return f'LoadState=loaded\nWhat={path}\nFragmentPath={link.parent.parent / link.name}'
            elif op != 'mkswap':
                raise AssertionError(args)

        def publish_file(stage, dest):
            if fault == 'publish':
                raise OSError('publish')
            os.replace(stage, dest)

        src = SOURCE.split('replace_swap() {', 1)[1].split("<<'PY'\n", 1)[1].split('\nPY\n', 1)[0]
        src = src[:src.index('def run(')] + 'run = command\n' + src[src.index('def check('):]
        for path in ('/swapfile', '/etc/fstab', '/proc/meminfo', '/run/systemd/generator'):
            src = src.replace(path, str(root / pathlib.Path(path).name))
        src = src.replace("'/dev/disk/by-uuid/' + uuid", repr(str(root / 'uuid')))
        src = src.replace('signal.pthread_sigmask(', '# signal.pthread_sigmask(')
        src = src.replace('st.st_uid == st.st_gid == 0', 'st.st_uid == os.getuid()')
        src = src.replace('sys.argv[', 'arguments[').replace('os.replace(stage, tab)', 'publish_file(stage, tab)')
        args = ['-', str(old) if before else '', str(size), device, identity, 'fixture', 'on' if before else 'gpt']
        if pinned:
            args[-1] = 'auto'
        if fault == 'inode':
            args[4] = 'changed'
        diagnostic = io.StringIO()
        try:
            with contextlib.redirect_stderr(diagnostic):
                exec(src, dict(arguments=args, command=command, publish_file=publish_file))
        except SystemExit as error:
            assert fault, error
            if fault in ('incomplete', 'concurrent'):
                assert 'Откат неполный' in diagnostic.getvalue()
                assert error.code == 1 and old.is_file() and str(old) in devices
                if size:
                    assert new.exists() and str(new) in devices
                assert tab.read_text() == ('# external change\n' if fault == 'concurrent' else initial)
                return
            if fault in ('memory', 'duplicate', 'inode'):
                assert not calls
                if fault == 'memory':
                    assert 'Недостаточно памяти' in str(error)
            else:
                assert 'восстановлен' in str(error)
                assert set(loaded) == set(saved)
            assert tab.read_text() == initial and set(devices) == set(saved)
            if before:
                assert old.read_bytes() == b'x' * before
            assert not new.exists()
        else:
            assert not fault
            expected = ({device} if partition else set()) | ({str(new)} if size else set())
            assert set(devices) == set(loaded) == expected
            assert not before or not old.exists()
            if size:
                assert new.stat().st_size == size and f'{new} none swap sw 0 0' in tab.read_text()
            if pinned and not size:
                assert tab.read_text() == '# preserved\n'
            elif partition:
                assert tab.read_text().count('UUID=fixture ') == 1
                assert ('pri=7' if before and not pinned else '# vps-tools GPT swap') in tab.read_text()
        assert not list(root.glob('.fstab-swap.*')) and not list(root.glob('.swapfile-bootstrap.*'))


for prior, requested in ((0, 4096), (4096, 8192), (8192, 4096), (4096, 0)):
    for failure in ('publish', 'reload', 'verify'):
        file_transaction(prior, requested, failure)
    if prior:
        for failure in ('swapoff', 'incomplete', 'concurrent', 'duplicate', 'inode'):
            file_transaction(prior, requested, failure)
    file_transaction(prior, requested)
file_transaction(4096, 8192, pinned=True)
file_transaction(4096, 0, pinned=True)
file_transaction(4096, 0, 'reload', pinned=True)
file_transaction(4096, 0, adjacent=512)
file_transaction(4096, 0, 'memory', target=512)
file_transaction(4096, 0, target=100, adjacent=512, reverse=True)
file_transaction(4096, 0, 'memory', target=512, adjacent=10, reverse=True)
file_transaction(4096, 8192, partition=False)
print('PASS: manual swap file transactions, rollback and per-file memory reserve')

# Exercise the actual planner and transaction on disposable source files only.
for series in ('noble', 'resolute'):
    with tempfile.TemporaryDirectory() as directory:
        root = pathlib.Path(directory)
        apt = root / 'apt'
        parts = apt / 'sources.list.d'
        parts.mkdir(parents=True)
        target = parts / 'ubuntu.sources'
        legacy = apt / 'sources.list'
        vendor = ('Types: deb\nURIs: https://packages.example.invalid/deb/production\n'
                  'Suites: generic\nComponents: main\n')
        target.write_text(vendor + '\nTypes: deb\nURIs: http://mirror.example.invalid/apt/ru.archive.ubuntu.com/ubuntu\n'
                          f'Suites: {series} {series}-updates {series}-security {series}-backports\n'
                          'Components: main restricted universe multiverse\n')
        legacy.write_text(f'deb http://us.archive.ubuntu.com/ubuntu {series} main\n'
                          f'deb [signed-by=/etc/vendor.gpg] https://vendor.invalid/ubuntu {series} main\n')
        original = (target.read_bytes(), legacy.read_bytes())
        function = re.search(r'^configure_ubuntu_archives\(\) \{\n.*?^\}', SOURCE, re.M | re.S).group()
        function = function.replace('/etc/apt', str(apt)).replace('/etc/ssl/certs/ca-certificates.crt', str(legacy))
        function = function.replace('/usr/share/keyrings/ubuntu-archive-keyring.gpg', str(legacy))
        code = prefix + function + r'''
STATE_DIR=$(mktemp -d "$FIXTURE/run.XXXXXX")
trap finish EXIT
dpkg() { echo amd64; }
backup_file() { :; }
apt_run() {
  [[ "$*" == '-o APT::Update::Error-Mode=any -o APT::Get::List-Cleanup=false update' ]] || exit 88
  [[ $FAIL_INDEX == 0 ]]
}
configure_ubuntu_archives
'''
        env = {'FIXTURE': directory, 'VERSION_CODENAME': series, 'FAIL_INDEX': '1'}
        result = run(code, success=False, env=env)
        assert 'Rollback completed: apt-sources' in result.stdout
        assert (target.read_bytes(), legacy.read_bytes()) == original
        env['FAIL_INDEX'] = '0'
        run(code, env=env)
        content = target.read_text()
        assert vendor in content and 'mirror.example.invalid' not in content
        assert f'URIs: https://archive.ubuntu.com/ubuntu/\nSuites: {series} {series}-updates {series}-backports\n' in content
        assert f'URIs: https://security.ubuntu.com/ubuntu/\nSuites: {series}-security\n' in content
        assert content.count('Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg') == 2
        assert legacy.read_text().startswith('# Disabled by vps-tools:')
        assert '\ndeb [signed-by=/etc/vendor.gpg]' in legacy.read_text()
        before = target.stat().st_ino, legacy.stat().st_ino
        run(code, env=env)
        assert before == (target.stat().st_ino, legacy.stat().st_ino)
        print('PASS: official archive migration, vendor preservation, rollback and repeat', series)

# The live audit accepts harmless grants. Activation retains its stricter gate.
with tempfile.TemporaryDirectory() as directory:
    rules = pathlib.Path(directory) / 'rules'
    for family in ('ufw', 'ufw6'):
        chain = f'-A {family}-user-input '
        ssh = chain + '-p tcp -m tcp --dport 22 -j ACCEPT\n'
        grants = ''.join(chain + f'-p {proto} -m {proto} --dport {port} -j ACCEPT\n'
                         for proto, port in [('udp',443), ('tcp',443), ('tcp',80), ('udp',12345)])
        check = prefix + f'DETECTED_SSH_PORTS=(22); ufw_ssh_rules_ok {rules} {family}'
        rules.write_text(grants + ssh)
        run(check + ' audit')
        run(check, success=False)
        for block in ('-p tcp --dport 22 -j DROP', '-j REJECT', '-j custom', '-j ufw-user-limit'):
            rules.write_text(grants + chain + block + '\n' + ssh)
            run(check + ' audit', success=False)
        rules.write_text(grants)
        run(check + ' audit', success=False)
    print('PASS: live UFW grants, SSH conflicts and independent strict activation gate')

# Exercise ordinary APT drop-ins and systemd state in isolation.
with tempfile.TemporaryDirectory() as directory:
    root = pathlib.Path(directory)
    parts = root / 'apt/apt.conf.d'
    parts.mkdir(parents=True)
    conf = root / 'apt.conf'
    conf.write_text(f'Dir::Etc::Parts "{parts}";\nDir::Etc::main "/dev/null";\n')
    env = {'APT_CONFIG': str(conf)}
    policy = parts / '99zz-vpm'
    nginx = parts / '91-proms-nginx'
    nginx.write_text('// preserved\n')
    timers = [root / f'systemd/system/{unit}.timer.d/90-vpm.conf'
              for unit in ('apt-daily', 'apt-daily-upgrade')]
    helpers = SOURCE[SOURCE.index('external_updates() {'):SOURCE.index('require_root() {')]
    code = prefix + helpers.replace('/etc/', directory + '/') + '\n'
    run(code + 'external_updates', success=False, env=env)

    def snapshot_policy():
        return {p: (p.stat().st_ino, p.read_bytes()) for p in root.rglob('*') if p.is_file()}

    def check_external(expected, active=True):
        before = snapshot_policy()
        run(code + 'systemctl() { return ' + ('0' if active else '1') + '; }; '
            'external_updates; refresh_nginx_policy; configure_unattended_upgrades; '
            '[[ ${#FAILED_CHECKS[@]} == 0 && ${SUMMARY_DETAIL[updates]} == *"' + expected + '"* ]]',
            env=env)
        assert before == snapshot_policy()

    for timer in timers:
        timer.parent.mkdir(parents=True)
        timer.write_text('[Timer]\nOnCalendar=daily\n')
        check_external('verify')
    policy.write_text('APT::Periodic::Enable "1";\nAPT::Periodic::Update-Package-Lists "always";\n'
                      'APT::Periodic::Unattended-Upgrade "always";\n')
    check_external('timers active')
    check_external('verify', active=False)
    later = parts / '99zzz-test'
    later.write_text('APT::Periodic::Update-Package-Lists "0";\n')
    check_external('verify')
    later.unlink()
    for timer in timers:
        timer.unlink()
    policy.write_text('APT::Periodic::Unattended-Upgrade "0";\nUnattended-Upgrade::Automatic-Reboot "false";\n')
    check_external('disabled')
    policy.write_text('')
    check_external('verify')
    print('PASS: external APT policy, conflicts and nginx hook preservation')

# Exercise the partition memory guard without block devices, mounts or pressure.
with tempfile.TemporaryDirectory() as directory:
    source = SOURCE.split('swap_partition() {', 1)[1].split("<<'PY'\n", 1)[1].split('\nPY\n', 1)[0]
    guard = source[source.index('def set_active('):source.index('def verify(')]
    require = source[source.index('def require('):source.index('def identity(')]
    mem = pathlib.Path(directory) / 'meminfo'
    guard = guard.replace("Path('/proc/meminfo')", "memory_file")
    calls = []
    env = dict(memory_file=mem, uuid='fixture', dev='device', identity=lambda _: 'device',
               usage=lambda: {'device': (1024, 7)}, run=lambda *args: calls.append(args))
    exec(require + guard, env)
    for available in (1024, 512 * 1024):
        mem.write_text(f'MemTotal: 1048576 kB\nMemAvailable: {available} kB\n')
        try:
            env['set_active'](False)
        except SystemExit as exc:
            assert 'Недостаточно памяти' in str(exc) and available == 1024
        assert calls == ([] if available == 1024 else [('swapoff', 'device')])
    print('PASS: isolated partition memory reserve and device-only swapoff')

# Discovery on the root disk can reactivate a partition after swapoff.
with tempfile.TemporaryDirectory() as directory:
    root = pathlib.Path(directory)
    mask = root / 'generator'
    cmdline = root / 'cmdline'
    cmdline.write_text('')
    probe = source[source.index('def auto_discovery('):source.index('def units(')]
    probe = probe.replace('/etc/systemd/system-generators/systemd-gpt-auto-generator', str(mask))
    probe = probe.replace('/proc/cmdline', str(cmdline))
    values = {'PARTTYPE': '0657fd6d-a4ab-43c4-84e5-0933c84b4f4f', 'PARTFLAGS': '',
              'PKNAME': 'disk', 'KNAME': 'root\ndisk', 'SOURCE': '/dev/root'}
    env = dict(Path=pathlib.Path, os=os, run=lambda *args: values[args[2]])
    exec(probe, env)
    discover = env['auto_discovery']
    assert discover('/dev/partition')
    mask.symlink_to('/dev/null')
    assert not discover('/dev/partition')
    mask.unlink()
    cmdline.write_text('systemd.gpt_auto=no')
    assert not discover('/dev/partition')
    cmdline.write_text('')
    values['PARTFLAGS'] = '0x8000000000000000'
    assert not discover('/dev/partition')
    values.update(PARTFLAGS='', PKNAME='other')
    assert not discover('/dev/partition')
    print('PASS: GPT discovery, generator mask, disabled discovery and separate disk')
