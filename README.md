# Proxmox QuickSetup

Release candidate 1.0.0-rc.1. For Proxmox VE 9 / Debian Trixie. Run from SSH or local console as root. Download and inspect install.sh before running `bash install.sh`. No packages are installed or upgraded. No reboot or network/storage changes.

Use `bash install.sh --keep-popup` to configure repositories without changing JavaScript. The optional cosmetic patch fails closed on unknown toolkit signatures; actual vendor JavaScript compatibility has not been validated for this candidate. If an older broad patch exists, reinstall the matching toolkit package before attempting the new patch. No subscription entitlement is granted.

Existing compatible signed sources are reused. Mixed or conflicting sources are rejected. Ceph Enterprise sources require explicit `--allow-ceph-disable` after arranging a suitable replacement. APT refresh is strict. pveproxy restarts only when JavaScript changes, and local HTTPS is checked.

## Recovery

Private transaction backups live under `/root/proxmox-quicksetup-backups`. Ordinary failures attempt automatic rollback. After interruption or failed rollback, run `bash install.sh --recover` from the console. External changes to transaction files require manual review; never restore older toolkit JavaScript over a newer package. Five finished backups are retained; pending transactions are never pruned. APT cache contents are refreshed rather than restored byte-for-byte. Do not run concurrently with package upgrades.

## Testing

`bash -n install.sh` and `python3 -m unittest discover -s tests -v`. Tests use temporary files and mocked system operations; live Proxmox validation is required before production release. Verify SHA256SUMS against a trusted release source.

## Download and compatibility

For a public checkout, download both files and check the digest before inspecting the script. For private access use an authenticated GitHub session. For reproducible downloads replace `main` with a reviewed commit SHA. A checksum from the same source only detects accidental corruption.

```bash
base=https://raw.githubusercontent.com/Ghost47Killer/Proxmox-QuickSetup/main
curl -fL "$base/install.sh" -o install.sh &&
curl -fL "$base/SHA256SUMS" -o SHA256SUMS &&
sha256sum -c SHA256SUMS
```

The default mode requires both toolkit variants to match the tested popup structure. The fixtures are synthetic. Earlier observations on PVE 9.3.1 with toolkit 5.2.23 concerned the previous patch. Use `--keep-popup` if the signature check fails. Web sessions may briefly disconnect during a restart. Hard-refresh afterward. Package updates may replace the unofficial patch. No persistent hooks are installed.

Backups cover changed files only. For manual recovery inspect manifest.json, verify the recorded hashes, restore numbered originals with ownership and permissions preserved, and remove a newly created source only if its hash still matches the installed version. Restart pveproxy after restoring JavaScript. Run `apt-get update` after restoring repositories. Restored Enterprise sources may require credentials. Older installations used `/root/proxmox-quicksetup.*` with a full APT tree and toolkit originals. Restore only affected files from those directories.
