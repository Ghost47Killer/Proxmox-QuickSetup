# Proxmox QuickSetup v1.1.2

Configure or update a Proxmox VE 9 host running Debian 13 (Trixie, amd64). Run on one node at a time as root from SSH or the local console. Schedule a maintenance window and back up guests and host data before updating. Keep console access available.

## Run

This downloads the reviewed script to a private temporary file, checks its SHA-256 digest and opens the menu. A blank selection exits.

```bash
(set -e; f=$(mktemp); trap 'rm -f "$f"' EXIT; curl -fsSL https://raw.githubusercontent.com/Ghost47Killer/Proxmox-QuickSetup/0b5218ce3565bead415cd5e535e202762e72f7f4/install.sh -o "$f"; echo "a85b57867bebede0fd6dc3c3b53eec7428f1c4d5e3457fe3061d6d6b68e04efa  $f" | sha256sum -c -; bash "$f")
```

Selection starts the operation immediately. For unattended use, save the same verified file as `install.sh` and use an explicit option.

| Menu | Command | Effect |
|---|---|---|
| 1 | `bash install.sh --install` | Disable recognized Enterprise sources, configure the signed PVE no-subscription repository, apply the targeted cosmetic popup patch and refresh indexes. No package upgrade. |
| 2 | `bash install.sh --update` | Preserve Enterprise entries and their enabled states, fill missing standard repositories and run a guarded distribution upgrade within Trixie. |
| 0 | Press Enter | Exit without configuring or updating. |

Review [configuration, security checks and recovery](docs/OPERATIONS.md) before changing Ceph sources or retrying an interrupted update. QuickSetup never requests a reboot.

[Release history](docs/history/CHANGELOG.md)
