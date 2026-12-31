# ubuntu-vps-tools

Personal scripts for setting up my own servers. They are not meant for anyone else.

Do not run them on your server. They replace SSH keys and change SSH, firewall, DNS and system update settings, and they can lock you out of your machine or break its services.

## Memo for the owner

Run the bootstrap on the Ubuntu server:

```bash
curl -fsSL https://raw.githubusercontent.com/xPROMSx/ubuntu-vps-tools/main/vps-bootstrap-ubuntu24.sh -o /tmp/vps-bootstrap-ubuntu24.sh && bash /tmp/vps-bootstrap-ubuntu24.sh
```

On amd64 the installer replaces Ubuntu mirrors with archive.ubuntu.com and security.ubuntu.com before installing prerequisites. It keeps separate vendor sources and verifies indexes with APT. HTTPS requires an existing CA bundle. Without one, signed indexes use HTTP.

After installation run `sudo vps-tools` for the menu or `sudo vps-tools --swap` for swap only.
Resize alternates between /swapfile and /swapfile.vps-tools. Keep 2 GiB free beyond the new file.
Explicit `--reboot` schedules a restart 30 seconds after success even without a package request.
With standalone update policy, daily checks run at 02:40 and 02:50 Moscow time. Required unattended reboot is scheduled for 03:13 local time.
In that mode refreshing APT enables unattended nginx.org Stable updates when only that branch is configured. No repository is installed.

A configured or active swap source suppresses automatic creation. In the swap menu confirm ownership of an existing standard file before replacing or deleting it. A single ordinary active disk partition with a matching fstab entry can coexist with an additional file. Option 7 comments the entry with its swap UUID and restores the original options on request. Disabling keeps the partition and frees no disk space. Check after reboot. If systemd can rediscover a root-disk GPT swap partition, the menu preserves it and still allows an additional file.

Adding a file suppresses automatic GPT swap discovery. For a partition that relies on discovery alone, the menu adds a marked UUID entry alongside the file in one fstab update. Deleting the file restores discovery when the marked entry still matches and systemd confirms activation at boot. Existing administrator entries keep their options. The menu checks memory against the file being removed and keeps the old file until systemd reload and verification succeed. Stop for manual review if device names change, another generator enables swap, or storage or resume settings are ambiguous. Re-enabling alongside a VPM file can block resizing in VPM.

VPM update policies (including disabled installation) keep their timers, origins and reboot choice. Without system policy files the bootstrap uses its own defaults. Existing bootstrap files stay in place for policy restoration. Review conflicting policies with `apt-config dump` and `systemctl list-timers`. Inactive UFW on a VPM installation needs a manual decision because the OS does not record who disabled it. Active rules are audited in place. Package upgrades and reboots may interrupt connections.

Network tuning respects explicit sysctl settings, keeps larger buffers and selects available BBR from stock CUBIC. Upgrading removes old managed TFO and qdisc assignments without resetting live values. Recheck after reboot.

Update SSH keys on the server:

```bash
(
  script=$(mktemp) || exit 1
  trap 'rm -f -- "$script"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  curl -fsSL https://raw.githubusercontent.com/xPROMSx/ubuntu-vps-tools/main/update-sshid -o "$script" &&
    bash -n "$script" && sudo bash "$script"
)
```

Download or update the PassWall2 manager on the OpenWrt router:

```sh
(
  set -eu
  script=$(mktemp /root/.passwall2-apk-repo.XXXXXX)
  trap 'rm -f "$script"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  url=https://raw.githubusercontent.com/xPROMSx/ubuntu-vps-tools/main/openwrt/passwall2-apk-repo.sh
  if ! (unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY all_proxy ALL_PROXY no_proxy NO_PROXY
        wget -T 30 -O "$script" "$url"); then
    [ -n "${PROXY:-}" ] || exit 1
    (export http_proxy="$PROXY" https_proxy="$PROXY" HTTP_PROXY="$PROXY" HTTPS_PROXY="$PROXY"
     unset all_proxy ALL_PROXY no_proxy NO_PROXY
     wget -T 30 -O "$script" "$url")
  fi
  test -s "$script"
  busybox ash -n "$script"
  chmod 0600 "$script"
  mv "$script" /root/passwall2-apk-repo.sh
)
```

Open the PassWall2 menu on the OpenWrt router:

```sh
sh /root/passwall2-apk-repo.sh
```

Check available PassWall2 updates on the OpenWrt router:

```sh
sh /root/passwall2-apk-repo.sh check
```

Update PassWall2 on the OpenWrt router:

```sh
sh /root/passwall2-apk-repo.sh update
```

Install or restore PassWall2 on the OpenWrt router:

```sh
sh /root/passwall2-apk-repo.sh install
```

Show local PassWall2 status on the OpenWrt router:

```sh
sh /root/passwall2-apk-repo.sh status
```

Show PassWall2 help on the OpenWrt router:

```sh
sh /root/passwall2-apk-repo.sh help
```
