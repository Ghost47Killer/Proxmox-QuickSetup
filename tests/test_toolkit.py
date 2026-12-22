"""Exercise the default installer with the official toolkit in a temporary tree."""

import hashlib
import pathlib
import subprocess
import tempfile
import unittest
import urllib.request
from unittest.mock import patch

from test_installer import q

URL = (
    "https://download.proxmox.com/debian/pve/dists/trixie/"
    "pve-no-subscription/binary-amd64/proxmox-widget-toolkit_5.2.24_all.deb"
)
SHA256 = "3b87463899be8914a9e536196c18692440542182f3b6c12e9033e56e68768247"


class Toolkit(unittest.TestCase):
    def test_fresh_setup(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            deb = root / "toolkit.deb"
            with urllib.request.urlopen(URL, timeout=30) as response:
                deb.write_bytes(response.read())
            self.assertEqual(hashlib.sha256(deb.read_bytes()).hexdigest(), SHA256)
            subprocess.run(["dpkg-deb", "-x", deb, root], check=True)
            base = root / q.BASE.relative_to("/")
            apt = root / "apt"
            sources = apt / "sources.list.d"
            sources.mkdir(parents=True)
            enterprise = sources / "pve-enterprise.sources"
            enterprise.write_text(
                "Types: deb\nURIs: https://enterprise.proxmox.com/debian/pve\n"
                "Suites: trixie\nComponents: pve-enterprise\n"
            )
            key = root / "key"
            key.touch()
            desired = q.DESIRED.replace(str(q.KEY), str(key))
            with (
                patch.multiple(
                    q,
                    LOCKS=[],
                    BASE=base,
                    APT=apt,
                    STATE=root / "state",
                    KEY=key,
                    DESIRED=desired,
                ),
                patch("sys.argv", ["install.sh", "--install"]),
                patch.object(q, "run") as run,
                patch.object(q, "health") as health,
                patch.object(q, "toolkit_version", return_value="5.2.24"),
                patch.object(q.subprocess, "check_output", return_value=b""),
            ):
                original = {name: (base / name).read_bytes() for name in q.JS}
                q.main()
                self.assertIn("Enabled: no", enterprise.read_text())
                self.assertEqual((sources / "proxmox.sources").read_text(), desired)
                run.assert_any_call("systemctl", "restart", "pveproxy")
                q.main()
                health.assert_called_once()

                # Reproduce dpkg replacing both bundles on a previously configured node.
                def upgrade(*args):
                    for name, data in original.items():
                        (base / name).write_bytes(data)

                inventory = {
                    "proxmox-ve": "9",
                    "pve-manager": "9",
                    "proxmox-widget-toolkit": "5.2.24",
                }
                with patch.multiple(
                    q,
                    DEBKEY=key,
                    packages=upgrade,
                    audit_packages=lambda: None,
                    servers=lambda: [q.DEFAULT],
                    inventory=lambda: inventory,
                    system_version=lambda: "9.3.1",
                ):
                    run.reset_mock()
                    q.prepare_update()
                    self.assertTrue(q.verified_popup())
                    self.assertEqual(
                        sum(
                            c.args == ("systemctl", "restart", "pveproxy")
                            for c in run.call_args_list
                        ),
                        1,
                    )
                    run.reset_mock()
                    with patch.object(q, "packages"):
                        q.prepare_update()
                    self.assertFalse(any("restart" in c.args for c in run.call_args_list))
            for name in ("proxmoxlib.js", "proxmoxlib.min.js"):
                js = base / name
                subprocess.run(["node", "--check", js], check=True)
                text = js.read_text()
                self.assertEqual(text.count(q.MARK), 1)
                self.assertRaises(ValueError, q.patch, text.replace(q.MARK, ""))
                self.assertRaises(
                    ValueError, q.patch, text.replace("checked_command:", "checked_command: ")
                )
                start = text.index("checked_command:")
                method = text[start : text.index("assemble_field_data:", start)]
                subprocess.run(["node", "tests/check_popup.js", method], check=True)
