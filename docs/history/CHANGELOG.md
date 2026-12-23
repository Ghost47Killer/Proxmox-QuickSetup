# Changelog

## 1.1.2 (released)

Detach interactive local/browser-console maintenance from pveproxy using a transient systemd service; show a private progress log and report configuration verification before restarting. Final completion still requires the HTTPS health check and durable transaction commit. Stream APT output while retaining complete results for the existing package plan and failure checks. SSH remains synchronous. Published installer pins and checksums were refreshed. The owner confirmed successful Install/Configure completion; live Update-mode acceptance for v1.1.2 remains separate.

## 1.1.1 (candidate)

Validate active Enterprise suites, test channels and amd64 architecture restrictions before source changes.

## 1.1.0

Promoted the release candidate without changing installer or updater behavior. A live update on Proxmox VE 9.3.1 and Debian 13.8 upgraded 56 packages, installed one new kernel package and removed none. QuickSetup verified the popup patch after the widget toolkit moved from 5.2.23 to 5.2.24. All three checked Proxmox services were active and `dpkg --audit` reported no issues.

The default download server handled the update. All regional probes passed. Failover was tested separately in isolation.

## 1.1.0-rc.1

Added the interactive menu, explicit install and update modes, verified regional repository selection, guarded package downloads and upgrades, and conditional restoration of the popup patch. Existing install flags still select installation. No arguments now open the menu.

Local regression checks use temporary source trees, mocked package and service operations, and the SHA-256 verified Proxmox widget toolkit 5.2.24 package. Run `bash -n install.sh`, `sha256sum -c SHA256SUMS` and `python3 -B -m unittest discover -s tests -v` with Python 3.10+, Node.js, dpkg-deb and access to download.proxmox.com.

## 1.0.0-rc.1

Introduced signed repository configuration, transaction recovery and a targeted popup patch for both toolkit bundles. The maintainer confirmed popup removal on PVE 9.3.1 with toolkit 5.2.23. Earlier pre-transaction installations stored APT trees and JavaScript originals in /root/proxmox-quicksetup.* directories.
