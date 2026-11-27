# Proxmox QuickSetup

Standalone configuration for Proxmox VE 9 on Debian Trixie. Disables Enterprise APT sources (including Ceph), enables the signed Proxmox no-subscription repository, and suppresses the cosmetic subscription popup in both widget toolkit JavaScript variants. Does not change subscription status, install packages, upgrade the system, change networking/storage, or reboot.

## Usage

Run as root in the Proxmox console. Download and inspect the script before executing:

```bash
curl -fL https://raw.githubusercontent.com/Ghost47Killer/Proxmox-QuickSetup/main/install.sh -o /root/proxmox-quicksetup.sh
bash /root/proxmox-quicksetup.sh
```

If the repository is private, download via an authenticated GitHub session instead. The script refreshes APT indexes, but does not upgrade packages. After successful configuration and APT refresh, the installer automatically restarts pveproxy and checks that it is active. Run from a local console or SSH because web sessions may briefly disconnect. Hard-refresh the browser or use a private window afterward.

## Compatibility and recovery

The two popup signatures were manually verified on PVE 9.3.1 / proxmox-widget-toolkit 5.2.23 in PortableDevelopment. This standalone installer has not yet been tested on a physical host. It refuses unknown toolkit signatures and conflicting custom no-subscription sources before applying changes. Repeated runs skip already patched variants. Package updates can overwrite the cosmetic patches; rerun after updates if needed. No persistent hooks are installed.

Each run prints a private backup directory under `/root/proxmox-quicksetup.*` containing the APT tree and changed JavaScript originals. To recover, review the relevant backup, restore the original JavaScript files and changed APT source files, and remove the newly created `proxmox.sources` only if it did not exist in that backup. Restart pveproxy and refresh APT indexes afterward. Do not restore old JavaScript over a newer toolkit version; reinstall the matching toolkit package instead. A failed APT refresh does not automatically roll back changes.

No credentials are needed for a public repository. The popup patch is unofficial and does not grant Enterprise repository access or a paid subscription.
