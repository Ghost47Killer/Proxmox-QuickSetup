# Proxmox QuickSetup 1.1.0-rc.1

Configure or update a Proxmox VE 9 host running Debian 13 (Trixie, amd64). Run on one node at a time as root from SSH or the local console. Schedule a maintenance window and back up guests and host data before updating. Keep console access available.

## Run

This downloads the reviewed script to a private temporary file, checks its SHA-256 digest and opens the menu. A blank selection exits.

```bash
(set -e; f=$(mktemp); trap 'rm -f "$f"' EXIT; curl -fsSL https://raw.githubusercontent.com/Ghost47Killer/Proxmox-QuickSetup/f7556e445db1b4f72f4c4334519172a505d545cd/install.sh -o "$f"; echo "a5dcd9e94da03909559d4971700ec5b4df78c4589b8e00d784af01b892ced9fd  $f" | sha256sum -c -; bash "$f")
```

Selection starts the operation immediately. For unattended use, save the same verified file as `install.sh` and use an explicit option.

| Menu | Command | Effect |
|---|---|---|
| 1 | `bash install.sh --install` | Disable recognized Enterprise sources, configure the signed PVE no-subscription repository, apply the targeted cosmetic popup patch and refresh indexes. No package upgrade. |
| 2 | `bash install.sh --update` | Preserve Enterprise entries and their enabled states, fill missing standard repositories and run a guarded distribution upgrade within Trixie. |
| 0 | Press Enter | Exit without configuring or updating. |

Install stops on active Ceph Enterprise sources unless you pass `--allow-ceph-disable`. Arrange a replacement first if you use Ceph. Pass `--keep-popup` for repository setup alone. These install flags work with or without `--install`. The unofficial patch provides no subscription entitlement. A proxy restart may disconnect web sessions briefly. Hard-refresh your browser afterward.

## Update safeguards

QuickSetup requires the Proxmox archive keyring and Debian's `sqv`. It checks package locks and saves source files before adding missing Trixie base, updates, security or PVE entries. Review conflicting mirrors, duplicates or unsafe trust settings manually. Existing third-party sources remain active and can supply updates. An enabled Enterprise repository requires valid access. An authorization error stops the update.

Four parallel HTTP requests check signed InRelease metadata. The default is `download.proxmox.com`. If unavailable, the fastest verified regional server wins among `na.cdn.proxmox.com`, `fr.cdn.proxmox.com` and `de.cdn.proxmox.com`. APT uses private source copies for these attempts. The host retains the standard URL even after power loss. Debian and Enterprise URLs stay unchanged. Each eligible server gets at most one attempt. Signature failures stop the operation.

After a strict index refresh, QuickSetup simulates the upgrade, downloads packages, checks the plan again and installs from cache once. It preserves local configuration on conflicts, refuses **all package removals** and never runs autoremove. Review transitions that require removals manually. Avoid concurrent package management. Package scripts may restart services. QuickSetup never requests a reboot or shuts down guests. Check kernel and service restart needs manually when reboot status is unknown.

Only an already verified popup patch is restored after updates. Unknown toolkit methods remain untouched with a warning. QuickSetup restarts pveproxy only for JavaScript changes and checks package state, core services and local HTTPS. The summary counts new and changed installed package versions.

## Recovery

QuickSetup keeps five recent finished transactions under `/root/proxmox-quicksetup-backups` after successful runs. Each manifest records affected paths and hashes. Pending transactions block new operations. Ordinary failures attempt rollback of the active configuration transaction. Repository changes commit after package installation and source validation. Popup repair has its own backup of the current toolkit.

After interruption, ensure APT and dpkg have stopped, then run `bash install.sh --recover` from a verified copy. Inspect `dpkg --audit` and `apt-get check` before retrying. **Recovery cannot undo installed packages.** If files changed externally, a backup failed verification or the toolkit version changed, inspect the manifest and compare originals manually. Never restore an older toolkit over a newer package. Use `--install` to reconfigure after resolving any package issues, accounting for its Enterprise behavior.
