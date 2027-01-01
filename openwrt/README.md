# PassWall2 APK Manager

The standalone script supports OpenWrt 25.12.x, APK 3, BusyBox ash and
firewall4. It is derived from version 4.0.3 of
[xPROMSx/ShadowRocket-Rules/passwall2-apk-repo.sh](https://github.com/xPROMSx/ShadowRocket-Rules/blob/e690dfcaaee2bfc80e4ba1ab4643aba49aa899aa/passwall2-apk-repo.sh)
and retains GPL-3.0-only; see [COPYING](COPYING). The original repository is
read-only.

## Install the local command

Use the [one-time owner command](../README.md#passwall2) over SSH as root.
It checks the downloaded script against the SHA-256 in the command and checks
ash syntax before running `setup`. Use a trusted copy of the instructions.
If curl is unavailable, replace `curl -fsSL --max-time 60` with `wget -T 30`
and `-o` with `-O`. Setup installs only the manager as `/usr/bin/pw2` (0700).
An old copy in `/root/passwall2-apk-repo.sh` is left alone and can become stale.
Use `pw2` for the offline menu. No login restart or shell profile changes
are needed. A separate `/lib/upgrade/keep.d/pw2-manager` rule lists the
executable and the rule itself. Setup checks both paths with `sysupgrade -l`.
It will not replace conflicting files or change `/etc/sysupgrade.conf`.

Keep settings enabled in ASU. After a normal upgrade, run `pw2` and choose 1
if the package is missing. The rule preserves the manager only. It cannot
restore packages, firmware or custom data that were absent from the backup.
Keep the installation command offline for a reset or clean flash.

| Menu | Command | Effect |
| --- | --- | --- |
| 1 | `pw2 install` | Install or repair PassWall2 from signed feeds |
| 2 | `pw2 update` | Update the installed PassWall2 application |
| 3 | `pw2 check` | Inspect local versions and the latest upstream release |
| 4 | `pw2 self-update` | Update only the local manager |
| 5 | | Exit |

`pw2 status` and `pw2 help` work offline. Package changes and replacement
of a different manager build require confirmation. EOF cancels a prompt.
Running without a terminal or arguments installs nothing.

### Manager updates

Option 4 checks the SHA-256 in `openwrt/pw2.sha256` on main over HTTPS.
The checksum and code have the same source. A mismatch stops the update,
but this does not protect against compromise of the repository. A change
must pass the ash syntax check and have a higher numeric `PW2_BUILD`.
The manager stages the replacement on the same filesystem, checks backup
coverage, keeps one previous copy at `/usr/bin/pw2.prev` (0600) and renames
the new file into place. Run `sh /usr/bin/pw2.prev` to use the previous menu
if needed. The previous version is not included by the keep rule. If GitHub
serves inconsistent cached files, wait and try again. Never skip the checksum.
When changing the script, increment `PW2_BUILD`, update the SHA-256 file
and the pin in the owner command, and run the offline suite.

## Checking PassWall2

First run `pw2 check`, inspect the installed version,
actual Xray path and latest release, and then use `update` to review its plan.
Checking queries only GitHub Latest and local state, does not download APKs,
refresh APK indexes, change packages or services, or contact SourceForge. If
GitHub fails the local status is still printed and the result is unknown.
`status` uses no network. An installed version newer than Latest is not downgraded.

## Sources and package plans

`install` uses `openwrt-passwall-build` for the firmware's architecture. Its
key is SHA-256 pinned to
`52802b143489214e13b78f96599a147a638205cc22d9dd6d71229504e38ddc00`;
APK verifies the signed feed and archives. The inherited key pin and live feed
still require owner verification on a router. No `--allow-untrusted` is used
for installation. An existing PassWall2 package is not downgraded or reinstalled.
Missing Geoview, transparent proxy components and, if needed, Xray are restored.
Install includes missing ChinaDNS-NG when available in the signed PassWall feed.
Otherwise it reports the omission. Verify DNS if the old configuration used it.
Neither mode requests translations or removes existing ones. A localization
action in the plan stops the operation. The installed PassWall2 language
packages are compared again after the transaction.
The actual APK dependency plan is checked; localizations, extra proxy cores and
unsafe system changes are rejected. A compatible Xray runtime is preserved even
if its APK record is older.

Upstream requires dnsmasq with nftset for firewall4. The check matches the complete option and rejects `no-nftset`. If the running
variant lacks nftset, installation proposes replacing it with dnsmasq-full,
shows the APK plan and explicitly warns before confirmation. DHCP configuration
and service state are saved and restored, and a previously running dnsmasq must
be running afterwards and answer a local `localhost` query on 127.0.0.1. An
absent, stopped or ambiguous DNS setup is refused for manual review. A custom
setup that does not listen on loopback can fail this check and requires review.
No DNS replacement is attempted by `update`.

`update` uses only the official Openwrt-Passwall/openwrt-passwall2 GitHub Latest
release. It selects the single matching main APK and verifies its size and
SHA-256 `digest` from release metadata and package name and version before extraction or installation. The
local GitHub APK uses `apk add --allow-untrusted`; a GitHub digest is not an
independent developer signature and is not equivalent to the signed feed. The
APK's actual Xray minimum is inspected without executing package code. If the
configured binary is too old or its version cannot be established, update Xray
separately in LuCI first.

APK simulates the downloaded local file. The plan permits only the PassWall2
upgrade and installation of needed non-system libraries (including `dkjson`); it rejects removal,
downgrades, DNS changes, other cores, Geoview or Xray changes and kernel-module
changes. Required libraries must be resolvable through existing repositories
and preloaded into a private APK cache. Each archive must verify with trusted keys
or match a fresh offline extraction from that cache using `apk fetch` and
the signed repository index. A second offline simulation must match the plan. A plan that cannot
be staged safely is refused. Already installed dependencies
need no SourceForge access. No global upgrade or forced dependency override is
used. APK 3 writes an identity hash for a local APK into `world`; after success
the manager normalizes only the PassWall2 identity entry and preserves other
constraints. The next local APK replaces the previous identity constraint.

Xray and Geoview are independently updated by PassWall2, not this manager. Xray
App Update may replace the configured executable without updating `xray-core`
APK metadata, so the two versions can legitimately differ. The check reports
both, along with the configured binary paths and Geoview version when available.
For network reads the script tries direct HTTPS first and falls back only to an
explicit `PROXY=http://...` setting; no proxy address is built in.

## Preservation and verification

Changing operations require root, a supported platform, a lock, a reviewed plan,
free space and explicit confirmation. Archives are staged before stopping the
service. One APK commit is made without retry or automatic package rollback.
The emergency archive includes UCI configuration, user lists and geodata.
Only changed PassWall2 settings, DHCP, firewall, user lists and geodata are
restored. Unrelated UCI files are never unpacked over concurrent edits.
Avoid changing settings while maintenance runs. Edits to managed files after
services stop may be overwritten. Service states are recorded separately.
A failure before APK starts attempts to bring back previously running services.
Once APK starts, a partial transaction requires inspection before further action.
A saved enabled and configured main proxy is restored after ASU removed the
package and init script; a fresh or inactive configuration is not started.
The server service is never enabled solely from saved configuration. Existing
service state is preserved. For an active main service process checks allow up
to 15 seconds; no old logs are treated as new failures.

After local checks, the private pre-operation archive atomically replaces
`/root/passwall2-apk-last.tgz`. It contains sensitive configuration, not
packages or a firmware image. Keep an independent off-router backup before ASU.
A failed transaction keeps the prior successful archive and retains
`/root/passwall2-apk-backup` and the printed temporary evidence path. They can contain private data; do not publish them. Inspect the
actual package, DNS and service state before retrying, and move the backup aside
only after preserving any needed recovery data. Successful local checks cannot
prove LAN DNS, firewall routing or node connectivity. The owner should first
run `check` on a real OpenWrt router, inspect the update plan, and authorize an
actual installation separately.

## Tests

```sh
busybox ash -n openwrt/passwall2-apk-repo.sh
shellcheck -s sh openwrt/passwall2-apk-repo.sh
python3 -m unittest discover -s tests/openwrt -p 'test_*.py'
APK=/path/to/apk-3.0.5 sh tests/openwrt/apk3-local-integration.sh
git diff --check
```

The Python tests use isolated command doubles, not a router or real signatures.
The separate APK 3.0.5 test uses synthetic packages and a disposable unprivileged
database; it covers simulation, missing dependencies, identity pins and successive
local upgrades. Neither test establishes behavior on a real OpenWrt installation.
