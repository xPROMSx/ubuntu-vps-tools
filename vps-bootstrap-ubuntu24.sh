#!/usr/bin/env bash
set -Eeuo pipefail
# Never trace the subscription token, even when invoked with bash -x.
set +x
umask 022
export LC_ALL=C
export PATH=/usr/sbin:/usr/bin:/sbin:/bin

# Ubuntu Server 24.04 LTS (noble) and 26.04 LTS (resolute) VPS bootstrap.
# Keep this filename for compatibility with existing download URLs.
# Target: safe SSH hardening, DNS-over-TLS, Ubuntu Pro/Livepatch, unattended upgrades with 03:13 reboot,
# fail2ban, UFW, fixed APT timers and basic network tuning for proxy workloads.
# Requirements: run as root; HTTPS access to SSH ID @proms for key provisioning.
# Exclusive ownership: root authorized_keys is replaced with only the Proms key set.

TIMEZONE="${TIMEZONE:-Europe/Moscow}"
SSH_PORT="${SSH_PORT:-auto}"
IGNORE_IPS="${IGNORE_IPS:-127.0.0.1/8 ::1}"
UBUNTU_PRO_TOKEN="${UBUNTU_PRO_TOKEN:-}"
# Keep an inherited token shell-local before any child processes run.
export -n UBUNTU_PRO_TOKEN
AUTO_REBOOT_TIME="${AUTO_REBOOT_TIME:-03:13}"
# Seconds for startup waiting and, separately, lock waits and retries per apt-get.
APT_WAIT_TIMEOUT="${APT_WAIT_TIMEOUT:-1800}"
APT_WAIT_POLL=5
APT_WAIT_REPORT=30
APT_MAX_ATTEMPTS=3
CURRENT_STAGE=""
RUN_UPGRADE=1
RUN_AUTOREMOVE=0
CONFIGURE_DNS=1
CONFIGURE_SWAP=1
SWAP_BYTES=1073741824
SWAP_LABEL=1
STAGE_NUMBER=0
CONFIGURE_PRO=1
ESM_REPOS_ENABLED=0
RUN_REBOOT=0
BOOTSTRAP_STARTED_AT=0
BOOTSTRAP_COMPLETED=0
BOOTSTRAP_ABORTED=0
STATE_DIR=""
TX_SERVICE=""
TX_RECOVERY_INCOMPLETE=0
BACKUP_DIR=""
TX_FILES=()

declare -A SUMMARY_STATE=() SUMMARY_DETAIL=()

WARNINGS=()
FAILED_CHECKS=()
PASSED_CHECKS=()
VALID_KEY_TYPES=()
DETECTED_SSH_PORTS=()
CURRENT_SSH_PORT=""
SSH_CONTEXTS=()
SSH_AUTHORITY_CONTEXTS=()
SSH_AUTHORITY_FINDINGS=()
SSH_AUTHORITY_FINDING_KEYS=()
SSH_AUTHORITY_FINDING_CONTEXTS=()
SSH_AUTHORITY_NOTICE=""
SSH_AUTHORITY_SOURCE_LIMITATION=""
UFW_GUARD=""
BOOTSTRAP_IPV4=not-tested
PROVIDER_IPV6=not-tested
IPV4_FALLBACK=not-used
declare -A APT_UNIT_ENABLED=() APT_UNIT_ACTIVE=()

trap 'BOOTSTRAP_ABORTED=1; printf "ERROR at line %s (command omitted to protect secrets)\n" "$LINENO" >&2' ERR
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'finish' EXIT

log() {
  printf '\n\033[1;32m==> %s\033[0m\n' "$*"
}

warn() {
  local msg="$*"
  WARNINGS+=("$msg")
  printf '\n\033[1;33mWARN: %s\033[0m\n' "$msg" >&2
}

fail_check() {
  FAILED_CHECKS+=("$1")
  printf '\nFAILED CHECK: %s\n' "$1" >&2
}

pass_check() {
  PASSED_CHECKS+=("$1")
}

die() {
  printf '\n\033[1;31mERROR: %s\033[0m\n' "$*" >&2
  exit 1
}

usage() {
  cat <<'USAGE'
Usage:
  sudo bash vps-bootstrap-ubuntu24.sh [options]

Supported: Ubuntu Server 24.04 LTS and Ubuntu Server 26.04 LTS

Root authorized_keys is replaced exclusively with SSH ID @proms and two YubiKeys.
Previous keys are backed up under /root/backups/vps-bootstrap for console recovery.
After bootstrap, refresh keys with: sudo update-sshid-proms

Options:
  --ssh-port PORT        SSH port(s) for fail2ban only, comma-separated. Default: auto.
  --no-upgrade           Skip both package upgrades; keep base installation, APT indexes and Pro.
  --autoremove           Remove unused packages only after protecting installed critical packages.
  --skip-dns             Preserve current DNS configuration.
  --noswap               Skip automatic 1 GiB swap creation; preserve existing swap.
  --nopro                Skip Ubuntu Pro setup without changing any subscription.
  --reboot               Schedule reboot in 30 seconds after successful cleanup.
  --swap                 Interactive file management and reversible fstab swap partition control.
  -h, --help             Show help.

Environment overrides:
  TIMEZONE='Europe/Moscow'
  AUTO_REBOOT_TIME='03:13'  (standalone policy only; VPM policy is preserved)
  SSH_PORT='22'
  IGNORE_IPS='127.0.0.1/8 ::1 x.x.x.x'
  UBUNTU_PRO_TOKEN='your-token'
  APT_WAIT_TIMEOUT='1800'
  Limits startup waiting and, separately, lock waiting and retries per apt-get.
  Zero allows one immediate lock check and attempt. Package operations run to completion.
USAGE
}

parse_args() {
while [[ $# -gt 0 ]]; do
  case "$1" in
    --ssh-port)
      [[ $# -ge 2 && -n "$2" ]] || die "--ssh-port requires a value"
      SSH_PORT="$2"
      shift 2
      ;;
    --autoremove)
      RUN_AUTOREMOVE=1
      shift
      ;;
    --skip-dns)
      CONFIGURE_DNS=0
      shift
      ;;
    --no-upgrade)
      RUN_UPGRADE=0
      shift
      ;;
    --noswap)
      CONFIGURE_SWAP=0
      shift
      ;;
    --nopro)
      CONFIGURE_PRO=0
      shift
      ;;
    --reboot)
      RUN_REBOOT=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "Unknown option: $1"
      ;;
  esac
done

}

swap_choices() {
  awk '/^MemTotal:/ {printf "\n  ОЗУ             %.1f ГиБ\n", $2/1048576}
       /^MemAvailable:/ {printf "  Доступно ОЗУ    %.1f ГиБ\n", $2/1048576}' /proc/meminfo
  df -B1 --output=avail / | awk 'NR==2 {printf "  Свободно        %.1f ГиБ\n\n", $1/1073741824}'
  printf '  1. 1 ГБ     2. 1,5 ГБ     3. 2 ГБ     4. 2,5 ГБ     5. 3 ГБ\n'
}

swap_size() {
  local sizes=('' 1 1.5 2 2.5 3)
  SWAP_BYTES=$(( ($1 + 1) * 536870912 ))
  SWAP_LABEL="${sizes[$1]}"
}

select_bootstrap_mode() {
  local choice cyan='' light='' dim='' reset=''
  if [[ -z "${NO_COLOR+x}" && "${TERM:-}" != dumb ]]; then
    cyan=$'\033[1;36m'; light=$'\033[1;37m'; dim=$'\033[2m'; reset=$'\033[0m'
  fi
  while :; do
    printf '\n%s============================================================\n                      UBUNTU VPS TOOLS\n============================================================%s\n' "$cyan" "$reset"
    printf '\n%s  1. Стандартная установка\n  2. Стандартная установка с перезагрузкой\n\n  3. Без подключения Ubuntu Pro\n  4. Без подключения Ubuntu Pro с перезагрузкой\n\n  5. Управление SWAP%s\n' "$light" "$reset"
    printf '\n%s  0. Выход%s\n\n' "$dim" "$reset"
    while :; do
      printf '  Выбор [0-5]: '
      IFS= read -r choice || return 1
      case "$choice" in
        0) return 1 ;;
        5) swap_console || exit 1; break ;;
        [1-4])
          CONFIGURE_PRO=$((choice < 3))
          RUN_REBOOT=$((choice % 2 == 0))
          if swap_configured; then CONFIGURE_SWAP=2; return 0; fi
          printf '\n%s  НАСТРОЙКА SWAP%s\n' "$cyan" "$reset"
          swap_choices
          printf '\n  6. Не создавать SWAP\n  0. Назад\n'
          while :; do
            printf '\n  Размер [0-6]: '
            IFS= read -r choice || return 1
            case "$choice" in
              0) break 2 ;;
              6) CONFIGURE_SWAP=0; return 0 ;;
              [1-5]) swap_size "$choice"; return 0 ;;
              *) printf '  Неверный выбор.\n' ;;
            esac
          done ;;
        *) printf '  Неверный выбор.\n' ;;
      esac
    done
  done
}

install_vps_tools() {
  local target=/usr/local/sbin/vps-tools tmp
  [[ ! -L "$target" && ( ! -e "$target" || -f "$target" ) ]] || die "Invalid vps-tools path"
  if cmp -s -- "$target" "${BASH_SOURCE[0]}" && [[ $(stat -c '%u:%g:%a' "$target") == 0:0:700 ]]; then
    return 0
  fi
  backup_file "$target"
  tmp=$(mktemp /usr/local/sbin/.vps-tools.XXXXXX)
  if ! install -m 700 -o root -g root "${BASH_SOURCE[0]}" "$tmp" ||
     ! bash -n "$tmp" || ! mv -Tf -- "$tmp" "$target"; then
    rm -f -- "$tmp"
    die "Cannot install vps-tools"
  fi
}

swap_console() (
  trap - EXIT
  manage_swap
)

manage_swap() {
  require_root
  check_os
  exec 9>/run/lock/vps-bootstrap-proms.lock || return 1
  flock -n 9 || die "Другая операция уже выполняется"
  local partition device uuid mode name neighbour foreign checked
  local choice confirm active target SWAP_BYTES=0 SWAP_LABEL=''
  local -A SUMMARY_STATE=() SUMMARY_DETAIL=()
  while :; do
    printf '\n============================================================\n                     УПРАВЛЕНИЕ SWAP\n============================================================\n'
    swapon --show=NAME,TYPE,SIZE,USED,PRIO || return 1
    free -h | awk '/^Swap:/ {print "  Всего SWAP:", $2}'
    active=$(swapon --show=NAME --noheadings) || return 1
    if ! partition=$(swap_partition); then
      printf '  Проверьте fstab, swap units и тип устройства. Изменения пропущены.\n'
      return 0
    fi
    read -r device uuid mode <<< "$partition"
    target='' neighbour='' foreign=0
    if [[ -n "$device" ]]; then
      lsblk -dn -o NAME,TYPE,SIZE "$device" || return 1
      [[ "$mode" == off ]] || neighbour=$device
      case "$mode" in
        gpt)
          printf '  Раздел подключается автоматически по GPT. Постоянное отключение недоступно.\n'
          printf '  Выбирая размер файла, вы также добавите раздел по UUID в fstab, чтобы сохранить его после перезагрузки.\n' ;;
        auto) printf '  Система может включить этот раздел при загрузке по GPT. Постоянное отключение недоступно.\n' ;;
        on) printf '  Автоподключение через fstab включено.\n' ;;
        off) printf '  Автоподключение отключено.\n' ;;
      esac
    fi
    while IFS= read -r name; do
      case "$name" in
        '') ;;
        /swapfile|/swapfile.vps-tools)
          [[ -z "$target" ]] || return 1
          target=$name ;;
        *) [[ "$name" == "$neighbour" ]] || foreign=1 ;;
      esac
    done <<< "$active"
    if (( foreign )); then
      printf '  Внешний SWAP. Управление файлами недоступно.\n'
      [[ "$mode" == off ]] || return 0
    else
      swap_choices
      [[ -z "$target" ]] || printf '\n  6. Удалить файл SWAP\n'
    fi
    if [[ "$mode" == on ]]; then
      printf '  7. Отключить раздел постоянно (место на диске не освободится)\n'
    elif [[ "$mode" == off ]]; then
      printf '  7. Вернуть раздел и его параметры (внешний SWAP ограничит изменение файла в VPM)\n'
    fi
    printf '  0. Назад\n\n  Выбор: '
    IFS= read -r choice || return 0
    case "$choice" in
      0) return 0 ;;
      7)
        [[ "$mode" == on || "$mode" == off ]] || continue
        printf '  Изменить состояние %s? Введите ДА: ' "$device"
        IFS= read -r confirm || return 0
        [[ "$confirm" == ДА ]] || continue
        (backup_file /etc/fstab) || return 1
        swap_partition "$device" "$uuid" "$mode" || return 1
        continue ;;
      [1-5]) swap_size "$choice" ;;
      6) [[ -n "$target" ]] || continue; SWAP_BYTES=0 ;;
      *) continue ;;
    esac
    (( ! foreign )) || continue
    local inode=''
    if [[ -n "$target" ]]; then
      inode=$(stat -c '%d:%i' "$target") || return 1
      printf '  Подтвердите, что %s ваш. Заменить или удалить этот файл? Введите ДА: ' "$target"
      IFS= read -r confirm || return 0
      [[ "$confirm" == ДА ]] || continue
    fi
    checked=$(swap_partition) && [[ "$checked" == "$partition" ]] || return 1
    (backup_file /etc/fstab) || return 1
    replace_swap "$target" "$SWAP_BYTES" "$neighbour" "$inode" "$uuid" "$mode" || return 1
  done
}

# A commented fstab entry carries the original options and stable swap UUID.
# Only one simple partition with a single fstab generator unit is supported.
swap_partition() {
  python3 - "$@" <<'PY'
import os, re, signal, stat, subprocess, sys, tempfile
from pathlib import Path

def run(*args):
    return subprocess.check_output(args, text=True).strip()

def require(ok, reason='Неоднозначная конфигурация SWAP'):
    if not ok:
        raise SystemExit(reason)

def identity(uuid):
    require(re.fullmatch(r'[a-fA-F0-9-]{36}', uuid))
    device = run('blkid','-c','/dev/null','-t','UUID='+uuid,'-o','device')
    require(device.startswith('/dev/') and '\n' not in device and Path(device).is_block_device())
    require(run('blkid','-p','-s','TYPE','-o','value',device) == 'swap')
    kind, parent = run('lsblk','-dnro','TYPE,PKNAME',device).split()
    require(kind == 'part' and run('lsblk','-dnro','TYPE','/dev/'+parent) == 'disk')
    require(not any(Path('/sys/class/block',Path(device).name,'holders').iterdir()))
    require(not any(row.split()[2] == Path('/sys/class/block',Path(device).name,'dev').read_text().strip()
                    for row in Path('/proc/self/mountinfo').read_text().splitlines()))
    require(Path('/sys/power/resume').read_text().strip() == '0:0' and
            'resume=' not in Path('/proc/cmdline').read_text())
    for path in Path('/etc/initramfs-tools/conf.d').glob('*'):
        if path.is_file():
            require(not re.search(r'^\s*RESUME=(?!none\s*$)',path.read_text(),re.M))
    return device

def auto_discovery(device):
    # An fstab entry suppresses GPT discovery until the last swap entry is removed.
    if run('lsblk', '-dnro', 'PARTTYPE', device).lower() != '0657fd6d-a4ab-43c4-84e5-0933c84b4f4f':
        return False
    mask = Path('/etc/systemd/system-generators/systemd-gpt-auto-generator')
    if mask.is_symlink() and os.readlink(mask) == '/dev/null':
        return False
    flags = run('lsblk', '-dnro', 'PARTFLAGS', device)
    if flags and int(flags, 0) & (1 << 63):
        return False
    options = {}
    for arg in Path('/proc/cmdline').read_text().split():
        key, _, value = arg.partition('=')
        options[key.replace('-', '_')] = value.lower()
    if any(options.get(key) in ('no', 'false', '0', 'off') for key in ('systemd.gpt_auto', 'systemd.swap')):
        return False
    root = run('findmnt', '-nro', 'SOURCE', '/')
    parent = run('lsblk', '-dnro', 'PKNAME', device)
    return parent in run('lsblk', '-snro', 'KNAME', root).splitlines()

def units(*, automatic=False):
    result = []
    # systemctl returns 1 for an empty type filter. Include services as a control.
    for row in run('systemctl','list-unit-files','--type=swap,service','--no-legend','--no-pager','--full').splitlines():
        unit, status = row.split()[:2]
        if not unit.endswith('.swap'):
            continue
        name = run('systemd-escape','--unescape','--path',unit[:-5])
        if name in files or name in other_files:
            continue
        require(status == 'generated' and dev and os.path.realpath(name) == dev)
        if automatic:
            fragment = run('systemctl','show',unit,'-p','FragmentPath','--value')
            require(fragment == '/run/systemd/generator.late/' + unit)
        else:
            require(run('systemctl','show',unit,'-p','SourcePath','--value') == '/etc/fstab')
        require(not run('systemctl','show',unit,'-p','DropInPaths','--value'))
        result.append(unit)
    return len(result)

def usage():
    return {fields[0]: (int(fields[3])*1024, int(fields[4])) for fields in
            map(str.split,Path('/proc/swaps').read_text().splitlines()[1:])}

def publish(before, after):
    fd, name = tempfile.mkstemp(dir=tab.parent, prefix='.fstab-swap.')
    try:
        with os.fdopen(fd,'wb') as out:
            out.write(after)
            os.fchmod(out.fileno(),stat.S_IMODE(st.st_mode))
            out.flush()
            os.fsync(out.fileno())
        require(tab.read_bytes() == before and not tab.is_symlink())
        os.replace(name,tab)
    finally:
        Path(name).unlink(missing_ok=True)

def set_active(on):
    require(identity(uuid) == dev)
    if on:
        run('swapon','-o',opts,dev)
    else:
        used = usage()[dev][0]
        mem = {k:int(v.split()[0])*1024 for k,v in (line.split(':',1) for line in
               Path('/proc/meminfo').read_text().splitlines()) if k in ('MemAvailable','MemTotal')}
        require(mem['MemAvailable'] >= used + max(128*1024**2,mem['MemTotal']//10),'Недостаточно памяти')
        run('swapoff',dev)

def verify(on):
    current = usage()
    require((dev in current) == on and units() == int(on))
    if on and priority is not None:
        require(current[dev][1] == priority)

tab = Path('/etc/fstab')
st = tab.lstat()
require(stat.S_ISREG(st.st_mode) and st.st_uid == st.st_gid == 0 and not st.st_mode & 0o022 and st.st_nlink == 1)
data = tab.read_bytes()
files = {'/swapfile','/swapfile.vps-tools'}
active = usage()
# External regular files can coexist with a partition. The menu never edits them.
other_files = {name for name in active if Path(name).is_file()} - files
dev = None
rows = []
marker = b'# vps-tools swap-off '
for line in data.splitlines(keepends=True):
    if line.startswith(marker):
        rows.append(line)
        continue
    fields = line.split(b'#')[0].split()
    if fields[2:3] == [b'swap'] and os.fsdecode(fields[0]) not in files:
        if os.fsdecode(fields[0]) in other_files:
            continue
        rows.append(line)
if not rows:
    partitions = set(active) - files - other_files
    if partitions:
        require(len(partitions) == 1 and len(sys.argv) == 1)
        dev = partitions.pop()
        require(Path(dev).is_block_device() and auto_discovery(dev))
        uuid = run('blkid','-s','UUID','-o','value',dev)
        require(identity(uuid) == dev and units(automatic=True) == 1)
        print(dev, uuid, 'gpt')
    else:
        require(units() == 0)
    sys.exit(0)
require(len(rows) == 1)
row = rows[0]
on = not row.startswith(marker)
if on:
    original = row
    require(row.split()[0].startswith((b'/dev/', b'UUID=', b'PARTUUID=')))
    candidate = os.fsdecode(row.split()[0])
    if '=' in candidate:
        candidate = run('findfs',candidate)
    require(os.path.realpath(candidate) in active and Path(candidate).is_block_device())
    uuid = run('blkid','-s','UUID','-o','value',candidate)
else:
    token, original = row[len(marker):].split(b' ',1)
    uuid = token.decode()
dev = identity(uuid)
fields = original.split(b'#')[0].split()
require(len(fields) in (4,6) and fields[1] in (b'none',b'swap') and fields[2] == b'swap')
source, opts = os.fsdecode(fields[0]), fields[3].decode()
require(source.startswith(('/dev/','UUID=','PARTUUID=')))
resolved = run('findfs',source) if '=' in source else os.path.realpath(source)
require(resolved == dev,'Имя устройства изменилось. Проверьте UUID и fstab вручную.')
priority = None
for item in opts.split(','):
    if re.fullmatch(r'pri=\d+',item):
        require(priority is None)
        priority = int(item[4:])
    else:
        require(item in ('defaults','sw','discard','nofail'))
require(set(active) <= files | other_files | {dev})
verify(on)
mode = 'on' if on else 'off'
if on and auto_discovery(dev):
    mode = 'auto'
if len(sys.argv) == 1:
    print(dev, uuid, mode)
    sys.exit(0)
require(mode != 'auto' and sys.argv[1:] == [dev, uuid, mode])
changed = data.replace(row,marker + uuid.encode() + b' ' + row if on else original,1)
require(data.count(row) == 1)
signal.pthread_sigmask(signal.SIG_BLOCK,{signal.SIGINT, signal.SIGHUP, signal.SIGTERM})
publish(data,changed)
try:
    run('systemctl','daemon-reload')
    require(units() == int(not on),'Проверьте генераторы и swap units')
    set_active(not on)
    verify(not on)
    require(tab.read_bytes() == changed)
except BaseException:
    try:
        publish(changed,data)
        run('systemctl','daemon-reload')
        if (dev in usage()) != on:
            set_active(on)
        verify(on)
    except BaseException:
        sys.exit('Откат неполный. Проверьте swapon, fstab, swap units и резервную копию.')
    sys.exit('Операция отменена. Прежний SWAP восстановлен. Проверьте память и swap units.')
PY
}

swap_configured() {
  local active units configured
  active=$(swapon --show=NAME --noheadings) || return 0
  [[ -z "$active" && -f /etc/fstab && ! -L /etc/fstab && -r /etc/fstab ]] || return 0
  configured=$(awk '!/^[[:space:]]*#/ && $3=="swap" {print 1; exit}' /etc/fstab) || return 0
  [[ -z "$configured" ]] || return 0
  units=$(systemctl list-unit-files --type=swap,service --no-legend --no-pager --full |
    awk '$1 ~ /[.]swap$/ && $2 ~ /^(generated|enabled|enabled-runtime)$/ {print $1}') || return 0
  [[ -n "$units" ]]
}

# Alternate names so an active swap inode never has to be renamed or unlinked.
replace_swap() {
  python3 - "$1" "$2" "${3:-}" "${4:-}" "${5:-}" "${6:-}" <<'PY'
import os, pathlib, signal, stat, subprocess, sys, tempfile

def run(*args):
    return subprocess.check_output(args, text=True).strip()

def check(ok, message):
    if not ok:
        raise SystemExit(message)

def usage():
    result = {}
    for row in run('swapon', '--show=NAME,USED', '--bytes', '--noheadings', '--raw').splitlines():
        path, used = row.rsplit(None, 1)
        check(path not in result and used.isdecimal(), 'Unexpected swap usage')
        result[path] = int(used)
    return result

def same_file(path, saved):
    return path is not None and os.path.samestat(saved, path.lstat())

def verify_boot(expected, automatic):
    # Verify the units loaded by PID 1 and their links into swap.target.
    loaded = set()
    for folder in ('/run/systemd/generator', '/run/systemd/generator.late'):
        root = pathlib.Path(folder)
        for link in root.glob('swap.target.*/*.swap'):
            props = run('systemctl', 'show', link.name, '-p', 'What,FragmentPath,LoadState')
            values = dict(line.split('=', 1) for line in props.splitlines())
            check(values['LoadState'] == 'loaded' and values['FragmentPath'] == str(root / link.name),
                  'Unexpected swap unit')
            path = os.path.realpath(values['What'])
            if path == neighbour:
                check(folder.endswith('.late') == automatic, 'Unexpected partition activation')
            check(path not in loaded, 'Duplicate swap units')
            loaded.add(path)
    check(loaded == expected, 'Cannot verify swap.target')

def publish(before, saved, after):
    fd, name = tempfile.mkstemp(dir=tab.parent, prefix='.fstab-swap.')
    os.close(fd)
    stage = pathlib.Path(name)
    try:
        run('cp', '-p', '--', tab, stage)
        stage.write_bytes(after)
        staged = stage.lstat()
        check(same_file(tab, saved) and tab.read_bytes() == before, 'fstab changed')
        os.replace(stage, tab)
        return staged
    finally:
        stage.unlink(missing_ok=True)

def check_memory():
    current = usage()
    check(set(current) == initial and same_file(old, st), 'Swap file changed')
    used = current[str(old)]
    available = int(next(s.split()[1] for s in pathlib.Path('/proc/meminfo').read_text().splitlines()
                         if s.startswith('MemAvailable:'))) * 1024
    check(not used or available + size >= used + 128*1024**2, 'Недостаточно памяти')

def verify_partition():
    if neighbour:
        check(os.path.realpath('/dev/disk/by-uuid/' + uuid) == neighbour and
              run('blkid', '-p', '-s', 'UUID', '-o', 'value', neighbour) == uuid,
              'Swap partition changed')

old = pathlib.Path(sys.argv[1]) if sys.argv[1] else None
size = int(sys.argv[2])
neighbour, inode, uuid, mode = sys.argv[3:7]
paths = [pathlib.Path('/swapfile'), pathlib.Path('/swapfile.vps-tools')]
check(old in paths or (old is None and size), 'Unexpected target')
new = paths[1] if old == paths[0] else paths[0]
tab = pathlib.Path('/etc/fstab')
original = tab.lstat()
check(stat.S_ISREG(original.st_mode) and original.st_nlink == 1 and
      not os.path.lexists(new), 'Unexpected files')
data = tab.read_bytes()
others = {neighbour} if neighbour else set()
initial = others | ({str(old)} if old else set())
expected = others | ({str(new)} if size else set())
check(set(usage()) == initial, 'Unexpected swap state')
verify_partition()
line = f'{old} none swap sw 0 0'.encode() if old else None
rows = data.splitlines(keepends=True)
file_rows = [s.rstrip(b'\r\n') for s in rows if s.split()[:1] in ([bytes(paths[0])], [bytes(paths[1])])]
check(file_rows == ([line] if old else []), 'Unexpected fstab entries')
if old:
    st = old.lstat()
    check(not inode or inode == f'{st.st_dev}:{st.st_ino}', 'Swap file changed')
    check(stat.S_ISREG(st.st_mode) and st.st_nlink == 1 and st.st_uid == st.st_gid == 0
          and stat.S_IMODE(st.st_mode) == 0o600, 'Unexpected swap file')
    if st.st_size == size:
        print('Этот размер уже установлен.')
        sys.exit(0)
    check_memory()
else:
    check(not os.path.lexists(paths[1]), 'Unexpected swap file')
if size:
    check(run('findmnt','-n','-o','FSTYPE','-T','/') in ('ext4','xfs'), 'Unsupported filesystem')
    fs = os.statvfs('/')
    check(fs.f_bavail * fs.f_frsize >= size + 2**31, 'Недостаточно места на диске')

# An explicit file suppresses systemd GPT swap discovery. Pair it with one
# tagged UUID entry, keeping kernel-assigned priorities automatic.
automatic = mode == 'gpt'
pin = f'UUID={uuid} none swap sw 0 0 # vps-tools GPT swap\n'.encode()
entry = f'{new} none swap sw 0 0\n'.encode() if size else b''
swap_rows = [s for s in rows if s.split(b'#')[0].split()[2:3] == [b'swap']]
check(len(swap_rows) == int(bool(old)) + int(bool(neighbour) and not automatic),
      'Unexpected swap entries')
restore_auto = not size and mode == 'auto' and pin in rows
if automatic:
    check(neighbour and not old, 'Unexpected GPT state')
    priority = int(run('swapon', '--show=PRIO', '--noheadings'))
    check(priority < 0, 'Unexpected GPT priority')
if old:
    updated = b''.join(entry if s.rstrip(b'\r\n') == line else s for s in rows
                       if not (restore_auto and s == pin))
else:
    separator = b'\n' if data and not data.endswith(b'\n') else b''
    updated = data + separator + (pin if automatic else b'') + entry

signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGINT, signal.SIGTERM, signal.SIGHUP})
owned = published = None
try:
    if size:
        fd, name = tempfile.mkstemp(dir=new.parent, prefix='.swapfile-bootstrap.')
        temp = pathlib.Path(name)
        try:
            with os.fdopen(fd, 'wb') as f:
                os.fchmod(fd, 0o600)
                os.posix_fallocate(fd, 0, size)
                allocated = os.fstat(fd)
            check(allocated.st_size == size, 'Swap allocation failed')
            run('mkswap', temp)
            os.link(temp, new)
            owned = allocated
        finally:
            temp.unlink(missing_ok=True)
        check(same_file(new, owned) and new.stat().st_nlink == 1, 'Swap file changed')
        run('swapon', new)
        check(set(usage()) == initial | {str(new)}, 'Cannot verify new swap')
    verify_partition()
    if old:
        check(same_file(old, st) and tab.read_bytes() == data, 'State changed')
        run('swapoff', old)
    check(set(usage()) == expected, 'Unexpected active swap')
    published = publish(data, original, updated)
    run('systemctl', 'daemon-reload')
    verify_boot(expected, restore_auto)
    check(same_file(tab, published) and tab.read_bytes() == updated and set(usage()) == expected,
          'Cannot verify swap changes')
    if size:
        check(same_file(new, owned), 'New swap file changed')
    if old:
        check(same_file(old, st), 'Old swap file changed')
        old.unlink()
except BaseException as error:
    try:
        if old:
            check(same_file(old, st), 'Old swap file changed')
            if str(old) not in usage():
                run('swapon', old)
        if published:
            publish(updated, published, data)
        check(tab.read_bytes() == data, 'fstab changed')
        run('systemctl', 'daemon-reload')
        verify_boot(initial, automatic)
        check(initial <= set(usage()) and tab.read_bytes() == data, 'Original swap unavailable')
        if owned:
            check(same_file(new, owned), 'New swap file changed')
            if str(new) in usage():
                run('swapoff', new)
            check(set(usage()) == initial and same_file(new, owned), 'Cannot clean up new swap')
            new.unlink()
        check(set(usage()) == initial and tab.read_bytes() == data, 'Rollback verification failed')
    except BaseException:
        print('Откат неполный. Проверьте swapon --show, /etc/fstab, swap.target и резервную копию.',
              file=sys.stderr)
        for path in paths:
            print(path, 'есть' if os.path.lexists(path) else 'отсутствует', file=sys.stderr)
        print('fstab:', 'исходный' if tab.is_file() and tab.read_bytes() == data else 'изменён', file=sys.stderr)
        for active_name in usage():
            print('Активен:', active_name if active_name in map(str, paths) else 'другой источник', file=sys.stderr)
        sys.exit(1)
    sys.exit('Операция отменена. Прежний SWAP восстановлен. ' + type(error).__name__)
print('SWAP обновлён.' if size else 'Файл SWAP удалён.')
PY
}

# Even a partial set of drop-ins can override the standalone policy.
external_updates() {
  local file
  for file in /etc/apt/apt.conf.d/99zz-vpm /etc/systemd/system/apt-daily{,-upgrade}.timer.d/90-vpm.conf; do
    [[ ! -e "$file" && ! -L "$file" ]] || return 0
  done
  return 1
}

audit_external_updates() {
  local status unit dropin
  if status=$(python3 - 2>/dev/null <<'PY'
import apt_pkg
from pathlib import Path

policy = Path('/etc/apt/apt.conf.d/99zz-vpm')
if not policy.is_file() or policy.is_symlink():
    raise SystemExit(1)
apt_pkg.init()
effective = apt_pkg.config
requested = apt_pkg.Configuration()
apt_pkg.read_config_file(requested, str(policy))
install = 'APT::Periodic::Unattended-Upgrade'
refresh = 'APT::Periodic::Update-Package-Lists'
reboot = 'Unattended-Upgrade::Automatic-Reboot'
for key in (install, refresh, reboot, reboot + '-Time', 'APT::Periodic::Enable'):
    if requested.exists(key) and requested.find(key) != effective.find(key):
        raise SystemExit(1)
if not requested.exists(install):
    raise SystemExit(1)
if effective.find(install) == '0' and effective.find(reboot).lower() == 'false':
    print('disabled')
elif (effective.find('APT::Periodic::Enable') == '1' and
      all(effective.find(key) not in ('', '0') for key in (install, refresh))):
    print('enabled')
else:
    raise SystemExit(1)
PY
  ); then
    for unit in apt-daily.timer apt-daily-upgrade.timer; do
      dropin="/etc/systemd/system/$unit.d/90-vpm.conf"
      if [[ "$status" == disabled ]]; then
        [[ ! -e "$dropin" && ! -L "$dropin" ]] || status=unknown
      elif [[ ! -s "$dropin" || -L "$dropin" ]] ||
           ! systemctl is-active --quiet "$unit" || ! systemctl is-enabled --quiet "$unit"; then
        status=unknown
      fi
    done
    case "$status" in
      disabled) summary_set updates info "external policy: automatic installation and reboot disabled"; return 0 ;;
      enabled) summary_set updates info "external policy preserved; periodic installation enabled, timers active"; return 0 ;;
    esac
  fi
  warn "External update settings unconfirmed; inspect apt-config dump and APT timers"
  summary_set updates warn "external policy preserved; verify APT settings and timers"
}

refresh_nginx_policy() {
  if external_updates; then return 0; fi
  local file=/etc/apt/apt.conf.d/91-proms-nginx tmp indexes uri stable=0
  [[ ! -L "$file" && ( ! -e "$file" || -f "$file" ) ]] || return 1
  if ! indexes=$(python3 - <<'PY'
import apt_pkg
apt_pkg.init()
sources = apt_pkg.SourceList()
sources.read_main_list()
for source in sources.list:
    print(source.uri)
PY
  ); then
    rm -f -- "$file"
    return 1
  fi
  while IFS= read -r uri; do
    case "$uri" in
      http://nginx.org/packages/ubuntu/|https://nginx.org/packages/ubuntu/) stable=1 ;;
      http://nginx.org/*|https://nginx.org/*) stable=0; break ;;
    esac
  done <<< "$indexes"
  if (( stable )); then
    tmp=$(mktemp /etc/apt/apt.conf.d/.nginx.XXXXXX)
    printf '%s\n' 'Unattended-Upgrade::Origins-Pattern { "site=nginx.org,component=nginx"; };' > "$tmp"
    chmod 644 "$tmp"
    mv -Tf -- "$tmp" "$file"
  else
    rm -f -- "$file"
  fi
}


require_root() {
  [[ "${EUID}" -eq 0 ]] || die "Run as root: sudo bash $0"
}

ensure_backup_dir() {
  local directory
  [[ -z "$BACKUP_DIR" ]] || return 0
  for directory in /var/backups /var/backups/vps-bootstrap; do
    [[ ! -L "$directory" ]] || die "Refusing symlinked backup directory: $directory"
  done
  install -d -m 700 -o root -g root /var/backups/vps-bootstrap
  BACKUP_DIR=$(mktemp -d "/var/backups/vps-bootstrap/$(date +%Y%m%d-%H%M%S)-$$.XXXXXX")
}

backup_file() {
  local f="$1" destination
  [[ ! -L "$f" || "$f" == /etc/resolv.conf ]] || die "Refusing to overwrite symlinked config: $f"
  if [[ -e "$f" || -L "$f" ]]; then
    ensure_backup_dir
    destination="$BACKUP_DIR/${f#/}"
    install -d -m 700 "${destination%/*}"
    # Keep the first original from this invocation, preserving metadata/links.
    if [[ ! -e "$destination" && ! -L "$destination" ]]; then
      cp -a -- "$f" "$destination"
    fi
  fi
}


configure_swap() {
  local active filesystem available configured temporary='' fstab_temporary='' reason='' owned_inode=''
  if [[ "$CONFIGURE_SWAP" -eq 0 ]]; then
    summary_set swap info "skipped by --noswap"
    return 0
  fi
  if ! active=$(swapon --show=NAME --noheadings); then
    reason='skipped; could not inspect active swap'
  elif [[ "$CONFIGURE_SWAP" == 2 && -z "$active" ]]; then
    summary_set swap info "creation skipped; check configured swap and units"
    return 0
  elif [[ -n "$active" ]]; then
    summary_set swap info "existing swap preserved"
    return 0
  elif [[ -e /swapfile.vps-tools || -L /swapfile.vps-tools || -e /swapfile || -L /swapfile ]]; then
    reason='skipped; existing inactive /swapfile requires manual review'
  elif [[ ! -f /etc/fstab || -L /etc/fstab ]]; then
    reason='skipped; /etc/fstab is not a regular non-symlink file'
  elif ! configured=$(awk '$1 == "/swapfile" || $1 == "/swapfile.vps-tools" {print "configured"}' /etc/fstab); then
    reason='skipped; could not read /etc/fstab'
  elif [[ -n "$configured" ]]; then
    reason='skipped; existing /swapfile fstab entry requires manual review'
  elif swap_configured; then
    summary_set swap info "configured swap preserved; check fstab and swap units"
    return 0
  elif ! filesystem=$(findmnt -n -o FSTYPE -T /); then
    reason='skipped; could not determine filesystem'
  elif [[ "$filesystem" != ext4 && "$filesystem" != xfs ]]; then
    reason='skipped; unsupported filesystem'
  elif ! available=$(df -B1 --output=avail / | awk 'NR == 2 {print $1}') ||
       [[ ! "$available" =~ ^[0-9]+$ ]]; then
    reason='skipped; could not determine free space'
  elif (( available < SWAP_BYTES + 2147483648 )); then
    reason="skipped; need ${SWAP_LABEL} GiB plus 2 GiB free"
  fi
  if [[ -n "$reason" ]]; then
    warn "Swap: $reason"
    summary_set swap warn "$reason"
    return 0
  fi

  # Prepare allocated blocks on the destination filesystem; never overwrite a path.
  if temporary=$(mktemp /.swapfile-bootstrap.XXXXXX) &&
     chmod 600 "$temporary" && chown root:root "$temporary" &&
     fallocate -l "$SWAP_BYTES" "$temporary" &&
     [[ $(stat -c '%s:%u:%g:%a' "$temporary") == "$SWAP_BYTES:0:0:600" ]] &&
     owned_inode=$(stat -c '%d:%i' "$temporary") &&
     mkswap "$temporary" >/dev/null && ln -T -- "$temporary" /swapfile &&
     rm -- "$temporary" && temporary='' &&
     swapon /swapfile; then
    # Once activated, retain the file even if persistence fails; never swapoff.
    if ! active=$(swapon --show=NAME --noheadings) ||
         ! grep -Fxq /swapfile <<< "$active"; then
      reason='activation could not be confirmed; file retained for manual review'
    # Stage a minimal append on the same filesystem, using the existing backup helper.
    elif ! (backup_file /etc/fstab) >/dev/null 2>&1 ||
         ! fstab_temporary=$(mktemp /etc/.fstab-swap.XXXXXX) ||
         ! cp -p -- /etc/fstab "$fstab_temporary" ||
         ! printf '\n/swapfile none swap sw 0 0\n' >> "$fstab_temporary" ||
         ! mv -Tf -- "$fstab_temporary" /etc/fstab; then
      reason="${SWAP_LABEL} GiB active; persistence failed; review /etc/fstab manually"
    elif ! configured=$(awk '$1 == "/swapfile" && $3 == "swap" {n++} END {print n+0}' /etc/fstab) ||
         [[ "$configured" != 1 ]]; then
      reason="${SWAP_LABEL} GiB active; persistence not confirmed; review /etc/fstab manually"
    else
      summary_set swap ok "${SWAP_LABEL} GiB active; persistent"
      return 0
    fi
  else
    reason='skipped; creation/activation failed'
    # Remove only this invocation's newly published inode, never a competing file.
    if [[ -n "$owned_inode" && ! -L /swapfile &&
          $(stat -c '%d:%i' /swapfile 2>/dev/null) == "$owned_inode" ]]; then
      if ! rm -- /swapfile; then reason+='; unfinished file cleanup failed'; fi
    fi
    if [[ -n "$temporary" ]]; then
      if ! rm -f -- "$temporary"; then reason+='; temporary cleanup failed'; fi
    fi
  fi
  if [[ -n "$fstab_temporary" ]]; then
    if ! rm -f -- "$fstab_temporary"; then reason+='; fstab temporary cleanup failed'; fi
  fi
  warn "Swap: $reason"
  summary_set swap warn "$reason"
  return 0
}

# Move only backups with the exact old bootstrap naming scheme and known paths.
# Unknown administrator backup files are never glob-deleted or modified.
migrate_legacy_backups() {
  local file old suffix destination
  local -a managed=(
    /etc/ssh/sshd_config /etc/ssh/sshd_config.d/00-proms-hardening.conf
    /etc/systemd/resolved.conf.d/90-proms-dot.conf /etc/resolv.conf
    /etc/sysctl.d/99-proms-network.conf /etc/apt/apt.conf.d/20auto-upgrades
    /etc/apt/apt.conf.d/90-proms-unattended-upgrades
    /etc/systemd/system/apt-daily.timer.d/90-proms-schedule.conf
    /etc/systemd/system/apt-daily-upgrade.timer.d/90-proms-schedule.conf
    /etc/default/ufw /etc/ufw/ufw.conf /etc/ufw/user.rules /etc/ufw/user6.rules
    /etc/fail2ban/fail2ban.local /etc/fail2ban/jail.d/sshd.local
  )
  for file in "${managed[@]}"; do
    for old in "$file".bak.*; do
      [[ -f "$old" || -L "$old" ]] || continue
      suffix="${old#"$file.bak."}"
      [[ "$suffix" =~ ^[0-9]{8}-[0-9]{6}\.[0-9]+$ ]] || continue
      # Allocate a root-only destination, preserving the original file metadata.
      # Legacy symlink backups are moved, never written through.
      if [[ -z "$BACKUP_DIR" ]]; then
        ensure_backup_dir
      fi
      destination="$BACKUP_DIR/legacy/${old#/}"
      install -d -m 700 "${destination%/*}"
      mv -- "$old" "$destination"
      log "Moved legacy bootstrap backup out of config directory: $old"
    done
  done
}

# Save exact originals, including symlinks, until validation and activation succeed.
begin_transaction() {
  local service="$1"
  shift
  local -a files=("$@")
  local i
  for i in "${!files[@]}"; do
    [[ ! -d "${files[$i]}" ]] || die "Expected a file, got a directory: ${files[$i]}"
    if [[ -e "${files[$i]}" || -L "${files[$i]}" ]]; then
      backup_file "${files[$i]}"
      cp -a -- "${files[$i]}" "$STATE_DIR/tx-$i"
    fi
  done
  TX_FILES=("${files[@]}")
  TX_SERVICE="$service"
}

commit_transaction() {
  TX_SERVICE=""
  TX_FILES=()
  rm -f -- "$STATE_DIR"/tx-*
}

rollback_transaction() {
  local i service="$TX_SERVICE"
  log "Rollback: restoring previous $service configuration"
  if [[ "$service" == ufw ]]; then
    # Only entered for a firewall that was inactive before this transaction.
    ufw --force disable || return 1
    cancel_ufw_guard || return 1
  fi
  for i in "${!TX_FILES[@]}"; do
    rm -f -- "${TX_FILES[$i]}" || return 1
    if [[ -e "$STATE_DIR/tx-$i" || -L "$STATE_DIR/tx-$i" ]]; then
      cp -a -- "$STATE_DIR/tx-$i" "${TX_FILES[$i]}" || return 1
    fi
  done
  case "$service" in
    ssh)
      if ! apply_ssh_runtime_config; then
        warn "SSH rollback restored files but could not verify a working listener; manual recovery required"
        return 1
      fi
      ;;
    systemd-resolved|fail2ban|systemd-journald)
      if ! systemctl restart "$service"; then
        TX_RECOVERY_INCOMPLETE=1
        warn "Rollback incomplete: could not restart restored $service; recovery files retained in $STATE_DIR"
        return 1
      fi
      ;;
    apt-sources)
      for i in "${!TX_FILES[@]}"; do
        if [[ -e "$STATE_DIR/tx-$i" ]]; then
          cmp -s -- "$STATE_DIR/tx-$i" "${TX_FILES[$i]}" || return 1
        else
          [[ ! -e "${TX_FILES[$i]}" && ! -L "${TX_FILES[$i]}" ]] || return 1
        fi
      done
      ;;
    apt-timers) restore_apt_units || return 1 ;;
  esac
  commit_transaction
  log "Rollback completed: $service"
}

begin_stage() {
  CURRENT_STAGE="$1"
  if [[ -t 1 ]]; then
    local labels=('' 'Репозитории Ubuntu' 'SSH-ключи' 'Проверка ключей и резервных копий' 'SWAP' 'Обновление Ubuntu' 'Базовые пакеты' 'Сеть и часовой пояс' 'Ubuntu Pro' 'Обновления ESM и очистка APT' 'Защита SSH' 'DNS-over-TLS' 'Настройка сети' 'Автообновления' 'UFW' 'Fail2ban' 'Системный журнал' 'Итоговая проверка')
    STAGE_NUMBER=$(( ${STAGE_NUMBER:-0} + 1 ))
    printf '\n  [%02d/17] %s\n  ----------------------------------------------------------\n' "$STAGE_NUMBER" "${labels[$STAGE_NUMBER]:-$1}"
  fi
}

# Presentation only: names the stage, never secrets, and never changes rc.
report_stopped_run() {
  local rc="$1" recovery="$2"
  [[ -n "$CURRENT_STAGE" ]] || return 0
  {
    printf '\n============================================================\n'
    printf ' BOOTSTRAP STOPPED (exit code %s)\n' "$rc"
    printf '============================================================\n'
    printf ' Stopped during stage: %s\n' "$CURRENT_STAGE"
    printf ' No automatic full rollback was performed. Earlier stages may have changed\n'
    printf ' the system and this stage may be partially applied.\n'
    if [[ "$recovery" == incomplete ]]; then
      printf ' Rollback of a configuration transaction is INCOMPLETE. Do not re-run the\n'
      printf ' bootstrap until the recovery files in %s are reviewed.\n' "$STATE_DIR"
    else
      printf ' Before re-running the bootstrap, keep this session open and verify from a\n'
      printf ' second SSH session:\n'
      printf '   SSH: root login with your key works; sshd -t\n'
      printf '   DNS: resolvectl query ubuntu.com\n'
      printf '   Firewall: ufw status verbose (SSH port allowed if active)\n'
    fi
    printf '============================================================\n'
  } >&2 || :
}

finish() {
  local rc=$? pending_transaction="$TX_SERVICE"
  trap - EXIT
  cleanup_ipv6_guard || rc=1
  if [[ -n "$TX_SERVICE" ]]; then
    if (( TX_RECOVERY_INCOMPLETE )) || ! rollback_transaction; then
      printf 'Rollback incomplete. Recovery files retained in %s\n' "$STATE_DIR" >&2
      report_stopped_run 1 incomplete
      exit 1
    fi
  fi
  # Incomplete recovery always keeps TX_SERVICE and exits above.
  (( rc == 0 || BOOTSTRAP_COMPLETED )) || report_stopped_run "$rc" complete
  if [[ -n "$STATE_DIR" && ! -f "$STATE_DIR/ipv6-route-owned" ]]; then
    rm -rf -- "$STATE_DIR" || rc=1
  fi
  # Only a completed main/report and successful EXIT cleanup may request reboot.
  if (( RUN_REBOOT && BOOTSTRAP_COMPLETED && ! BOOTSTRAP_ABORTED && rc == 0 &&
        ! TX_RECOVERY_INCOMPLETE && ${#FAILED_CHECKS[@]} == 0 && ${#TX_FILES[@]} == 0 )) &&
     [[ -z "$pending_transaction" && -z "$TX_SERVICE" &&
        ! -f "$STATE_DIR/ipv6-route-owned" ]]; then
    if systemctl is-active --quiet vps-bootstrap-reboot.timer; then
      echo "Automatic reboot already scheduled; existing timer preserved."
    elif systemd-run --unit=vps-bootstrap-reboot --on-active=30s \
         --timer-property=AccuracySec=1s /usr/bin/systemctl reboot; then
      echo "Automatic reboot scheduled in 30 seconds."
    else
      printf 'ERROR: Could not schedule automatic reboot; no immediate reboot performed.\n' >&2
      rc=1
    fi
  fi
  exit "$rc"
}

validate_inputs() {
  [[ "$AUTO_REBOOT_TIME" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || die "AUTO_REBOOT_TIME must be HH:MM"
  [[ "$TIMEZONE" != /* && "$TIMEZONE" != *..* && -f "/usr/share/zoneinfo/$TIMEZONE" ]] || die "Invalid TIMEZONE"
  [[ "$IGNORE_IPS" != *$'\n'* && "$IGNORE_IPS" != *$'\r'* ]] || die "IGNORE_IPS must be one line"
  [[ "$APT_WAIT_TIMEOUT" =~ ^[0-9]{1,6}$ ]] || die "APT_WAIT_TIMEOUT must be a number of seconds (0-999999)"
  if [[ "$SSH_PORT" != auto && "$SSH_PORT" != ssh ]]; then
    [[ "$SSH_PORT" =~ ^[0-9]{1,5}(,[0-9]{1,5})*$ ]] || die "Invalid SSH port list"
    local port
    local -a ports
    IFS=, read -ra ports <<< "$SSH_PORT"
    for port in "${ports[@]}"; do
      (( 10#$port >= 1 && 10#$port <= 65535 )) || die "SSH port out of range"
    done
  fi
}

check_os() {
  [[ -r /etc/os-release ]] || die "/etc/os-release not found"
  unset ID VERSION_ID VERSION_CODENAME PRETTY_NAME
  # shellcheck disable=SC1091
  . /etc/os-release

  [[ "${ID:-}" == ubuntu ]] || die "Supported: Ubuntu Server 24.04 LTS and 26.04 LTS; detected ID=${ID:-missing}"
  case "${VERSION_ID:-}:${VERSION_CODENAME:-}" in
    24.04:noble|26.04:resolute) ;;
    *) die "Unsupported Ubuntu release or inconsistent os-release: VERSION_ID=${VERSION_ID:-missing}, VERSION_CODENAME=${VERSION_CODENAME:-missing}; expected 24.04/noble or 26.04/resolute" ;;
  esac
  pass_check "OS: ${PRETTY_NAME:-Ubuntu}, version=$VERSION_ID, codename=$VERSION_CODENAME"
  summary_set os ok "${PRETTY_NAME:-Ubuntu}"
}

# Emit one standalone implementation: bootstrap and future updates use this file.
write_proms_key_updater() {
  cat <<'UPDATER'
#!/usr/bin/env bash
set -Eeuo pipefail
set +x
umask 077
export LC_ALL=C
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
# Source data reviewed from update-sshid-proms.sh; never execute a remote script.
URL='https://sshid.io/proms/ECDSA-SK?source=authorized-keys'
SSHID_BEGIN='# BEGIN SSH ID @proms - managed by update-sshid-proms'
SSHID_END='# END SSH ID @proms - managed by update-sshid-proms'
PERSONAL_BEGIN='# BEGIN PERSONAL ED25519 @proms - managed by update-sshid-proms'
PERSONAL_END='# END PERSONAL ED25519 @proms - managed by update-sshid-proms'
PERSONAL_KEY='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJGo1Ilji90jrWIey6gCWky17w4h+37uj66/ltDlaQsx'
STATIC_BEGIN='# BEGIN LUMA YUBIKEY @proms - managed by update-sshid-proms'
STATIC_END='# END LUMA YUBIKEY @proms - managed by update-sshid-proms'
STATIC_KEY_1='sk-ssh-ed25519@openssh.com AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29tAAAAICT1pndCo1Fuowwt7I668hgEqeNqmtg9b4QXM6YNlL99AAAABHNzaDo= YubiKey Security Key SSH'
STATIC_KEY_2='sk-ssh-ed25519@openssh.com AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29tAAAAIM8rMzeMPXF5mRMyYkFMDiQAeNCJ4c0PhEH/jEOsChKWAAAABHNzaDo= YubiKey Security Key SSH #2'
SSH_DIR=/root/.ssh
AUTH_KEYS="$SSH_DIR/authorized_keys"
WORK=''
cleanup() { [[ -z "$WORK" ]] || rm -rf -- "$WORK"; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
[[ $EUID -eq 0 ]] || die 'Run update-sshid-proms as root'
[[ $# -eq 0 ]] || die 'Usage: sudo update-sshid-proms (replaces all active root authorized_keys with Proms keys)'
for cmd in curl ssh-keygen flock mktemp install cmp cp mv chmod chown grep tr date; do
  command -v "$cmd" >/dev/null || die "Required command not found: $cmd"
done
[[ ! -L "$SSH_DIR" && ! -L "$AUTH_KEYS" ]] || die 'Refusing symlinked SSH directory/authorized_keys'
[[ ! -e "$AUTH_KEYS" || -f "$AUTH_KEYS" ]] || die 'authorized_keys must be a regular file'
install -d -m 700 -o root -g root "$SSH_DIR"
[[ ! -L "$SSH_DIR/.update-sshid-proms.lock" ]] || die 'Refusing symlinked key-update lock'
exec 8>"$SSH_DIR/.update-sshid-proms.lock"
flock -x 8
# Recheck under the shared lock. Do not create/touch authorized_keys on failure.
[[ ! -L "$AUTH_KEYS" && ( ! -e "$AUTH_KEYS" || -f "$AUTH_KEYS" ) ]] || die 'Unsafe authorized_keys path'
WORK=$(mktemp -d "$SSH_DIR/.proms-keys.XXXXXX")
key_id() {
  local type blob rest
  read -r type blob rest <<< "$1"
  case "$type" in
    ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521|sk-ssh-ed25519@openssh.com|sk-ecdsa-sha2-nistp256@openssh.com) ;;
    *) return 1 ;;
  esac
  [[ "$blob" =~ ^[A-Za-z0-9+/=]+$ ]] || return 1
  printf '%s %s\n' "$type" "$blob"
}
validate_key() {
  local id
  id=$(key_id "$1") || die 'Malformed/unsupported public key (material omitted)'
  printf '%s\n' "$id" > "$WORK/one"
  ssh-keygen -lf "$WORK/one" >/dev/null 2>&1 || die 'OpenSSH rejected a public key (material omitted)'
  printf '%s\n' "$id"
}
personal_id=$(validate_key "$PERSONAL_KEY")
printf '%s\n' "$personal_id" > "$WORK/personal"
: > "$WORK/static"
for key in "$STATIC_KEY_1" "$STATIC_KEY_2"; do
  id=$(validate_key "$key")
  [[ "$id" == sk-* ]] || die 'Expected a FIDO2 static key'
  ! grep -Fqx -- "$id" "$WORK/static" || die 'Duplicate static FIDO2 keys'
  printf '%s\n' "$id" >> "$WORK/static"
done
printf 'Downloading SSH ID @proms...\n'
if ! curl --proto '=https' --proto-redir '=https' --tlsv1.2 --fail --silent --show-error \
     --location --retry 2 --connect-timeout 10 --max-time 30 "$URL" > "$WORK/raw"; then
  die 'SSH ID download failed; authorized_keys unchanged'
fi
tr -d '\r' < "$WORK/raw" > "$WORK/lines"
: > "$WORK/dynamic"
while IFS= read -r line || [[ -n "$line" ]]; do
  [[ "$line" =~ ^[[:space:]]*$ || "$line" =~ ^[[:space:]]*# ]] && continue
  # Validate every received key, including duplicate entries, before deduplication.
  id=$(validate_key "$line")
  grep -Fqx -- "$id" "$WORK/dynamic" || printf '%s\n' "$id" >> "$WORK/dynamic"
done < "$WORK/lines"
[[ -s "$WORK/dynamic" ]] || die 'SSH ID returned no valid keys; authorized_keys unchanged'
{
  printf '%s\n' "$SSHID_BEGIN"
  while IFS= read -r id; do
    [[ "$id" == "$personal_id" ]] || printf '%s\n' "$id"
  done < "$WORK/dynamic"
  printf '%s\n\n%s\n' "$SSHID_END" "$PERSONAL_BEGIN"
  cat "$WORK/personal"
  printf '%s\n\n%s\n' "$PERSONAL_END" "$STATIC_BEGIN"
  while IFS= read -r id; do
    grep -Fqx -- "$id" "$WORK/dynamic" || printf '%s\n' "$id"
  done < "$WORK/static"
  printf '%s\n' "$STATIC_END"
} > "$WORK/new"
# Verify the final assembled set, including all mandatory managed identities.
grep -Fqx -- "$personal_id" "$WORK/new" || die 'Required PERSONAL ED25519 identity missing from assembled keys'
while IFS= read -r id; do
  grep -Fqx -- "$id" "$WORK/new" || die 'Required FIDO2 identity missing from assembled keys'
done < "$WORK/static"
count=0
while IFS= read -r line; do
  [[ "$line" =~ ^[[:space:]]*$ || "$line" == \#* ]] && continue
  validate_key "$line" >/dev/null
  count=$((count + 1))
done < "$WORK/new"
chmod 600 "$WORK/new"
chown root:root "$WORK/new"
if cmp -s "$AUTH_KEYS" "$WORK/new"; then
  chmod 600 "$AUTH_KEYS"
  chown root:root "$AUTH_KEYS"
  printf 'Proms authorized_keys unchanged (%s active keys).\n' "$count"
else
  if [[ -e "$AUTH_KEYS" ]]; then
    for directory in /root/backups /root/backups/vps-bootstrap; do
      [[ ! -L "$directory" ]] || die 'Refusing symlinked SSH backup directory'
      install -d -m 700 -o root -g root "$directory"
    done
    backup=$(mktemp -d "/root/backups/vps-bootstrap/$(date +%Y%m%d-%H%M%S)-$$.XXXXXX")
    cp -- "$AUTH_KEYS" "$backup/root-keys.saved"
    chmod 600 "$backup/root-keys.saved"
    chown root:root "$backup/root-keys.saved"
    printf 'Previous keys saved for console recovery: %s/root-keys.saved\n' "$backup"
  fi
  # Both paths are below .ssh: rename is atomic and cannot expose an empty file.
  mv -fT -- "$WORK/new" "$AUTH_KEYS"
  printf 'Proms authorized_keys replaced (%s active keys); provider/unknown keys removed.\n' "$count"
fi
printf 'Active key fingerprints (no key bodies):\n'
ssh-keygen -lf "$AUTH_KEYS" -E sha256
UPDATER
}

provision_proms_ssh_keys() {
  log "Provision exclusive Proms SSH keys before upgrades and SSH/firewall changes"
  # Minimal prerequisites only. Full package operations follow key provisioning.
  local -a prerequisites=()
  command -v curl >/dev/null || prerequisites+=(curl)
  command -v ssh-keygen >/dev/null || prerequisites+=(openssh-client)
  command -v flock >/dev/null || prerequisites+=(util-linux)
  [[ -s /etc/ssl/certs/ca-certificates.crt ]] || prerequisites+=(ca-certificates)
  if (( ${#prerequisites[@]} )); then
    apt_update
    apt_run --no-remove -y install "${prerequisites[@]}"
  fi
  write_proms_key_updater > "$STATE_DIR/update-sshid-proms"
  chmod 700 "$STATE_DIR/update-sshid-proms"
  bash "$STATE_DIR/update-sshid-proms" || die "SSH provisioning failed; refusing to continue bootstrap"
  install -d -m 755 /usr/local/sbin
  backup_file /usr/local/sbin/update-sshid-proms
  local staged
  staged=$(mktemp /usr/local/sbin/.update-sshid-proms.XXXXXX)
  if ! install -m 700 -o root -g root "$STATE_DIR/update-sshid-proms" "$staged" ||
     ! mv -fT -- "$staged" /usr/local/sbin/update-sshid-proms; then
    rm -f -- "$staged"
    die "Could not install local key updater"
  fi
  pass_check "Managed Proms authorized_keys content provisioned exclusively; local updater: sudo update-sshid-proms"
}

check_root_authorized_keys() {
  log "Validate existing root SSH keys without changing managed sections"
  local keys=/root/.ssh/authorized_keys line type rest valid=0
  [[ ! -L /root/.ssh && ! -L "$keys" && -f "$keys" && -s "$keys" ]] ||
    die "Expected a nonempty regular /root/.ssh/authorized_keys; run your key installer first"
  command -v ssh-keygen >/dev/null || die "Install openssh-client first"
  # Same lock as update-sshid-proms; release it immediately after this check.
  exec 8>/root/.ssh/.update-sshid-proms.lock
  flock -x 8
  VALID_KEY_TYPES=()
  while IFS= read -r line || [[ -n "$line" ]]; do
    read -r type rest <<< "$line"
    case "$type" in
      ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521|sk-ssh-ed25519@openssh.com|sk-ecdsa-sha2-nistp256@openssh.com)
        printf '%s\n' "$line" > "$STATE_DIR/key.pub"
        if ssh-keygen -lf "$STATE_DIR/key.pub" >/dev/null 2>&1; then
          valid=$((valid + 1))
          VALID_KEY_TYPES+=("$type")
        else
          die "Malformed public key found in authorized_keys"
        fi
        ;;
      # Preserve comments and option-prefixed keys. Restricted keys alone do
      # not prove that an interactive root login is possible.
    esac
  done < "$keys"
  (( valid > 0 )) || die "No unrestricted OpenSSH-validated key found; check your key installer"
  chmod 700 /root/.ssh
  chmod 600 "$keys"
  chown root:root /root/.ssh "$keys"
  flock -u 8
  exec 8>&-
  pass_check "Validated $valid unrestricted SSH keys; managed sections preserved"
  summary_set keys ok "$valid managed keys validated"
}

# Read-only probe of cloud-init (optional) and the four APT/dpkg POSIX locks.
# Never removes lock files, signals processes or substitutes flock(2).
# Exit 0: idle; 75: busy (reasons on stdout); anything else: state unknown.
package_manager_busy() {
  command -v python3 >/dev/null || return 1
  python3 - "${1:-}" <<'PY'
import errno, fcntl, json, os, shutil, subprocess, sys
reasons = []
if sys.argv[1] == 'cloud-init' and shutil.which('cloud-init'):
    try:
        result = subprocess.run(['cloud-init', 'status', '--format', 'json'],
                                capture_output=True, text=True, timeout=60)
        status = json.loads(result.stdout)['status']
    except Exception:
        sys.exit(1)
    if status == 'running':
        reasons.append('cloud-init (still running)')
    elif status not in ('done', 'error', 'disabled', 'not started', 'not run', 'degraded done'):
        sys.exit(1)
try:
    with open('/proc/locks') as handle:
        kernel_locks = handle.read().splitlines()
except OSError:
    kernel_locks = []
def holders(inode):
    names = set()
    for line in kernel_locks:
        fields = line.split()
        if len(fields) < 6 or fields[1] == '->' or fields[5].rsplit(':', 1)[-1] != str(inode):
            continue
        try:
            with open('/proc/' + fields[4] + '/comm') as handle:
                names.add(handle.read().strip())
        except OSError:
            pass
    return ', '.join(sorted(names)) or 'an unidentified process'
for path in ('/var/lib/dpkg/lock-frontend', '/var/lib/dpkg/lock',
             '/var/lib/apt/lists/lock', '/var/cache/apt/archives/lock'):
    try:
        fd = os.open(path, os.O_RDWR | os.O_NOFOLLOW)
    except FileNotFoundError:
        continue
    except OSError:
        sys.exit(1)
    try:
        try:
            fcntl.lockf(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError as error:
            if error.errno not in (errno.EACCES, errno.EAGAIN):
                sys.exit(1)
            reasons.append('apt lock ' + path + ' held by ' + holders(os.fstat(fd).st_ino))
    finally:
        os.close(fd)
if reasons:
    print('; '.join(reasons))
    sys.exit(75)
PY
}

# Wait until cloud-init (optional) and APT/dpkg locks are free, up to a limit.
wait_package_manager() {
  local stage="$1" scope="${2:-}" start="${3:-$SECONDS}" limit=$((10#$APT_WAIT_TIMEOUT))
  local reason rc elapsed next_report=0 announced=0 delay changes
  while :; do
    rc=0
    reason="$(package_manager_busy "$scope")" || rc=$?
    elapsed=$((SECONDS - start))
    changes='This command was not started.'
    [[ -n "$CURRENT_STAGE" ]] || changes='No system changes were made.'
    if (( rc == 0 )); then
      if (( elapsed >= limit && (limit > 0 || announced) )); then
        die "APT_WAIT_TIMEOUT (${limit}s) expired before: $stage. $changes Re-run the bootstrap after background package work finishes."
      fi
      (( ! announced )) || printf 'Package manager is free after %ss; continuing with: %s\n' "$elapsed" "$stage"
      return 0
    fi
    (( rc == 75 )) || die "Cannot inspect cloud-init/APT lock state before: $stage. $changes Refusing to continue."
    if (( ! announced )); then
      printf '\nWaiting for %s before: %s\n' "$reason" "$stage"
      printf 'Wait budget: %ss, checked every %ss. Worst case for a whole run: %ss of startup waiting plus up to %ss of lock waiting per apt-get command.\n' \
        "$limit" "$APT_WAIT_POLL" "$limit" "$limit"
      announced=1
      next_report=$((elapsed + APT_WAIT_REPORT))
    elif (( elapsed >= next_report )); then
      printf 'Still waiting for %s before: %s (%ss of %ss)\n' "$reason" "$stage" "$elapsed" "$limit"
      next_report=$((elapsed + APT_WAIT_REPORT))
    fi
    if (( elapsed >= limit )); then
      die "Timed out after ${elapsed}s waiting for $reason before: $stage. $changes Re-run the bootstrap after background package work finishes (check: cloud-init status; ps -C apt,apt-get,dpkg,unattended-upgr). APT_WAIT_TIMEOUT sets the limit in seconds."
    fi
    delay=$((limit - elapsed))
    (( delay <= APT_WAIT_POLL )) || delay=$APT_WAIT_POLL
    sleep "$delay"
  done
}

# Keep all lock waiting in the probe loop, including after a lock acquisition race.
# Run each apt-get attempt to completion and retry only on lock-only errors.
apt_run() {
  local arg skip=0 command=apt-get stage rc attempt=1 start=$SECONDS errors
  local limit=$((10#$APT_WAIT_TIMEOUT))
  for arg in "$@"; do
    if (( skip )); then skip=0
    elif [[ "$arg" == -o ]]; then skip=1
    elif [[ "$arg" != -* ]]; then command+=" $arg"; break
    fi
  done
  stage="${CURRENT_STAGE:-bootstrap} ($command)"
  export DEBIAN_FRONTEND=noninteractive
  export NEEDRESTART_MODE=a
  while :; do
    wait_package_manager "$stage" '' "$start"
    rc=0
    apt-get -o DPkg::Lock::Timeout=0 \
      -o Acquire::Retries=3 -o Acquire::http::Timeout=30 -o Acquire::https::Timeout=30 \
      "$@" 2>"$STATE_DIR/apt-stderr" || rc=$?
    cat -- "$STATE_DIR/apt-stderr" >&2 || :
    (( rc != 0 )) || return 0
    errors="$(grep '^E: ' "$STATE_DIR/apt-stderr" || :)"
    if [[ -z "$errors" ]] || (( attempt >= APT_MAX_ATTEMPTS )) ||
       grep -Ev '^E: (Could not get lock |Unable to lock |Unable to acquire the dpkg frontend lock)' <<< "$errors" >/dev/null; then
      return "$rc"
    fi
    if (( SECONDS - start >= limit )); then
      printf '\nAPT_WAIT_TIMEOUT (%ss) expired after a lock conflict during: %s; no retry will start.\n' \
        "$limit" "$stage" >&2
      return "$rc"
    fi
    attempt=$((attempt + 1))
    printf '\nAPT lock was taken by another process during: %s; waiting and retrying (attempt %s of %s)\n' \
      "$stage" "$attempt" "$APT_MAX_ATTEMPTS"
  done
}

# Prepare only changed files. Keep third-party records, including ones in mixed files.
plan_ubuntu_archives() {
  python3 - "$1" "$2" "$VERSION_CODENAME" "$3" <<'PY'
import pathlib, re, sys
from urllib.parse import urlsplit

root, stage = map(pathlib.Path, sys.argv[1:3])
series, scheme = sys.argv[3:]
parts = root / 'sources.list.d'
target = parts / 'ubuntu.sources'
key = '/usr/share/keyrings/ubuntu-archive-keyring.gpg'
suites = {series + s for s in ('', '-updates', '-security', '-backports')}
components = {'main','restricted','universe','multiverse'}
source_packages = False

def official(uri, suite, areas, signed):
    if not suite or not suites.intersection(suite) or not set(areas).intersection(components):
        return False
    if signed and signed != key:
        return False
    def mirror(value):
        u = urlsplit(value)
        return (u.hostname in ('archive.ubuntu.com','security.ubuntu.com','mirrors.ubuntu.com')
                or (u.hostname or '').endswith('.archive.ubuntu.com')
                or u.path.rstrip('/').endswith('/ubuntu'))
    if not (signed == key or all(map(mirror, uri))):
        return False
    if not set(suite) <= suites or not set(areas) <= components:
        sys.exit('Mixed Ubuntu suites or components; sources unchanged')
    return True

def deb822(block):
    global source_packages
    values = {}
    last = ''
    for line in block.splitlines():
        if line.startswith('#'):
            continue
        if line[:1].isspace() and last:
            values[last] += ' ' + line.strip()
        elif ':' in line:
            name, value = line.split(':', 1)
            last = name.lower()
            values[last] = value.strip()
    if values.get('enabled','yes').lower() in ('no','false','0'):
        return block
    types = values.get('types','').split()
    if 'deb' not in types or not official(values.get('uris','').split(),
            values.get('suites','').split(), values.get('components','').split(),
            values.get('signed-by','')):
        return block
    source_packages |= 'deb-src' in types
    return '\n'.join(l for l in block.splitlines() if l.startswith('#'))

def legacy(line):
    match = re.match(r'^\s*deb\s+(?:\[([^\]]*)\]\s+)?(\S+)\s+(\S+)\s+(.+)', line.partition('#')[0])
    if match:
        opts, uri, suite, areas = match.groups()
        signed = re.search(r'(?:^|\s)signed-by=(\S+)', opts or '', re.I)
        if official([uri], [suite], areas.split(), signed[1] if signed else ''):
            return '# Disabled by vps-tools: ' + line
    return line

if parts.is_symlink() or not parts.is_dir():
    sys.exit('Invalid APT sources directory')
paths = {root / 'sources.list', target}
paths.update(p for p in parts.iterdir() if re.fullmatch(r'[\w.-]+\.(list|sources)',p.name,re.ASCII))
original, changed = {}, {}
for path in sorted(paths):
    if path.is_symlink() or (path.exists() and not path.is_file()):
        sys.exit('Unsupported APT source file; no changes made')
    raw = path.read_bytes() if path.exists() else b''
    original[path] = raw
    text = raw.decode('utf-8','surrogateescape')
    if path.suffix == '.list':
        updated = ''.join(map(legacy, text.splitlines(keepends=True)))
    else:
        blocks = re.split(r'\n[ \t]*\n+', text)
        kept = list(map(deb822, blocks))
        updated = text if blocks == kept else '\n\n'.join(b.rstrip('\n') for b in kept if b.strip())
        if updated and updated != text:
            updated += '\n'
    changed[path] = updated

def stanza(host, names):
    types = 'deb deb-src' if source_packages else 'deb'
    return (f'Types: {types}\nURIs: {scheme}://{host}.ubuntu.com/ubuntu/\nSuites: {names}\n'
            f'Components: main restricted universe multiverse\nSigned-By: {key}\n')

rest = changed[target].rstrip('\n')
changed[target] = ((rest + '\n\n' if rest else '') +
                   stanza('archive', f'{series} {series}-updates {series}-backports') + '\n' +
                   stanza('security', f'{series}-security'))
with (stage / 'paths').open('w') as out:
    for path, value in changed.items():
        data = value.encode('utf-8','surrogateescape')
        if original[path] != data:
            (stage / path.name).write_bytes(data)
            print(path, file=out)
PY
}

configure_ubuntu_archives() {
  local arch stage="$STATE_DIR/archives" scheme=https path tmp
  local -a paths
  arch=$(dpkg --print-architecture)
  if [[ "$arch" != amd64 ]]; then
    summary_set archives info "Исходные репозитории сохранены ($arch)"
    return 0
  fi
  [[ -s /usr/share/keyrings/ubuntu-archive-keyring.gpg ]] || die "Ubuntu archive keyring missing"
  [[ -s /etc/ssl/certs/ca-certificates.crt ]] || scheme=http
  mkdir -m 700 "$stage"
  plan_ubuntu_archives /etc/apt "$stage" "$scheme"
  mapfile -t paths < "$stage/paths"
  if (( ${#paths[@]} )); then
    begin_transaction apt-sources "${paths[@]}"
    for path in "${paths[@]}"; do
      tmp=$(mktemp "${path%/*}/.ubuntu-sources.XXXXXX")
      if ! { if [[ -e "$path" ]]; then cp -p -- "$path" "$tmp"; else chmod 644 "$tmp"; fi; } ||
         ! cat "$stage/${path##*/}" > "$tmp" || ! mv -Tf -- "$tmp" "$path"; then
        rm -f -- "$tmp"
        die "Не удалось записать источники Ubuntu"
      fi
    done
  fi
  log "Ubuntu: $scheme://archive.ubuntu.com + $scheme://security.ubuntu.com"
  apt_run -o APT::Update::Error-Mode=any -o APT::Get::List-Cleanup=false update ||
    die "Не удалось обновить индексы APT. Проверь ошибки источников выше."
  if (( ${#paths[@]} )); then commit_transaction; fi
  summary_set archives ok "archive.ubuntu.com / security.ubuntu.com"
}

apt_update() {
  apt_run -o APT::Update::Error-Mode=any update
}

apt_install_base_packages() {
  log "APT update and install base packages"

  apt_update

  apt_run -o Dpkg::Options::="--force-confdef" \
    -o Dpkg::Options::="--force-confold" \
    -y install \
      python3 \
      python3-apt \
      python3-systemd \
      update-notifier-common \
      ca-certificates \
      curl \
      tzdata \
      openssh-server \
      systemd-resolved \
      unattended-upgrades \
      ubuntu-pro-client \
      fail2ban \
      ufw \
      nftables

  pass_check "Base packages installed"
}

set_timezone() {
  log "Set server timezone to ${TIMEZONE}"

  if [[ ! -f "/usr/share/zoneinfo/${TIMEZONE}" ]]; then
    die "Timezone ${TIMEZONE} does not exist under /usr/share/zoneinfo"
  fi

  timedatectl set-timezone "$TIMEZONE"
  timedatectl set-ntp true || true

  # Keep /etc/timezone in sync for tools that still read it directly.
  echo "$TIMEZONE" > /etc/timezone
  dpkg-reconfigure -f noninteractive tzdata >/dev/null 2>&1 || true

  if timedatectl status | grep -q "Time zone: ${TIMEZONE}"; then
    pass_check "Timezone set to ${TIMEZONE}"
  else
    fail_check "Timezone was not confirmed as ${TIMEZONE}; check: timedatectl status"
  fi
}

pro_field() {
  python3 -c '
import json,sys
d=json.load(sys.stdin)
if sys.argv[1] == "attached":
    assert type(d["attached"]) is bool
    print(str(d["attached"]).lower())
else:
    services=d["services"]
    s=next((s for s in services if s["name"] == sys.argv[1]), {})
    state = s.get("status", "missing")
    # Both supported Pro clients use a Unicode em dash for not entitled.
    print("unavailable" if state == "\u2014" else state)
' "$1"
}

cleanup_ipv6_guard() {
  [[ -n "$STATE_DIR" && -f "$STATE_DIR/ipv6-route-owned" ]] || return 0
  if ! ip -6 route del unreachable default metric 1; then
    warn "Could not remove bootstrap-owned IPv6 guard; inspect: ip -6 route show default. Ownership marker retained in $STATE_DIR"
    return 1
  fi
  rm -f -- "$STATE_DIR/ipv6-route-owned"
  log "Removed bootstrap-owned temporary IPv6 unreachable route"
}

probe_bootstrap_https() {
  # Ignore curlrc/proxies: measure the actual provider address family and TLS.
  # HTTP error status still proves connectivity; never disable certificate checks.
  curl -q --noproxy '*' --silent --show-error --output /dev/null \
    --connect-timeout 4 --max-time 7 --write-out '%{remote_ip} %{time_total}' \
    "$@" https://contracts.canonical.com/
}

configure_bootstrap_ipv4_fallback() {
  log "Probe IPv4/IPv6 connectivity before Ubuntu Pro"
  local ipv6 dual mode ipv6_rc=0 dual_rc=0
  if probe_bootstrap_https -4 >/dev/null; then BOOTSTRAP_IPV4=OK; else BOOTSTRAP_IPV4=FAILED; fi
  if ipv6="$(probe_bootstrap_https -6)"; then PROVIDER_IPV6=OK; else PROVIDER_IPV6=FAILED; fi
  if [[ "$BOOTSTRAP_IPV4" != OK ]]; then
    warn "IPv4 connectivity probe failed; temporary IPv6 guard skipped"
    return 0
  fi
  [[ "$PROVIDER_IPV6" != OK ]] || return 0
  if ! ip -6 -j route show table main exact default > "$STATE_DIR/ipv6-defaults.json" ||
     ! ip -6 -j address show scope global > "$STATE_DIR/ipv6-addresses.json"; then
    warn "Cannot inspect IPv6 configuration; temporary guard skipped"
    return 0
  fi
  if ! mode="$(python3 - "$STATE_DIR" <<'PY'
import json, pathlib, sys
root = pathlib.Path(sys.argv[1])
routes = json.loads((root / 'ipv6-defaults.json').read_text())
addresses = json.loads((root / 'ipv6-addresses.json').read_text())
if any(r.get('type') == 'unreachable' and r.get('metric') == 1 for r in routes):
    print('existing')
elif (any(r.get('type', 'unicast') == 'unicast' for r in routes)
      and any(a.get('family') == 'inet6' and a.get('scope') == 'global'
              for link in addresses for a in link.get('addr_info', []))):
    print('configured')
else:
    print('not-configured')
PY
  )"; then
    warn "Cannot parse IPv6 configuration; temporary guard skipped"
    return 0
  fi
  if [[ "$mode" == existing ]]; then
    warn "Existing administrator IPv6 unreachable default metric 1 preserved; bootstrap will not remove it"
    return 0
  fi
  if [[ "$mode" != configured ]]; then
    PROVIDER_IPV6=not-configured
    return 0
  fi
  if ! detect_ssh_ports; then
    warn "Cannot confirm current SSH context; temporary IPv6 guard skipped"
    return 0
  fi
  if [[ ${#SSH_CONTEXTS[@]} -eq 0 && "$CURRENT_SSH_PORT" != '-' ]]; then
    warn "Current SSH address family is unknown; temporary IPv6 guard skipped"
    return 0
  fi
  if ! python3 - "${SSH_CONTEXTS[@]}" <<'PY'
import ipaddress, sys
for context in sys.argv[1:]:
    remote, _, local, _ = context.split()
    for value in (remote, local):
        address = ipaddress.ip_address(value)
        if (getattr(address, 'ipv4_mapped', None) or address).version != 4:
            sys.exit(1)
PY
  then
    warn "Current/candidate SSH connection uses IPv6 or has an invalid address; temporary IPv6 guard skipped"
    return 0
  fi
  # Bash waits for this foreground child before handling INT/TERM. Block those
  # signals in the child across route add + ownership recording, so EXIT cleanup
  # cannot miss a successfully added route. No separate trap system is installed.
  if ! python3 - "$STATE_DIR/ipv6-route-owned" <<'PY'
import os, pathlib, signal, subprocess, sys
signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGINT, signal.SIGTERM})
marker = pathlib.Path(sys.argv[1])
fd = os.open(marker, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
os.close(fd)
try:
    subprocess.run(['ip', '-6', 'route', 'add', 'unreachable', 'default', 'metric', '1'], check=True)
except BaseException:
    marker.unlink()
    raise
PY
  then
    warn "Could not add temporary IPv6 guard; existing routes preserved"
    return 0
  fi
  if ipv6="$(probe_bootstrap_https -6)"; then ipv6_rc=0; else ipv6_rc=$?; fi
  if dual="$(probe_bootstrap_https)"; then dual_rc=0; else dual_rc=$?; fi
  if python3 - "$ipv6_rc" "$ipv6" "$dual_rc" "$dual" <<'PY'
import ipaddress, sys
# A probe reaching its timeout is not proof of a fail-fast network error.
try:
    address, elapsed = sys.argv[4].split()
    valid = (int(sys.argv[1]) not in (0, 28) and float(sys.argv[2].split()[-1]) < 3
             and int(sys.argv[3]) == 0 and ipaddress.ip_address(address).version == 4
             and float(elapsed) < 7)
except (ValueError, IndexError):
    valid = False
sys.exit(0 if valid else 1)
PY
  then
    IPV4_FALLBACK=used
    warn "Provider IPv6 is configured but external IPv6 connectivity failed; bootstrap temporarily used IPv4 fallback. Provider IPv6 routing should be checked."
  else
    cleanup_ipv6_guard || die "Could not restore IPv6 routing after failed guard verification"
    warn "Temporary IPv6 guard did not provide verified fast IPv4 fallback; removed it"
  fi
}

read_ubuntu_pro_token() {
  if [[ "$CONFIGURE_PRO" -eq 0 ]]; then
    unset UBUNTU_PRO_TOKEN
  elif [[ -z "${UBUNTU_PRO_TOKEN:-}" && -t 0 ]]; then
    read -rsp "Ubuntu Pro token (Enter to skip): " UBUNTU_PRO_TOKEN || UBUNTU_PRO_TOKEN=""
    echo
  fi
}

configure_ubuntu_pro() {
  ESM_REPOS_ENABLED=0
  if [[ "$CONFIGURE_PRO" -eq 0 ]]; then
    unset UBUNTU_PRO_TOKEN
    summary_set pro info "skipped by --nopro"
    return 0
  fi
  log "Check Ubuntu Pro attachment, ESM Infra, ESM Apps and Livepatch"
  local token="${UBUNTU_PRO_TOKEN:-}" status attached service state
  unset UBUNTU_PRO_TOKEN
  if ! status="$(pro status --all --format json)" ||
     ! attached="$(pro_field attached <<< "$status")"; then
    fail_check "Cannot read Ubuntu Pro status; no attachment changes made"
    summary_set pro fail "Cannot read Ubuntu Pro status"
    return 0
  fi
  if [[ "$attached" != true ]]; then
    if [[ -z "$token" ]]; then
      warn "No Ubuntu Pro token provided; Pro services skipped"
      summary_set pro warn "not attached (optional)"
      return 0
    fi
    if [[ ! -s /etc/machine-id ]]; then
      log "Initialize missing machine ID"
      if ! systemd-machine-id-setup || [[ ! -s /etc/machine-id ]]; then
        unset token
        fail_check "Failed to initialize machine ID before Ubuntu Pro attachment"
        summary_set pro fail "Machine ID initialization failed"
        return 0
      fi
    fi
    # JSON is valid YAML; keep the token out of command arguments and logs.
    printf '%s' "$token" | python3 -c 'import json,sys; json.dump({"token":sys.stdin.read()},sys.stdout)' > "$STATE_DIR/pro-attach.yaml"
    if ! pro attach --no-auto-enable --attach-config "$STATE_DIR/pro-attach.yaml"; then
      rm -f "$STATE_DIR/pro-attach.yaml"
      unset token
      fail_check "Ubuntu Pro attachment failed; inspect pro status"
      summary_set pro fail "Ubuntu Pro attachment failed"
      return 0
    fi
    rm -f "$STATE_DIR/pro-attach.yaml"
  fi
  unset token
  if ! status="$(pro status --all --format json)" ||
     [[ "$(pro_field attached <<< "$status")" != true ]]; then
    fail_check "Ubuntu Pro attachment could not be confirmed"
    summary_set pro fail "Ubuntu Pro attachment could not be confirmed"
    return 0
  fi
  pass_check "Ubuntu Pro attached"
  summary_set pro ok "attached"
  for service in esm-infra esm-apps livepatch; do
    state="$(pro_field "$service" <<< "$status")"
    if [[ "$state" == disabled ]]; then
      if ! pro enable --assume-yes "$service"; then
        fail_check "Failed to enable $service"
        summary_set pro fail "Failed to enable $service"
        continue
      fi
      if ! status="$(pro status --all --format json)"; then
        fail_check "Cannot verify $service after enable"
        summary_set pro fail "Cannot verify $service after enable"
        return 0
      fi
      state="$(pro_field "$service" <<< "$status")"
      if [[ "$state" == enabled && "$service" == esm-* ]]; then
        ESM_REPOS_ENABLED=1
      fi
    fi
    case "$state" in
      enabled) pass_check "Ubuntu Pro $service enabled" ;;
      n/a|unavailable|inapplicable|-)
        warn "Ubuntu Pro $service unavailable for this machine/subscription ($state); inspect pro status --all"; summary_set pro warn "attached; $service unavailable ($state)" ;;
      *) fail_check "Ubuntu Pro $service is not enabled ($state)"; summary_set pro fail "Ubuntu Pro $service is not enabled ($state)" ;;
    esac
  done
  if [[ "$(pro_field livepatch <<< "$status")" == enabled ]]; then
    if [[ -x /snap/bin/canonical-livepatch ]]; then
      if ! /snap/bin/canonical-livepatch status --verbose; then
        fail_check "Livepatch client health check failed"
        summary_set pro fail "Livepatch client health check failed"
      fi
    else
      warn "Pro reports Livepatch enabled but its client was not found"
      summary_set pro warn "attached; Livepatch client not found"
    fi
  fi
}

protect_manual_packages() {
  log "Mark critical packages as manually installed before autoremove"

  local pkgs=(
    openssh-server
    systemd
    systemd-sysv
    systemd-resolved
    ubuntu-minimal
    ubuntu-server
    cloud-init
    netplan.io
    sudo
    ca-certificates
    curl
    tzdata
    ubuntu-pro-client
    unattended-upgrades
    fail2ban
    ufw
    nftables
  )

  local pkg status rc failed=0
  for pkg in "${pkgs[@]}"; do
    rc=0
    status=$(dpkg-query -W -f='${Status}\n' "$pkg" 2>/dev/null) || rc=$?
    # For a single package, dpkg-query -W returns 1 when there is no match.
    case "$rc" in
      0) [[ "$status"$'\n' == *' installed'$'\n'* ]] || continue ;;
      1) continue ;;
      *)
        fail_check "dpkg-query failed for $pkg (exit $rc); autoremove skipped"
        failed=1
        continue
        ;;
    esac
    apt-mark manual "$pkg" >/dev/null 2>&1 || rc=$?
    if (( rc != 0 )); then
      fail_check "apt-mark manual failed for $pkg (exit $rc); autoremove skipped"
      failed=1
    fi
  done

  (( ! failed )) || return 1
  pass_check "Critical installed packages marked manual where present"
}

initial_full_upgrade() {
  log "Initial full upgrade"

  if [[ "$RUN_UPGRADE" -ne 1 ]]; then
    warn "Package upgrades were skipped by --no-upgrade"
    summary_set upgrade warn "skipped by --no-upgrade"
    return 0
  fi

  apt_update

  apt_run -o Dpkg::Options::="--force-confdef" \
    -o Dpkg::Options::="--force-confold" \
    --no-remove -y dist-upgrade
}

apt_cleanup() {
  log "APT cleanup"
  if [[ "$RUN_AUTOREMOVE" -eq 1 ]] && protect_manual_packages; then
    apt_run -y autoremove --purge
  fi
  apt_clean_cache

  if [[ "$RUN_UPGRADE" -eq 1 ]]; then
    pass_check "Full upgrade and APT cache cleanup completed"
    summary_set upgrade ok "upgrade and cleanup completed"
  fi
}

apt_clean_cache() {
  apt_run clean || return $?
  summary_set apt_cache ok "cleaned"
}

ssh_policy_ok() {
  local effective="$1" algorithms type
  algorithms=",$(awk '$1 == "pubkeyacceptedalgorithms" {print $2}' <<< "$effective"),"
  for type in "${VALID_KEY_TYPES[@]}"; do
    if [[ "$type" == ssh-rsa ]]; then
      # RSA keys can use modern SHA-2 signatures; never re-enable SHA-1 ssh-rsa.
      [[ "$algorithms" == *,rsa-sha2-256,* || "$algorithms" == *,rsa-sha2-512,* ]] || return 1
    else
      [[ "$algorithms" == *",$type,"* ]] || return 1
    fi
  done
  grep -qx 'pubkeyauthentication yes' <<< "$effective" &&
  grep -qx 'passwordauthentication no' <<< "$effective" &&
  grep -qx 'kbdinteractiveauthentication no' <<< "$effective" &&
  grep -qx 'permitemptypasswords no' <<< "$effective" &&
  grep -qx 'x11forwarding no' <<< "$effective" &&
  grep -Eq '^permitrootlogin (without-password|prohibit-password)$' <<< "$effective" &&
  grep -Eq '^authenticationmethods (any|publickey)$' <<< "$effective" &&
  grep -qx 'authorizedkeysfile .ssh/authorized_keys' <<< "$effective"
}

# Standard paths only: source locations aid investigation, never prove policy.
ssh_authority_sources() {
  local file rc=0
  for file in /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf; do
    [[ -f "$file" ]] || continue
    if [[ -r "$file" ]]; then
      printf '%s\n' "$file" || return 1
    else
      rc=1
    fi
  done
  return "$rc"
}

ssh_authority_source_lines() {
  local directive="$1" file files
  files="$(ssh_authority_sources)" || return 1
  [[ -n "$files" ]] || return 0
  while IFS= read -r file; do
    awk -v directive="$directive" 'tolower($1) == directive {
      print FILENAME ":" FNR ":" $0
    }' "$file" || return 1
  done <<< "$files"
}

ssh_authority_finding() {
  local directive="$1" value="$2" context="$3" meaning="$4" details="${5:-}" sources command='sshd -T' identity i
  identity="$directive"$'\034'"$value"$'\034'"$details"
  for i in "${!SSH_AUTHORITY_FINDING_KEYS[@]}"; do
    if [[ "${SSH_AUTHORITY_FINDING_KEYS[$i]}" == "$identity" ]]; then
      SSH_AUTHORITY_FINDING_CONTEXTS[$i]+=$'\n'"  - $context"
      return 0
    fi
  done
  SSH_AUTHORITY_FINDING_KEYS+=("$identity")
  SSH_AUTHORITY_FINDING_CONTEXTS+=("  - $context")
  [[ "$context" == base ]] || command="sshd -T -C '$context'"
  if ! sources="$(ssh_authority_source_lines "$directive")"; then
    sources='effective value confirmed by sshd -T; source lookup unavailable in standard /etc/ssh paths'
  fi
  [[ -n "$sources" ]] || sources='effective value confirmed by sshd -T; source not located in standard /etc/ssh paths'
  SSH_AUTHORITY_FINDINGS+=("Effective root SSH configuration:
  $directive $value
${details}Meaning:
  $meaning
Source location (investigation hints, not policy evidence):
$sources
Where to investigate:
  $command | grep -i $directive
  sshd -T -C '<tested root -C context listed above>' | grep -i $directive
  grep -ni $directive /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf")
  warn "Additional effective root SSH authority detected: $directive $value ($context)"
}

# Called only with the same effective output that passed ssh_policy_ok.
ssh_authority_audit_context() {
  local effective="$1" context="$2" key value details
  local -A policy=()
  SSH_AUTHORITY_CONTEXTS+=("$context")
  while read -r key value; do
    case "$key" in
      authorizedkeysfile|authorizedkeyscommand|authorizedkeyscommanduser|trustedusercakeys|authorizedprincipalsfile|authorizedprincipalscommand|authorizedprincipalscommanduser|authenticationmethods|pubkeyauthentication|passwordauthentication|kbdinteractiveauthentication|hostbasedauthentication|gssapiauthentication|permitrootlogin|usepam)
        policy["$key"]="$value" ;;
    esac
  done <<< "$effective"
  if [[ "${policy[authorizedkeyscommand]:-none}" != none ]]; then
    ssh_authority_finding authorizedkeyscommand "${policy[authorizedkeyscommand]}" "$context" \
      'sshd may accept public keys returned by this command even when absent from /root/.ssh/authorized_keys.' \
      "  authorizedkeyscommanduser ${policy[authorizedkeyscommanduser]:-none}"$'\n'
  fi
  if [[ "${policy[trustedusercakeys]:-none}" != none ]]; then
    details="  authorizedprincipalsfile ${policy[authorizedprincipalsfile]:-none}
  authorizedprincipalscommand ${policy[authorizedprincipalscommand]:-none}
  authorizedprincipalscommanduser ${policy[authorizedprincipalscommanduser]:-none}
"
    ssh_authority_finding trustedusercakeys "${policy[trustedusercakeys]}" "$context" \
      'User certificates signed by this trusted CA may authorize SSH access without the ordinary public key existing in the managed /root/.ssh/authorized_keys file.' "$details"
  fi
  if [[ "${policy[authenticationmethods]:-}" == any ]]; then
    for key in hostbasedauthentication gssapiauthentication; do
      if [[ "${policy[$key]:-no}" == yes ]]; then
        ssh_authority_finding "$key" yes "$context" \
          'May provide an additional root authentication path if the corresponding host/GSSAPI trust infrastructure is configured.'
      fi
    done
  fi
}

ssh_authority_match_notice() {
  local file sources
  local -a files=()
  SSH_AUTHORITY_NOTICE=""
  SSH_AUTHORITY_SOURCE_LIMITATION=""
  if ! sources="$(ssh_authority_sources)"; then
    SSH_AUTHORITY_SOURCE_LIMITATION='Conditional source scan unavailable; effective authority audit is unaffected.'
    return 0
  fi
  [[ -n "$sources" ]] || return 0
  while IFS= read -r file; do files+=("$file"); done <<< "$sources"
  # Same-file ordering only; do not parse Include/Match grammar.
  if ! SSH_AUTHORITY_NOTICE="$(awk '
    FNR == 1 { conditional=0 }
    tolower($1) == "match" { conditional=1 }
    conditional && (tolower($1) == "authorizedkeyscommand" || tolower($1) == "trustedusercakeys") && tolower($2) != "none" {
      print FILENAME ":" FNR ":" $0
    }
    conditional && (tolower($1) == "hostbasedauthentication" || tolower($1) == "gssapiauthentication") && tolower($2) == "yes" {
      print FILENAME ":" FNR ":" $0
    }
  ' "${files[@]}")"; then
    SSH_AUTHORITY_NOTICE=""
    SSH_AUTHORITY_SOURCE_LIMITATION='Conditional source scan unavailable; effective authority audit is unaffected.'
  fi
  return 0
}

ssh_authority_report() {
  echo 'SSH authority audit:'
  echo '  Managed AuthorizedKeysFile: .ssh/authorized_keys'
  [[ -z "$SSH_AUTHORITY_SOURCE_LIMITATION" ]] || printf '  Diagnostic limitation: %s\n' "$SSH_AUTHORITY_SOURCE_LIMITATION"
  printf '  Tested root contexts: %s\n' "${SSH_AUTHORITY_CONTEXTS[@]}"
  if [[ ${#SSH_AUTHORITY_FINDINGS[@]} -eq 0 ]]; then
    echo '  Additional effective root SSH authorization sources: none detected'
    if [[ -n "$SSH_AUTHORITY_NOTICE" ]]; then
      echo '  Effective tested root contexts: clean'
      echo '  NOTICE: conditional security-sensitive SSH configuration detected'
      printf '%s\n' "$SSH_AUTHORITY_NOTICE"
      echo '  Sensitive directives follow Match in the same source file; Include/Match grammar is not fully parsed.'
      echo '  No additional path is active in tested root contexts; another source/destination/host context may evaluate differently.'
      echo '  Bootstrap action: no changes made to these mechanisms.'
      echo '  Review manually if this server accepts SSH from other networks/addresses.'
    fi
  else
    echo '  Additional effective root SSH authorization sources: detected (see SECURITY WARNING below)'
  fi
}

ssh_authority_security_report() {
  local i
  [[ ${#SSH_AUTHORITY_FINDINGS[@]} -gt 0 ]] || return 0
  echo '================================================================'
  echo 'SECURITY WARNING: ADDITIONAL ROOT SSH AUTHORITY DETECTED'
  echo '================================================================'
  for i in "${!SSH_AUTHORITY_FINDINGS[@]}"; do
    echo 'Observed in tested root contexts:'
    printf '%s\n' "${SSH_AUTHORITY_FINDING_CONTEXTS[$i]}"
    printf '%s\n\n' "${SSH_AUTHORITY_FINDINGS[$i]}"
  done
  echo 'Bootstrap did NOT disable or modify these mechanisms.'
  echo 'Review them before treating root SSH access as exclusive to the managed Proms authorized_keys.'
  echo '================================================================'
}

check_systemd_manager() {
  local version
  if ! version="$(systemctl --system show --property=Version --value)" || [[ -z "$version" ]]; then
    die "systemd manager is unavailable after package operations; cannot safely continue configuration"
  fi
}

ensure_sshd_runtime_dir() {
  local directory=/run/sshd config=/usr/lib/tmpfiles.d/openssh-server.conf
  [[ ! -L "$directory" && ( ! -e "$directory" || -d "$directory" ) ]] ||
    die "Unsafe OpenSSH runtime path: $directory must be a real directory, not a symlink or file"
  if [[ -f "$config" ]]; then
    systemd-tmpfiles --create --prefix="$directory" "$config" ||
      die "Could not prepare OpenSSH runtime directory through systemd-tmpfiles"
  fi
  # Both LTS ssh.service units specify RuntimeDirectory=sshd, mode 0755.
  # Their tmpfiles config may be absent or only exclude /tmp/sshauth.*.
  [[ ! -L "$directory" && ( ! -e "$directory" || -d "$directory" ) ]] ||
    die "Unsafe OpenSSH runtime path after tmpfiles: $directory"
  if [[ ! -d "$directory" || "$(stat -c '%u:%g:%a' -- "$directory")" != 0:0:755 ]]; then
    install -d -o root -g root -m 0755 -- "$directory" ||
      die "Could not restore OpenSSH runtime directory ownership/permissions"
  fi
  [[ ! -L "$directory" && -d "$directory" && "$(stat -c '%u:%g:%a' -- "$directory")" == 0:0:755 ]] ||
    die "OpenSSH runtime directory verification failed: expected root:root mode 0755"
}

apply_ssh_runtime_config() {
  # Authentication-only changes: preserve the existing listener architecture.
  # Port/ListenAddress changes would need separate socket/generator handling.
  if systemctl is-active --quiet ssh.socket; then
    if systemctl is-active --quiet ssh.service; then
      systemctl reload ssh.service || return 1
      systemctl is-active --quiet ssh.service || return 1
    fi
    detect_ssh_ports || return 1
    systemctl is-active --quiet ssh.socket || return 1
  elif systemctl is-active --quiet ssh.service; then
    systemctl reload ssh.service || return 1
    systemctl is-active --quiet ssh.service || return 1
    detect_ssh_ports || return 1
    systemctl is-active --quiet ssh.service || return 1
  else
    printf '%s\n' 'No active OpenSSH listener unit (ssh.socket/ssh.service); refusing to change SSH activation mode automatically' >&2
    return 1
  fi
}

configure_ssh() {
  log "Validate and apply key-only SSH authentication"
  local config=/etc/ssh/sshd_config dropin=/etc/ssh/sshd_config.d/00-proms-hardening.conf effective
  local remote _rport localaddr localport
  ensure_sshd_runtime_dir
  sshd -t || die "Existing SSH configuration is invalid"
  local -a contexts=()
  if [[ -n "${SSH_CONNECTION:-}" ]]; then
    contexts=("$SSH_CONNECTION")
  else
    detect_ssh_ports || die "Cannot safely determine SSH context before validating Match rules"
    contexts=("${SSH_CONTEXTS[@]}")
  fi
  # Recheck after package operations, which can take a long time.
  check_root_authorized_keys
  install -d -m 755 /etc/ssh/sshd_config.d
  begin_transaction ssh "$config" "$dropin"
  # Explicit first include avoids earlier cloud-init/drop-in scalar values.
  # Remove only our exact include; the distribution wildcard remains intact.
  {
    echo "Include $dropin"
    sed '\|^[[:space:]]*Include[[:space:]]\+/etc/ssh/sshd_config.d/00-proms-hardening.conf[[:space:]]*$|d' "$STATE_DIR/tx-0"
  } > "$config"
  cat > "$dropin" <<'EOF'
# Managed by vps-bootstrap-ubuntu24.sh
PubkeyAuthentication yes
AuthorizedKeysFile .ssh/authorized_keys
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitEmptyPasswords no
PermitRootLogin prohibit-password
X11Forwarding no
EOF
  chmod 644 "$dropin"
  sshd -t || die "New SSH config invalid; restoring original files"
  effective="$(sshd -T)"
  ssh_policy_ok "$effective" || die "Base SSH policy conflicts with key-only login; restoring original files"
  ssh_authority_audit_context "$effective" base
  effective="$(sshd -T -C user=root,host=localhost,addr=127.0.0.1)"
  ssh_policy_ok "$effective" || die "Root SSH policy conflicts with key-only login; restoring original files"
  ssh_authority_audit_context "$effective" user=root,host=localhost,addr=127.0.0.1
  local context
  # Exact session when known; otherwise every established SSH candidate from
  # the conservative listener fallback, so sudo cannot bypass Match validation.
  for context in "${contexts[@]}"; do
    read -r remote _rport localaddr localport <<< "$context"
    effective="$(sshd -T -C "user=root,host=$remote,addr=$remote,laddr=$localaddr,lport=$localport")"
    ssh_policy_ok "$effective" || die "SSH Match rules conflict for current/candidate client; restoring original files"
    ssh_authority_audit_context "$effective" "user=root,host=$remote,addr=$remote,laddr=$localaddr,lport=$localport"
  done
  if grep -Eq '^(allowusers|denyusers|allowgroups|denygroups) ' <<< "$effective"; then
    warn "SSH access lists are present; they are preserved and still apply"
  fi
  apply_ssh_runtime_config || die "SSH runtime validation/reload failed; restoring original files"
  commit_transaction
  ssh_authority_match_notice
  pass_check "SSH syntax, effective root key-only policy and active listener verified"
  summary_set policy ok "root key-only authentication active"
  warn "A local key check cannot prove remote login. Test a second session with both SSH ID and YubiKey before closing this one; other Match contexts may differ"
}

configure_resolved() {
  [[ "$CONFIGURE_DNS" -eq 1 ]] || { warn "DNS changes skipped"; summary_set dns warn "skipped by --skip-dns"; return 0; }
  log "Configure global DNS-over-TLS with rollback on resolution failure"
  # The old one-shot erased link domains and was undone by DHCP renewal.
  # Do not erase VPN/private DNS routes or restart the network manager.
  if [[ -f /etc/systemd/system/disable-link-dns.service ]] &&
     grep -q 'ExecStart=/usr/local/sbin/disable-link-dns.sh auto' /etc/systemd/system/disable-link-dns.service; then
    systemctl disable --now disable-link-dns.service
    warn "Legacy one-shot DNS eraser disabled. Previously erased link DNS returns on lease renewal or reboot"
  fi
  install -d -m 755 /etc/systemd/resolved.conf.d
  begin_transaction systemd-resolved /etc/systemd/resolved.conf.d/90-proms-dot.conf /etc/resolv.conf
  cat > /etc/systemd/resolved.conf.d/90-proms-dot.conf <<'EOF'
# Managed by vps-bootstrap-ubuntu24.sh
[Resolve]
DNS=
DNS=1.1.1.1#one.one.one.one 1.0.0.1#one.one.one.one 8.8.8.8#dns.google 8.8.4.4#dns.google
FallbackDNS=
Domains=
Domains=~.
DNSOverTLS=yes
DNSSEC=no
LLMNR=no
MulticastDNS=no
Cache=yes
DNSStubListener=yes
EOF
  ln -sfn /run/systemd/resolve/stub-resolv.conf /etc/resolv.conf
  systemctl enable --now systemd-resolved
  systemctl restart systemd-resolved
  resolvectl flush-caches
  if timeout 30 resolvectl query --cache=no ubuntu.com >/dev/null 2>&1 &&
     timeout 30 resolvectl query --cache=no cloudflare.com >/dev/null 2>&1 &&
     timeout 30 getent ahosts ubuntu.com >/dev/null; then
    commit_transaction
    pass_check "Uncached resolver and system DNS tests succeeded"
    summary_set dns ok "DoT configured; DNS resolution verified"
    warn "Global DoT does not override more-specific link/VPN DNS routes; inspect resolvectl status. A link with ~. can also handle public queries"
  else
    rollback_transaction
    fail_check "DNS tests failed; previous resolver files restored (DoT may be blocked)"
    summary_set dns fail "DNS tests failed"
  fi
}

configure_sysctl() {
  local file=/etc/sysctl.d/99-proms-network.conf key current value line tmp detail='' state=info
  local -a settings=()
  if [[ -L "$file" || -e "$file" && ! -f "$file" ]] ||
     { [[ -f "$file" ]] && ! awk '
        NR==1 && $0!="# Managed by vps-bootstrap-ubuntu24.sh" {exit 1}
        /^(#|$|net\.core\.[rw]mem_max=16777216$|net\.ipv4\.tcp_fastopen=3$|net\.core\.default_qdisc=fq$|net\.ipv4\.tcp_congestion_control=bbr$)/ {next}
        {exit 1}' "$file"; }; then
    warn "Custom network file preserved; review $file"
    summary_set network warn "custom network file preserved"
    return 0
  fi
  local policies
  if ! policies=$(python3 - "$file" <<'PY'
from pathlib import Path
import fnmatch, sys
for option in Path('/proc/cmdline').read_text().split():
    if option.startswith('sysctl.'):
        print(option[7:].split('=',1)[0].replace('/','.'))
for directory in ('/etc/sysctl.d','/run/sysctl.d','/usr/local/lib/sysctl.d','/usr/lib/sysctl.d','/lib/sysctl.d','/etc'):
    for path in Path(directory).glob('sysctl.conf' if directory == '/etc' else '*.conf'):
        if str(path) == sys.argv[1] or not path.is_file():
            continue
        for line in path.read_text().splitlines():
            pattern = line.split('=',1)[0].strip().lstrip('-').replace('/','.')
            for key in ('net.core.rmem_max','net.core.wmem_max','net.ipv4.tcp_congestion_control'):
                if fnmatch.fnmatchcase(key,pattern):
                    print(key)
PY
  ); then
    warn "Cannot inspect network policies; sysctl unchanged"
    summary_set network warn "network policies unknown"
    return 0
  fi
  for key in net.core.rmem_max net.core.wmem_max net.ipv4.tcp_congestion_control; do
    if grep -Fxq "$key" <<< "$policies"; then
      detail+=" ${key##*.} external"
    elif ! current=$(sysctl -n "$key"); then
      detail+=" ${key##*.} unknown"
      state=warn
    elif [[ "$key" == net.core.* ]]; then
      if [[ "$current" =~ ^[0-9]+$ ]] && (( current <= 16777216 )); then
        settings+=("$key=16777216")
      else
        detail+=" ${key##*.} preserved"
      fi
    elif [[ "$current" == cubic ]] || { [[ "$current" == bbr ]] && grep -Fxqs "$key=bbr" "$file"; }; then
      modprobe tcp_bbr 2>/dev/null || true
      if sysctl -n net.ipv4.tcp_available_congestion_control | grep -qw bbr; then
        settings+=("$key=bbr")
      else
        warn "BBR is not available in this kernel; BBR tuning skipped"
        detail+=" BBR unavailable"
        state=warn
      fi
    else
      detail+=" congestion preserved"
    fi
  done
  backup_file "$file"
  tmp=$(mktemp /etc/sysctl.d/.network.XXXXXX)
  printf '%s\n' '# Managed by vps-bootstrap-ubuntu24.sh' "${settings[@]}" > "$tmp"
  chmod 644 "$tmp"
  mv -Tf "$tmp" "$file"
  for line in "${settings[@]}"; do
    key=${line%=*}
    value=${line#*=}
    if sysctl -q -w "$line" && [[ $(sysctl -n "$key") == "$value" ]]; then
      detail+=" ${key##*.}=$value"
    else
      fail_check "Cannot apply $key"
      detail+=" ${key##*.} failed"
      state=fail
    fi
  done
  summary_set network "$state" "${detail# } | TFO/qdisc runtime unchanged"
}

ensure_apt_units() {
  local unit missing=0
  for unit in apt-daily.timer apt-daily-upgrade.timer apt-daily.service apt-daily-upgrade.service; do
    if [[ ! -s "/usr/lib/systemd/system/$unit" && ! -s "/lib/systemd/system/$unit" ]]; then
      missing=1
    fi
  done
  if (( missing )); then
    log "Restore missing vendor units from the apt package"
    apt_run -o Dpkg::Options::="--force-confold" \
      --no-remove --reinstall -y install apt || return 1
    if ! apt_clean_cache; then
      fail_check "APT cache cleanup failed after restoring vendor units"
      summary_set apt_cache fail "cleanup failed after restoring vendor units"
    fi
  fi
  for unit in apt-daily.timer apt-daily-upgrade.timer apt-daily.service apt-daily-upgrade.service; do
    [[ -s "/usr/lib/systemd/system/$unit" || -s "/lib/systemd/system/$unit" ]] || return 1
  done
}

remember_apt_units() {
  local unit
  for unit in apt-daily.timer apt-daily-upgrade.timer apt-daily.service apt-daily-upgrade.service unattended-upgrades.service; do
    APT_UNIT_ENABLED[$unit]="$(systemctl is-enabled "$unit" 2>/dev/null || true)"
    APT_UNIT_ACTIVE[$unit]="$(systemctl is-active "$unit" 2>/dev/null || true)"
  done
}

restore_apt_units() {
  local unit state current rc=0
  systemctl daemon-reload || return 1
  for unit in apt-daily.timer apt-daily-upgrade.timer apt-daily.service apt-daily-upgrade.service unattended-upgrades.service; do
    state="${APT_UNIT_ENABLED[$unit]:-}"
    systemctl unmask "$unit" || rc=1
    systemctl unmask --runtime "$unit" || rc=1
    # Never interrupt an APT service that may currently be installing packages.
    # unattended-upgrades.service is the shutdown helper, not an APT worker.
    if [[ "$unit" == *.timer || "$unit" == unattended-upgrades.service ]]; then
      current="$(systemctl is-active "$unit" 2>/dev/null || true)"
      if [[ "${APT_UNIT_ACTIVE[$unit]:-}" == active ]]; then
        if [[ "$unit" == *.timer ]]; then
          systemctl restart "$unit" || rc=1
        elif [[ "$current" != active ]]; then
          systemctl start "$unit" || rc=1
        fi
      elif [[ "$current" != "${APT_UNIT_ACTIVE[$unit]:-}" ]]; then
        systemctl stop "$unit" || rc=1
      fi
    fi
    case "$state" in
      enabled) systemctl enable "$unit" || rc=1 ;;
      enabled-runtime)
        systemctl disable "$unit" || rc=1
        systemctl enable --runtime "$unit" || rc=1
        ;;
      disabled|masked|masked-runtime) systemctl disable "$unit" || rc=1 ;;
    esac
    case "$state" in
      masked) systemctl mask "$unit" || rc=1 ;;
      masked-runtime) systemctl mask --runtime "$unit" || rc=1 ;;
    esac
    # A concurrent APT operation must be preserved, but is not an exact rollback.
    [[ "$(systemctl is-enabled "$unit" 2>/dev/null || true)" == "$state" ]] || rc=1
    [[ "$(systemctl is-active "$unit" 2>/dev/null || true)" == "${APT_UNIT_ACTIVE[$unit]:-}" ]] || rc=1
  done
  return "$rc"
}

verify_apt_timer() {
  local unit="$1" time="$2" calendar next actual
  [[ "$(systemctl show "$unit" -p LoadState --value)" == loaded ]] || return 1
  [[ "$(systemctl is-enabled "$unit")" == enabled ]] || return 1
  systemctl is-active --quiet "$unit" || return 1
  [[ "$(systemctl show "$unit" -p RandomizedDelayUSec --value)" == 0 ]] || return 1
  [[ "$(systemctl show "$unit" -p Persistent --value)" == yes ]] || return 1
  [[ "$(systemctl show "$unit" -p AccuracyUSec --value)" == 1s ]] || return 1
  # Check what PID 1 loaded, not just the contents of our drop-in.
  calendar="$(systemctl show "$unit" -p TimersCalendar --value)" || return 1
  python3 - "$calendar" "$time" "/etc/systemd/system/$unit.d/90-proms-schedule.conf" <<'PY' || return 1
import pathlib, re, sys
clock = '*-*-* ' + sys.argv[2] + ':00'
expected = clock + ' Europe/Moscow'
# systemd 255 may omit the timezone in its normalized runtime representation.
# Require the exact managed calendar (including reset) as independent evidence.
section, managed = '', []
for line in pathlib.Path(sys.argv[3]).read_text().splitlines():
    line = line.strip()
    if line.startswith('[') and line.endswith(']'):
        section = line
    elif section == '[Timer]' and line.startswith('OnCalendar='):
        managed.append(line.split('=', 1)[1].strip())
assert managed == ['', expected], managed
values = re.findall(r'OnCalendar=(.*?)\s*;', sys.argv[1])
assert values in ([expected], [clock]), values
PY
  [[ -z "$(systemctl show "$unit" -p TimersMonotonic --value)" ]] || return 1
  next="$(systemctl show "$unit" -p NextElapseUSecRealtime --value)" || return 1
  if [[ -n "$next" && "$next" != n/a ]]; then
    actual="$(TZ=Europe/Moscow date -d "$next" +%H:%M:%S)" || return 1
    [[ "$actual" == "$time:00" ]] || return 1
  elif systemctl is-active --quiet "${unit%.timer}.service"; then
    # Persistent catch-up can already be running; the timer waits for the service.
    systemd-analyze calendar "*-*-* $time:00 Europe/Moscow" >/dev/null || return 1
    warn "$unit is waiting for its running APT service; verified calendar, next elapse not yet published"
  else
    return 1
  fi
}

configure_apt_timers() {
  local unit time
  for unit in apt-daily.timer apt-daily-upgrade.timer; do
    time=02:40
    [[ "$unit" != apt-daily-upgrade.timer ]] || time=02:50
    cat > "/etc/systemd/system/$unit.d/90-proms-schedule.conf" <<EOF || return 1
# Managed by vps-bootstrap-ubuntu24.sh
[Timer]
OnCalendar=
OnCalendar=*-*-* $time:00 Europe/Moscow
RandomizedDelaySec=0
AccuracySec=1s
Persistent=true
EOF
  done
  systemctl daemon-reload || return 1
  local -a units=(apt-daily.timer apt-daily-upgrade.timer apt-daily.service apt-daily-upgrade.service)
  systemctl unmask "${units[@]}" || return 1
  systemctl unmask --runtime "${units[@]}" || return 1
  systemctl daemon-reload || return 1
  for unit in "${units[@]}"; do
    [[ "$(systemctl show "$unit" -p LoadState --value)" == loaded ]] || return 1
  done
  systemctl enable --now apt-daily.timer apt-daily-upgrade.timer || return 1
  # enable --now does not reschedule an already active timer.
  systemctl restart apt-daily.timer apt-daily-upgrade.timer || return 1
  verify_apt_timer apt-daily.timer 02:40 || return 1
  verify_apt_timer apt-daily-upgrade.timer 02:50 || return 1
}

configure_unattended_upgrades() {
  if external_updates; then
    audit_external_updates
    return 0
  fi
  log "Configure unattended upgrades with automatic reboot at ${AUTO_REBOOT_TIME} ${TIMEZONE}"

  if ! ensure_apt_units; then
    fail_check "APT vendor units missing and could not be restored from apt; automatic updates are not ready"
    summary_set updates fail "APT vendor units missing and could not be restored from apt"
    return 0
  fi
  install -d -m 755 /etc/systemd/system/apt-daily.timer.d /etc/systemd/system/apt-daily-upgrade.timer.d
  remember_apt_units
  begin_transaction apt-timers /etc/apt/apt.conf.d/20auto-upgrades /etc/apt/apt.conf.d/90-proms-unattended-upgrades \
    /etc/systemd/system/apt-daily.timer.d/90-proms-schedule.conf \
    /etc/systemd/system/apt-daily-upgrade.timer.d/90-proms-schedule.conf
  cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Enable "1";
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
EOF

  cat > /etc/apt/apt.conf.d/90-proms-unattended-upgrades <<EOF
// Managed by vps-bootstrap-ubuntu24.sh
Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";
Unattended-Upgrade::Remove-New-Unused-Dependencies "true";
Unattended-Upgrade::Remove-Unused-Dependencies "false";
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Automatic-Reboot-WithUsers "true";
Unattended-Upgrade::Automatic-Reboot-Time "${AUTO_REBOOT_TIME}";
EOF

  # Add stable updates and security origins without deleting administrator origins.
  cat >> /etc/apt/apt.conf.d/90-proms-unattended-upgrades <<'EOF'
Unattended-Upgrade::Allowed-Origins {
  "${distro_id}:${distro_codename}-security";
  "${distro_id}:${distro_codename}-updates";
  "${distro_id}ESMApps:${distro_codename}-apps-security";
  "${distro_id}ESM:${distro_codename}-infra-security";
};
// Both nginx.org branches may share Release fields. Inspect actual source URLs.
APT::Update::Post-Invoke-Success {
  "test ! -x /usr/local/sbin/vps-tools || /usr/local/sbin/vps-tools --refresh-nginx-policy || true";
};
EOF
  if ! python3 - "$AUTO_REBOOT_TIME" "$VERSION_CODENAME" <<'PY'
import apt_pkg, sys
apt_pkg.init()
c = apt_pkg.config
expected = {
    "APT::Periodic::Enable": "1",
    "APT::Periodic::Update-Package-Lists": "1",
    "APT::Periodic::Unattended-Upgrade": "1",
    "Unattended-Upgrade::Automatic-Reboot": "true",
    "Unattended-Upgrade::Automatic-Reboot-WithUsers": "true",
    "Unattended-Upgrade::Automatic-Reboot-Time": sys.argv[1],
}
bad = [k for k, v in expected.items() if c.find(k).lower() != v]
def expand(value):
    return value.replace("${distro_id}", "Ubuntu").replace("${distro_codename}", sys.argv[2])
required = {"Ubuntu:" + sys.argv[2] + "-security", "Ubuntu:" + sys.argv[2] + "-updates",
            "UbuntuESMApps:" + sys.argv[2] + "-apps-security",
            "UbuntuESM:" + sys.argv[2] + "-infra-security"}
origins = {expand(v) for v in c.value_list("Unattended-Upgrade::Allowed-Origins")}
print("Effective Allowed-Origins for " + sys.argv[2] + ": " + ", ".join(sorted(origins)))
if not any('vps-tools --refresh-nginx-policy' in v for v in c.value_list('APT::Update::Post-Invoke-Success')):
    bad.append('nginx policy hook')
if not required.issubset(origins):
    bad.append("Unattended-Upgrade::Allowed-Origins")
if bad:
    print("Conflicting effective APT options: " + ", ".join(bad), file=sys.stderr)
    sys.exit(1)
PY
  then
    if ! rollback_transaction; then
      TX_RECOVERY_INCOMPLETE=1
      fail_check "APT rollback incomplete; recovery files retained in $STATE_DIR"
    fi
    fail_check "Effective unattended-upgrades settings were overridden; inspect apt-config dump"
    summary_set updates fail "Effective unattended-upgrades settings were overridden"
    return "$TX_RECOVERY_INCOMPLETE"
  fi
  if configure_apt_timers &&
     systemctl unmask unattended-upgrades.service &&
     systemctl unmask --runtime unattended-upgrades.service &&
     systemctl enable --now unattended-upgrades.service &&
     [[ "$(systemctl is-enabled unattended-upgrades.service)" == enabled ]] &&
     systemctl is-active --quiet unattended-upgrades.service &&
     systemctl is-active --quiet apt-daily.timer &&
     systemctl is-active --quiet apt-daily-upgrade.timer; then
    commit_transaction
    pass_check "unattended-upgrades enabled; automatic reboot set to ${AUTO_REBOOT_TIME} ${TIMEZONE}"
    summary_set updates ok "02:40 / 02:50 MSK | reboot ${AUTO_REBOOT_TIME} ${TIMEZONE}"
    pass_check "APT timers: 02:40 and 02:50 Europe/Moscow, no random delay, persistent"
  else
    if rollback_transaction; then
      fail_check "Automatic updates activation/verification failed; previous files and unit states restored"
    else
      TX_RECOVERY_INCOMPLETE=1
      fail_check "Automatic updates activation/verification failed; APT rollback incomplete; recovery files retained in $STATE_DIR"
    fi
    summary_set updates fail "Automatic updates activation/verification failed"
  fi
  # Do not let later transactions overwrite snapshots after incomplete recovery.
  return "$TX_RECOVERY_INCOMPLETE"
}

detect_ssh_ports() {
  local socket="" effective
  ensure_sshd_runtime_dir
  effective="$(sshd -T)" || return 1
  if systemctl is-active --quiet ssh.socket; then
    socket="$(systemctl show ssh.socket -p Listen --value)" || return 1
    [[ -n "$socket" ]] || return 1
  fi
  ss -H -ltnp > "$STATE_DIR/ssh-listeners" || return 1
  ss -H -tnpe > "$STATE_DIR/ssh-connections" || return 1
  python3 - "$effective" "$socket" "${SSH_CONNECTION:-}" "$STATE_DIR" <<'PY' || return 1
import ipaddress, os, pathlib, re, sys
effective, socket, connection, directory = sys.argv[1:]
root = pathlib.Path(directory)
def port(value):
    if not value.isdecimal() or not 1 <= int(value) <= 65535:
        raise ValueError('Invalid TCP port: ' + value)
    return int(value)
def endpoint(value):
    host, p = value.rsplit(':', 1)
    return host.strip('[]').split('%')[0], port(p)
def address(value):
    ip = ipaddress.ip_address(value)
    return getattr(ip, 'ipv4_mapped', None) or ip
configured = {port(p) for p in re.findall(r'^port (\S+)$', effective, re.M)}
if not configured:
    raise ValueError('sshd -T returned no ports')
expected = configured
if socket:
    # Socket activation can override sshd Port. Do not open stale config ports.
    listeners = re.findall(r'(\S+) \(Stream\)', socket)
    if not listeners:
        raise ValueError('Cannot parse active ssh.socket listeners')
    expected = {port(v) if v.isdecimal() else endpoint(v)[1] for v in listeners}
live = set()
for line in (root / 'ssh-listeners').read_text().splitlines():
    fields = line.split()
    if len(fields) >= 6 and ('"sshd' in line or (socket and '"systemd"' in line)):
        live.add(endpoint(fields[3])[1])
if not expected.issubset(live):
    raise ValueError('Configured SSH ports are not confirmed by live TCP listeners')
current = '-'
contexts = []
def context_for(item):
    lh, lp, rh, rp = item
    return f'{rh} {rp} {lh} {lp}'
if connection:
    remote, rp, local, lp = connection.split()  # Reject missing/extra fields.
    rp, lp = port(rp), port(lp)
    remote, local = address(remote), address(local)
    if lp not in expected:
        raise ValueError('Current SSH port disagrees with live SSH listeners')
    matched = False
    for line in (root / 'ssh-connections').read_text().splitlines():
        f = line.split()
        if len(f) < 6 or f[0] != 'ESTAB' or '"sshd' not in line:
            continue
        lh, lport = endpoint(f[3]); rh, rport = endpoint(f[4])
        if (address(lh), lport, address(rh), rport) == (local, lp, remote, rp):
            matched = True
    if not matched:
        raise ValueError('SSH_CONNECTION is not confirmed by an established sshd connection')
    current = str(lp)
    contexts = [connection]
else:
    # sudo often strips SSH_CONNECTION. Tie an established socket to an SSH
    # ancestor by kernel inode or PID, not to an arbitrary user's SSH session.
    pid = os.getppid()
    seen, ancestors, inodes = set(), set(), set()
    remote_context = bool(os.environ.get('SSH_CLIENT') or os.environ.get('SSH_TTY'))
    while pid > 1 and pid not in seen:
        seen.add(pid)
        process = pathlib.Path('/proc', str(pid))
        status = (process / 'status').read_text()
        name = re.search(r'^Name:\s*(.*)$', status, re.M).group(1)
        if name.startswith('sshd'):
            remote_context = True
            ancestors.add(pid)
            try:
                for fd in (process / 'fd').iterdir():
                    try:
                        match = re.fullmatch(r'socket:\[(\d+)\]', os.readlink(fd))
                        if match:
                            inodes.add(match[1])
                    except FileNotFoundError:
                        pass  # A descriptor may close while ss/proc is sampled.
            except PermissionError:
                pass  # The bounded listener fallback below must still validate.
        pid = int(re.search(r'^PPid:\s*(\d+)$', status, re.M).group(1))
    if remote_context:
        matches, established_ports, candidates = set(), set(), set()
        for line in (root / 'ssh-connections').read_text().splitlines():
            f = line.split()
            if len(f) < 6 or f[0] != 'ESTAB' or '"sshd' not in line:
                continue
            lh, lp = endpoint(f[3]); rh, rp = endpoint(f[4])
            established_ports.add(lp)
            candidates.add((lh, lp, rh, rp))
            owners = {int(p) for p in re.findall(r'pid=(\d+)', line)}
            inode = re.search(r'\bino:(\d+)', line)
            if owners & ancestors or (inode and inode[1] in inodes):
                matches.add((lh, lp, rh, rp))
        if len(matches) == 1:
            lp = next(iter(matches))[1]
            if lp not in expected:
                raise ValueError('Ancestor SSH socket disagrees with live listeners')
            current = str(lp)
            contexts = [context_for(next(iter(matches)))]
            print('Current SSH connection recovered from ancestor socket/PID: TCP ' + current, file=sys.stderr)
        elif (ancestors and 1 <= len(expected) <= 8 and expected == configured
              and live == expected and established_ports and established_ports <= expected):
            # No exact tuple: allow every small, unanimously confirmed listener.
            # Also reject legacy sessions on ports that no longer listen.
            current = 'confirmed-listeners'
            contexts = [context_for(item) for item in sorted(candidates)]
            print('Exact sudo SSH tuple unavailable; allowing all confirmed SSH TCP ports: '
                  + ','.join(map(str, sorted(expected))), file=sys.stderr)
        else:
            raise ValueError('Cannot recover current SSH socket or a bounded, consistent listener set')
(root / 'ssh-contexts').write_text(''.join(c + '\n' for c in contexts), newline='\n')
(root / 'ssh-ports').write_text(current + '\n' + ''.join(str(p)+'\n' for p in sorted(expected)), newline='\n')
PY
  local -a result
  mapfile -t result < "$STATE_DIR/ssh-ports"
  mapfile -t SSH_CONTEXTS < "$STATE_DIR/ssh-contexts"
  CURRENT_SSH_PORT="${result[0]}"
  DETECTED_SSH_PORTS=("${result[@]:1}")
  [[ ${#DETECTED_SSH_PORTS[@]} -gt 0 ]]
}

cancel_ufw_guard() {
  [[ -n "$UFW_GUARD" ]] || return 0
  # Stop the timer, not a rollback service which may already be disabling UFW.
  if ! systemctl stop "$UFW_GUARD.timer"; then
    # systemd-run may have failed before creating the transient timer.
    [[ "$(systemctl show "$UFW_GUARD.timer" -p LoadState --value)" == not-found ]] || return 1
  fi
  if systemctl is-active --quiet "$UFW_GUARD.service"; then
    return 1
  fi
  UFW_GUARD=""
}

ufw_ssh_rules_ok() {
  # Read actual rule files before activation, kernel rules afterwards. Require
  # unconditional TCP ACCEPT before any possibly conflicting user rule.
  python3 - "$1" "${2:-ufw}" "${3:-strict}" "${DETECTED_SSH_PORTS[@]}" <<'PY'
import pathlib, shlex, sys
needed = set(sys.argv[4:])
remaining = set(needed)
for line in pathlib.Path(sys.argv[1]).read_text().splitlines():
    if not line.startswith('-A ' + sys.argv[2] + '-user-input '):
        continue
    f = shlex.split(line)
    # Recognise only plain unconditional TCP port accepts; be conservative
    # about subnet/interface rules, REJECT, DROP, LIMIT and custom jumps.
    if len(f) >= 8 and f[2:4] == ['-p', 'tcp']:
        tail = f[4:]
        if tail[:2] == ['-m', 'tcp']:
            tail = tail[2:]
        if len(tail) == 4 and tail[0] == '--dport' and tail[2:] == ['-j', 'ACCEPT']:
            remaining.discard(tail[1])
            if not remaining:
                break
            continue
    # Only the live audit may skip harmless grants. Pre-activation stays strict.
    if sys.argv[3] == 'audit' and f[-2:] == ['-j','ACCEPT']:
        continue
    if remaining:
        raise ValueError('Existing user rule may precede SSH allows; firewall not safe to activate')
if remaining:
    raise ValueError('Missing unconditional SSH accepts: ' + ','.join(sorted(remaining)))
PY
}

verify_ufw() {
  local status
  grep -Eq '^IPV6=yes$' /etc/default/ufw || return 1
  status="$(ufw status verbose)" || return 1
  grep -qx 'Status: active' <<< "$status" || return 1
  if ! grep -q '^Default: deny (incoming), allow (outgoing),' <<< "$status"; then
    [[ ${1:-} == audit ]] || return 1
    UFW_CUSTOM_DEFAULTS=1
  fi
  [[ "$(systemctl is-enabled ufw.service)" == enabled ]] || return 1
  grep -Eq '^ENABLED=yes$' /etc/ufw/ufw.conf || return 1
  iptables-save -t filter > "$STATE_DIR/ufw-live4" || return 1
  ip6tables-save -t filter > "$STATE_DIR/ufw-live6" || return 1
  ufw_ssh_rules_ok "$STATE_DIR/ufw-live4" ufw "${1:-strict}" || return 1
  ufw_ssh_rules_ok "$STATE_DIR/ufw-live6" ufw6 "${1:-strict}" || return 1
  # Verify the default policies in the kernel as well as in UFW's report.
  local file prefix
  for file in "$STATE_DIR/ufw-live4" "$STATE_DIR/ufw-live6"; do
    prefix=ufw
    [[ "$file" != "$STATE_DIR/ufw-live6" ]] || prefix=ufw6
    if ! grep -q '^:INPUT DROP ' "$file" || ! grep -q '^:OUTPUT ACCEPT ' "$file"; then
      [[ ${1:-} == audit ]] || return 1
      UFW_CUSTOM_DEFAULTS=1
    fi
    grep -q "^-A INPUT -j $prefix-before-input$" "$file" || return 1
    grep -q "^-A $prefix-before-input -j $prefix-user-input$" "$file" || return 1
    grep -q "^-A $prefix-before-input -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT$" "$file" || return 1
  done
}

configure_ufw() {
  log "Configure UFW only if it is currently inactive"
  local status port file forwarding UFW_CUSTOM_DEFAULTS=0
  if ! status="$(ufw status)"; then
    fail_check "Cannot determine UFW state; firewall not changed"
    summary_set ufw fail "Cannot determine UFW state"
    return 0
  fi
  if grep -qx 'Status: active' <<< "$status"; then
    # Read-only audit: never rewrite an administrator's active firewall.
    if detect_ssh_ports && verify_ufw audit; then
      if (( UFW_CUSTOM_DEFAULTS )); then
        warn "Active UFW has custom defaults; review incoming/outgoing policies"
        summary_set ufw warn "SSH allows verified; custom defaults preserved"
        return 0
      fi
      pass_check "Existing UFW verified: boot enabled, deny incoming/allow outgoing, IPv4/IPv6 SSH allows; rules unchanged"
      summary_set ufw ok "active; existing rules preserved"
    else
      fail_check "Active UFW does not pass SSH/defaults/IPv4/IPv6/boot checks; manual review required, firewall unchanged"
      summary_set ufw fail "Active UFW does not pass SSH/defaults/IPv4/IPv6/boot checks"
    fi
    return 0
  fi
  if ! grep -qx 'Status: inactive' <<< "$status"; then
    fail_check "Unknown UFW state; firewall not changed"
    summary_set ufw fail "Unknown UFW state"
    return 0
  fi
  # A disabled UFW has no reliable record of who disabled it.
  if [[ -x /usr/local/bin/vpm ]]; then
    warn "UFW inactive on managed system; confirm intent before enabling manually"
    summary_set ufw warn "inactive; VPM detected, owner intent unknown, rules preserved"
    return 0
  fi
  if ! detect_ssh_ports; then
    fail_check "Cannot safely confirm live SSH ports/current session; UFW remains disabled"
    summary_set ufw fail "Cannot safely confirm live SSH ports/current session"
    return 0
  fi
  # Flushing built-in chains would interfere with other firewall owners.
  # Do not silently enable an IPv4-only firewall on a dual-stack VPS.
  if ! grep -Eq '^MANAGE_BUILTINS=no$' /etc/default/ufw ||
     ! grep -Eq '^IPV6=yes$' /etc/default/ufw; then
    fail_check "UFW requires MANAGE_BUILTINS=no and IPV6=yes; existing settings preserved, activation skipped"
    summary_set ufw fail "UFW requires MANAGE_BUILTINS=no and IPV6=yes"
    return 0
  fi
  # An inactive firewall can contain custom pre-user DROP rules or executable
  # hooks. They cannot be proven safe from an SSH allow alone; preserve them.
  for file in before.rules before6.rules after.rules after6.rules; do
    if ! cmp -s "/etc/ufw/$file" "/usr/share/ufw/iptables/$file"; then
      fail_check "Custom/missing UFW $file requires manual review; firewall remains disabled"
      summary_set ufw fail "Custom/missing UFW $file requires manual review"
      return 0
    fi
  done
  if [[ -x /etc/ufw/before.init || -x /etc/ufw/after.init ]]; then
    fail_check "Custom UFW hooks require manual review; firewall remains disabled"
    summary_set ufw fail "Custom UFW hooks require manual review"
    return 0
  fi
  if ! forwarding="$(sysctl -n net.ipv4.ip_forward net.ipv6.conf.all.forwarding)"; then
    fail_check "Cannot check forwarding before UFW activation; firewall remains disabled"
    summary_set ufw fail "Cannot check forwarding before UFW activation"
    return 0
  fi
  # Forwarding may be enabled on a VPS without an intentional routed workload.
  # Preserve routed policy; warn that enabling UFW may disrupt transit traffic.
  if grep -qx 1 <<< "$forwarding" &&
     ! grep -Eq '^DEFAULT_FORWARD_POLICY="?ACCEPT"?$' /etc/default/ufw; then
    warn "Kernel IP forwarding is enabled while UFW routed policy is restrictive; enabling UFW may block forwarded traffic. Review route rules if this VPS routes packets."
  fi
  begin_transaction ufw /etc/default/ufw /etc/ufw/ufw.conf /etc/ufw/user.rules /etc/ufw/user6.rules
  for port in "${DETECTED_SSH_PORTS[@]}"; do
    if ! ufw prepend allow "$port/tcp"; then
      rollback_transaction
      fail_check "Could not add SSH allow rules; UFW remains disabled"
      summary_set ufw fail "Could not add SSH allow rules"
      return 0
    fi
  done
  if ! ufw_ssh_rules_ok /etc/ufw/user.rules || ! ufw_ssh_rules_ok /etc/ufw/user6.rules ufw6; then
    rollback_transaction
    fail_check "SSH allow rules could not be confirmed before UFW activation; original rules restored"
    summary_set ufw fail "SSH allow rules could not be confirmed before UFW activation"
    return 0
  fi
  # Independent rollback survives this shell disconnecting or being killed.
  UFW_GUARD="proms-ufw-rollback-$$"
  if ! systemd-run --quiet --unit="$UFW_GUARD" --on-active=120s --timer-property=AccuracySec=1s \
       /usr/sbin/ufw --force disable || ! systemctl is-active --quiet "$UFW_GUARD.timer"; then
    rollback_transaction
    fail_check "Cannot arm independent UFW rollback; activation skipped"
    summary_set ufw fail "Cannot arm independent UFW rollback"
    return 0
  fi
  # SSH allows were written and verified before either restrictive policy or enable.
  # Leave the routed/forward policy and all other nftables tables untouched.
  if ! ufw default deny incoming || ! ufw default allow outgoing ||
     ! ufw --force enable || ! systemctl enable ufw.service || ! verify_ufw; then
    rollback_transaction
    fail_check "UFW activation/verification failed; firewall disabled and original files restored"
    summary_set ufw fail "UFW activation/verification failed"
    return 0
  fi
  if ! cancel_ufw_guard || ! verify_ufw; then
    rollback_transaction
    fail_check "UFW rollback guard or final verification failed; activation reverted"
    summary_set ufw fail "UFW rollback guard or final verification failed"
    return 0
  fi
  commit_transaction
  pass_check "UFW active and enabled at boot; incoming deny, outgoing allow; SSH TCP ports: ${DETECTED_SSH_PORTS[*]} (current: $CURRENT_SSH_PORT)"
  summary_set ufw ok "active; SSH access allowed"
}

configure_fail2ban() {
  log "Configure fail2ban for SSH"

  if [[ "$SSH_PORT" == auto ]]; then
    ensure_sshd_runtime_dir
    detect_ssh_ports || die "Cannot verify SSH listeners for Fail2ban"
    SSH_PORT=$(IFS=,; echo "${DETECTED_SSH_PORTS[*]}")
  fi
  validate_inputs
  install -d -m 755 /etc/fail2ban/jail.d
  begin_transaction fail2ban /etc/fail2ban/fail2ban.local /etc/fail2ban/jail.d/sshd.local

  cat > /etc/fail2ban/fail2ban.local <<'EOF'
[Definition]
logtarget = /var/log/fail2ban.log
dbpurgeage = 200d
EOF

  touch /var/log/fail2ban.log
  chmod 640 /var/log/fail2ban.log || true

  cat > /etc/fail2ban/jail.d/sshd.local <<EOF
[sshd]
enabled = true
port = ${SSH_PORT}
filter = sshd[mode=normal]
ignoreip = ${IGNORE_IPS}
bantime = 4w
findtime = 120m
maxretry = 3
banaction = nftables[type=multiport]
backend = systemd
usedns = no


[recidive]
enabled = false
EOF

  if fail2ban-server -t; then
    pass_check "fail2ban config validation succeeded"
  else
    rollback_transaction
    fail_check "fail2ban config validation failed; previous files restored"
    summary_set fail2ban fail "fail2ban config validation failed"
    return 0
  fi

  systemctl enable --now fail2ban
  if ! fail2ban-client reload; then
    rollback_transaction
    fail_check "fail2ban reload failed; previous files restored"
    summary_set fail2ban fail "fail2ban reload failed"
    return 0
  fi

  # A legacy jail may survive reload; stop only that jail, preserving all others.
  if fail2ban-client status recidive >/dev/null 2>&1; then
    if ! fail2ban-client stop recidive; then
      rollback_transaction
      fail_check "Could not stop legacy recidive jail; previous files restored"
      summary_set fail2ban fail "Could not stop legacy recidive jail"
      return 0
    fi
  fi
  if fail2ban-client status sshd >/dev/null 2>&1 && ! fail2ban-client status recidive >/dev/null 2>&1; then
    commit_transaction
    pass_check "fail2ban sshd jail is active; recidive is disabled"
    summary_set fail2ban ok "sshd active; recidive disabled"
  else
    rollback_transaction
    fail_check "fail2ban sshd inactive or recidive still active; previous files restored"
    summary_set fail2ban fail "fail2ban sshd inactive or recidive still active"
  fi
}

configure_journald() {
  local dropin=/etc/systemd/journald.conf.d/90-proms-limits.conf
  local settings config policy limits storage owned=0
  settings='# Managed by vps-bootstrap-ubuntu24.sh
[Journal]
SystemMaxUse=128M
SystemKeepFree=1G'

  if [[ ! -L "${dropin%/*}" && ! -L "$dropin" && -f "$dropin" ]] &&
     cmp -s -- "$dropin" <(printf '%s\n' "$settings"); then
    owned=1
  elif [[ -L "${dropin%/*}" || -L "$dropin" || -e "$dropin" ]]; then
    summary_set journald info "existing drop-in preserved"
    return 0
  fi

  # Follow systemd's file precedence. Check assignments in [Journal] only.
  if ! config=$(systemd-analyze cat-config systemd/journald.conf) ||
     ! policy=$(awk -v dropin="$dropin" '
    BEGIN { storage = "auto"; limits = 0 }
    /^# \/.*\/journald\.conf(\.d\/[^/]+\.conf)?$/ {
      file = substr($0, 3)
      if (file != dropin && file ~ /\/journald\.conf\.d\/90-proms-limits\.conf$/) limits = 1
      section = ""; line = ""; next
    }
    file == dropin || /^[[:space:]]*[#;]/ { next }
    /\\$/ { line = line substr($0, 1, length($0)-1) " "; next }
    { $0 = line $0; line = ""; sub(/^[[:space:]]+/, ""); sub(/[[:space:]]+$/, "") }
    /^\[/ { section = $0; next }
    section == "[Journal]" && /^System(MaxUse|KeepFree|MaxFileSize|MaxFiles)[[:space:]]*=/ { limits = 1 }
    section == "[Journal]" && /^Storage[[:space:]]*=/ {
      sub(/^Storage[[:space:]]*=[[:space:]]*/, "")
      if ($0 ~ /^(auto|persistent|volatile|none)$/) storage = $0
    }
    END { print limits, storage }
  ' <<< "$config"); then
    fail_check "Cannot inspect journald configuration"
    summary_set journald fail "configuration could not be inspected"
    return 0
  fi
  read -r limits storage <<< "$policy"

  if (( limits )); then
    if (( owned )); then
      begin_transaction systemd-journald "$dropin"
      rm -- "$dropin"
      systemctl restart systemd-journald
      commit_transaction
    fi
    summary_set journald info "existing limits preserved"
  elif [[ "$storage" == volatile || "$storage" == none ]]; then
    summary_set journald info "persistent storage disabled"
  else
    if (( ! owned )); then
      install -d -m 755 -- "${dropin%/*}"
      begin_transaction systemd-journald "$dropin"
      printf '%s\n' "$settings" > "$dropin"
      systemctl restart systemd-journald
      commit_transaction
    fi
    if systemctl is-active --quiet systemd-journald; then
      summary_set journald ok "limit 128 MiB"
    else
      fail_check "systemd-journald is not active"
      summary_set journald fail "service is not active"
    fi
  fi
}

# Presentation only: never used to decide validation, rollback or exit status.
summary_set() {
  local key="$1" state="$2" detail="${3:-}"
  # Keep a recorded failure/warning when a subsystem later reports partial success.
  if [[ "${SUMMARY_STATE[$key]:-}" == fail ||
        ( "${SUMMARY_STATE[$key]:-}" == warn && "$state" == ok ) ]]; then
    return 0
  fi
  SUMMARY_STATE[$key]="$state"
  SUMMARY_DETAIL[$key]="$detail"
  return 0
}

final_summary() {
  local key label state detail token color reset='' green='' yellow='' red='' cyan='' result
  local elapsed=$((SECONDS - BOOTSTRAP_STARTED_AT))
  # All output is best-effort; presentation must not interrupt the existing result.
  {
    if [[ -t 1 && -z "${NO_COLOR+x}" && "${TERM:-}" != dumb ]]; then
      reset=$'\033[0m'; green=$'\033[32m'; yellow=$'\033[33m'
      red=$'\033[31m'; cyan=$'\033[36m'
    fi
    printf '\n============================================================\n VPS BOOTSTRAP SUMMARY\n============================================================\n\n'
    while read -r key label; do
      if [[ -t 1 ]]; then
        case "$key" in
          os) printf '\n  СИСТЕМА\n'; label='Ubuntu' ;;
          upgrade) label='Обновление' ;;
          apt_cache) label='Кеш APT' ;;
          keys) printf '\n  БЕЗОПАСНОСТЬ И СЕТЬ\n'; label='Ключи SSH' ;;
          policy) label='Вход SSH' ;;
          authority) label='Источники доступа' ;;
          network) label='Сеть' ;;
          updates) printf '\n  ОБСЛУЖИВАНИЕ\n'; label='Автообновления' ;;
          reboot) label='Запрос системы' ;;
        esac
      fi
      state="${SUMMARY_STATE[$key]:-info}"
      detail="${SUMMARY_DETAIL[$key]:-not recorded}"
      if [[ "$key" == authority ]]; then
        if [[ ${#SSH_AUTHORITY_FINDINGS[@]} -gt 0 ]]; then
          state=warn; detail='additional root SSH authority detected; review SECURITY WARNING above'
        elif [[ -n "${SSH_AUTHORITY_SOURCE_LIMITATION:-}" ]]; then
          state=warn; detail='effective audit completed; source diagnostics limited'
        elif [[ -n "${SSH_AUTHORITY_NOTICE:-}" ]]; then
          state=warn; detail='conditional SSH configuration requires review'
        elif [[ ${#SSH_AUTHORITY_CONTEXTS[@]} -gt 0 ]]; then
          state=ok; detail='no additional root SSH authority detected'
        fi
      fi
      case "$state" in
        ok) token='[✓]'; color="$green" ;;
        warn) token='[!]'; color="$yellow" ;;
        fail) token='[✗]'; color="$red" ;;
        *) token='[i]'; color="$cyan" ;;
      esac
      if [[ -t 1 ]]; then
        case "$detail" in
          'not recorded') detail='Нет результата' ;;
          'existing swap preserved') detail='Сохранён существующий SWAP' ;;
          'skipped by --noswap') detail='Создание пропущено' ;;
          *' GiB active; persistent') detail="${detail%% *} ГиБ, автоподключение включено" ;;
          'upgrade and cleanup completed') detail='Система обновлена' ;;
          cleaned) detail='Очищен' ;;
          *' managed keys validated') detail="Проверено ключей: ${detail%% *}" ;;
          'root key-only authentication active') detail='Пароль отключён, вход по ключу' ;;
          'no additional root SSH authority detected') detail='Дополнительных источников нет' ;;
          'DoT configured; DNS resolution verified') detail='DoT настроен, DNS работает' ;;
          'active; existing rules preserved') detail='Активен, правила сохранены' ;;
          'active; SSH access allowed') detail='Активен, SSH разрешён' ;;
          'sshd active; recidive disabled') detail='Защита SSH включена' ;;
          attached) detail='Подключён' ;;
          'not attached (optional)') detail='Не подключён' ;;
          'skipped by --nopro') detail='Подключение пропущено' ;;
          'limit 128 MiB') detail='Лимит 128 МиБ' ;;
          required) detail='Нужна перезагрузка' ;;
          'not required') detail='Перезагрузка не требуется' ;;
        esac
        local LC_ALL=C.UTF-8
        printf ' %s%s%s %s%*s%s\n' "$color" "$token" "$reset" "$label" "$((24 - ${#label}))" '' "$detail"
      else
        printf ' %s%s%s %-22s %s\n' "$color" "$token" "$reset" "$label" "$detail"
      fi
    done <<'ROWS'
os OS
archives Архив Ubuntu
swap Swap
upgrade System upgrade
apt_cache APT cache
keys SSH keys
policy SSH policy
authority SSH authority
dns DNS
network Network tuning
updates Automatic updates
nginx Nginx
ufw UFW
fail2ban Fail2ban
pro Ubuntu Pro
journald Journald
reboot Reboot
ROWS
    if [[ ${#FAILED_CHECKS[@]} -gt 0 ]]; then
      result=FAILED; color="$red"
    elif [[ ${#WARNINGS[@]} -gt 0 ]]; then
      result='SUCCESS WITH WARNINGS'; color="$yellow"
    else
      result=SUCCESS; color="$green"
    fi
    printf '\n------------------------------------------------------------\n Execution time: '
    if (( elapsed >= 3600 )); then
      printf '%02d:' "$((elapsed / 3600))"
    fi
    printf '%02d:%02d\n' "$((elapsed / 60 % 60))" "$((elapsed % 60))"
    printf ' Failed checks: %s\n Warnings:      %s\n\n RESULT: %s%s%s\n============================================================\n' \
      "${#FAILED_CHECKS[@]}" "${#WARNINGS[@]}" "$color" "$result" "$reset"
  } || :
  return 0
}

final_report() {
  log "Final report"

  echo "System:"
  echo "  Ubuntu version: ${VERSION_ID:-unknown}"
  echo "  Codename: ${VERSION_CODENAME:-unknown}"
  echo "  Hostname: $(hostname -f 2>/dev/null || hostname)"
  echo "  Kernel: $(uname -r)"
  echo "  Time: $(date '+%Y-%m-%d %H:%M:%S %Z %z')"
  timedatectl status --no-pager 2>/dev/null | sed 's/^/  /' || true

  echo
  echo "SSH effective settings:"
  ensure_sshd_runtime_dir
  sshd -T 2>/dev/null | awk '/^(pubkeyauthentication|passwordauthentication|kbdinteractiveauthentication|permitemptypasswords|permitrootlogin|x11forwarding|authenticationmethods|authorizedkeysfile|pubkeyacceptedalgorithms|port) / {print "  " $0}' || true
  echo "  Active authorized keys: $(grep -cE '^(ssh-|ecdsa-|sk-)' /root/.ssh/authorized_keys || true)"
  ssh-keygen -lf /root/.ssh/authorized_keys -E sha256 || true
  echo "SSH configuration snippets (preserved):"
  find /etc/ssh/sshd_config.d -maxdepth 1 -name '*.conf' -printf '  %f\n' | sort
  echo "  Validated SSH key types:"
  printf '    %s\n' "${VALID_KEY_TYPES[@]}" | sort -u
  ssh_authority_report
  echo "SSH listening sockets:"
  ss -H -ltnp 2>/dev/null | awk '/"sshd|"systemd"/ {print "  " $0}' || true
  systemctl show ssh.socket -p ActiveState -p Listen --no-pager 2>/dev/null || true

  echo
  echo "DNS summary:"
  resolvectl dns 2>/dev/null | sed 's/^/  /' || true
  resolvectl domain 2>/dev/null | sed 's/^/  /' || true
  resolvectl status --no-pager 2>/dev/null || true

  echo
  echo "Network sysctl:"
  sysctl net.core.rmem_max net.core.wmem_max net.ipv4.tcp_fastopen net.ipv4.tcp_congestion_control net.core.default_qdisc 2>/dev/null | sed 's/^/  /' || true

  echo
  echo "Update services:"
  systemctl is-enabled unattended-upgrades 2>/dev/null | sed 's/^/  unattended-upgrades enabled: /' || true
  systemctl is-active unattended-upgrades 2>/dev/null | sed 's/^/  unattended-upgrades active: /' || true
  echo "Effective APT settings and origins (templates are expanded by unattended-upgrades):"
  apt-config dump | awk '/^(APT::Periodic::|Unattended-Upgrade::(Allowed-Origins|Origins-Pattern|Automatic-Reboot))/ {print "  " $0}' || true
  systemctl list-timers apt-daily.timer apt-daily-upgrade.timer --all --no-pager || true

  echo
  echo "UFW status and rules:"
  ufw status verbose || true
  ufw show added || true

  echo
  echo "Bootstrap IPv4 connectivity: $BOOTSTRAP_IPV4"
  echo "Provider IPv6 connectivity: $PROVIDER_IPV6"
  echo "Temporary IPv4 fallback: $IPV4_FALLBACK (bootstrap-owned route removed by EXIT cleanup)"
  echo "Ubuntu Pro status:"
  pro status --all | sed 's/^/  /' || true

  echo
  echo "fail2ban status:"
  fail2ban-client status sshd 2>/dev/null | sed 's/^/  /' || true

  echo
  echo "Passed checks:"
  if [[ ${#PASSED_CHECKS[@]} -eq 0 ]]; then
    echo "  - none"
  else
    printf '  - %s\n' "${PASSED_CHECKS[@]}"
  fi

  echo
  echo "Warnings:"
  if [[ ${#WARNINGS[@]} -eq 0 ]]; then
    echo "  - none"
  else
    printf '  - %s\n' "${WARNINGS[@]}"
  fi

  echo
  echo "Failed checks:"
  if [[ ${#FAILED_CHECKS[@]} -eq 0 ]]; then
    echo "  - none"
  else
    printf '  - %s\n' "${FAILED_CHECKS[@]}"
  fi

  echo
  echo "Useful commands:"
  echo "  sshd -T | egrep 'pubkeyauthentication|passwordauthentication|kbdinteractiveauthentication|permitrootlogin'"
  echo "  resolvectl status"
  echo "  resolvectl query ubuntu.com"
  echo "  systemctl status systemd-resolved --no-pager"
  echo "  fail2ban-client status sshd"
  echo "  pro status"
  echo "  systemctl list-timers 'apt*' --all"

  echo
  if [[ -f /run/reboot-required ]]; then
    echo "Reboot required: YES. Run manually now if convenient: sudo reboot"
    summary_set reboot info "required"
  else
    echo "Reboot required: no marker found. No reboot is requested by the package system."
    summary_set reboot info "not required"
  fi

  echo
  ssh_authority_security_report
  echo "Important: do not close this SSH session until you verify a new SSH login with your key."

  if [[ -t 1 ]]; then
    printf '\n  ИТОГИ УСТАНОВКИ\n  Управление SWAP     sudo vps-tools --swap\n'
    if (( RUN_REBOOT )); then printf '  Перезагрузка через 30 секунд только при успешном завершении.\n'; fi
  fi
  final_summary

  if [[ ${#FAILED_CHECKS[@]} -gt 0 ]]; then
    return 1
  fi
}

main() {
  if [[ ${1:-} == --refresh-nginx-policy ]]; then
    require_root
    refresh_nginx_policy
    return 0
  fi
  if [[ ${1:-} == --swap ]]; then
    [[ $# == 1 && -t 0 && -t 1 ]] || die "--swap requires an interactive terminal and no other options"
    swap_console
    return 0
  fi
  parse_args "$@"
  if (( $# == 0 )) && [[ -t 0 && -t 1 ]]; then
    select_bootstrap_mode || return 0
  fi
  BOOTSTRAP_STARTED_AT=$SECONDS
  require_root
  validate_inputs
  check_os
  # Read-only wait before the token prompt and before any system change.
  wait_package_manager "the Ubuntu Pro token prompt and bootstrap changes" cloud-init
  read_ubuntu_pro_token
  exec 9>/run/lock/vps-bootstrap-proms.lock
  flock -n 9 || die "Another bootstrap instance is running"
  STATE_DIR="$(mktemp -d /run/vps-bootstrap-proms.XXXXXX)"
  chmod 700 "$STATE_DIR"
  begin_stage "Ubuntu archives"
  # Replace any old APT hook target before the first index refresh.
  install_vps_tools
  configure_ubuntu_archives
  begin_stage "SSH key provisioning"
  provision_proms_ssh_keys
  begin_stage "Legacy backup migration and SSH key check"
  migrate_legacy_backups
  check_root_authorized_keys
  begin_stage "Swap"
  configure_swap
  begin_stage "Initial full upgrade"
  initial_full_upgrade
  begin_stage "Base packages"
  apt_install_base_packages
  begin_stage "Network probe and timezone"
  configure_bootstrap_ipv4_fallback
  set_timezone
  begin_stage "Ubuntu Pro"
  configure_ubuntu_pro
  begin_stage "APT refresh, ESM upgrade and cleanup"
  # Refresh indexes for newly enabled ESM repositories even with --no-upgrade.
  apt_update
  if [[ "$ESM_REPOS_ENABLED" -eq 1 && "$RUN_UPGRADE" -eq 1 ]]; then
    apt_run -o Dpkg::Options::="--force-confdef" \
      -o Dpkg::Options::="--force-confold" \
      upgrade --with-new-pkgs --no-remove -y
  fi
  apt_cleanup
  begin_stage "SSH hardening"
  check_systemd_manager
  configure_ssh
  begin_stage "DNS-over-TLS"
  configure_resolved
  begin_stage "Network sysctl"
  configure_sysctl
  begin_stage "Automatic updates"
  configure_unattended_upgrades
  begin_stage "UFW"
  configure_ufw
  begin_stage "Fail2ban"
  configure_fail2ban
  begin_stage "Journald"
  configure_journald
  refresh_nginx_policy
  if external_updates; then
    summary_set nginx info "external APT policy preserved"
  elif [[ -f /etc/apt/apt.conf.d/91-proms-nginx ]]; then
    summary_set nginx ok "Stable"
  else
    summary_set nginx info "Ожидание репозитория Stable или конфликт веток"
  fi
  begin_stage "Final report"
  # An expected FAILED CHECK is not an unexpected command failure.
  if final_report; then
    BOOTSTRAP_COMPLETED=1
    return 0
  else
    # The report and summary already describe failed checks.
    CURRENT_STAGE=""
    exit 1
  fi
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi

