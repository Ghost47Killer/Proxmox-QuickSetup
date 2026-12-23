# Configuration and maintenance

Use the [verified installation command](../README.md#run). The two menu choices have different effects on Enterprise entries.

Install stops on active Ceph Enterprise sources unless you pass `--allow-ceph-disable`. Arrange a replacement first if you use Ceph. Pass `--keep-popup` for repository setup alone. These install flags work with or without `--install`. The unofficial patch provides no subscription entitlement. A proxy restart may disconnect web sessions briefly. QuickSetup now runs interactive non-SSH operations as a transient systemd service. It prints a root-only progress log under `/run/proxmox-quicksetup-job-*/run.log`; reconnect and read the printed path if the Proxmox browser console disconnects. Configuration verification is reported before restart; the transaction is marked complete only after the HTTPS health check passes. SSH and noninteractive invocations stay synchronous. On a failed or interrupted operation, follow Recovery below. The temporary task log is retained until reboot. An interrupted browser connection does not cancel an admitted transient task; wait for its log to finish before retrying or recovering. Use a verified root-owned installer file. Hard-refresh your browser afterward.

## Update safeguards

QuickSetup requires the Proxmox archive keyring and Debian's `sqv`. It checks package locks and saves source files before adding missing Trixie base, updates, security or PVE entries. Review conflicting mirrors, duplicates or unsafe trust settings manually. Existing third-party sources remain active and can supply updates. An enabled Enterprise repository requires valid access. An authorization error stops the update.

APT output is streamed during update, simulation, download and installation while retaining the full output for validation and error handling.

Four parallel HTTP requests check signed InRelease metadata. The default is `download.proxmox.com`. If unavailable, the fastest verified regional server wins among `na.cdn.proxmox.com`, `fr.cdn.proxmox.com` and `de.cdn.proxmox.com`. APT uses private source copies for these attempts. The host retains the standard URL even after power loss. Debian and Enterprise URLs stay unchanged. Each eligible server gets at most one attempt. Signature failures stop the operation.

After a strict index refresh, QuickSetup simulates the upgrade, downloads packages, checks the plan again and installs from cache once. It preserves local configuration on conflicts, refuses **all package removals** and never runs autoremove. Review transitions that require removals manually. Avoid concurrent package management. Package scripts may restart services. QuickSetup never requests a reboot or shuts down guests. Check kernel and service restart needs manually when reboot status is unknown.

Only an already verified popup patch is restored after updates. Unknown toolkit methods remain untouched with a warning. QuickSetup restarts pveproxy only for JavaScript changes and checks package state, core services and local HTTPS. The summary counts new and changed installed package versions.

## Recovery

QuickSetup keeps five recent finished transactions under `/root/proxmox-quicksetup-backups` after successful runs. Each manifest records affected paths and hashes. Pending transactions block new operations. Ordinary failures attempt rollback of the active configuration transaction. Repository changes commit after package installation and source validation. Popup repair has its own backup of the current toolkit.

After interruption, ensure APT and dpkg have stopped, then run `bash install.sh --recover` from a verified copy. Inspect `dpkg --audit` and `apt-get check` before retrying. **Recovery cannot undo installed packages.** If files changed externally, a backup failed verification or the toolkit version changed, inspect the manifest and compare originals manually. Never restore an older toolkit over a newer package. Use `--install` to reconfigure after resolving any package issues, accounting for its Enterprise behavior.

## Troubleshooting

For a rejected repository, check the active suite, components and architecture options in both one-line and deb822 entries. Use Trixie on PVE 9. Review test channels separately before running the stable workflow. If signature checks fail, verify the clock, archive keys and network access before retrying. Keep signature verification enabled.

## Publishing

After distribution approval, verify the immutable installer blob against `SHA256SUMS` and replace the README commit and checksum together. Verify the downloaded file before using the command.
