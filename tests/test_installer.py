import pathlib, tempfile, unittest, types, hashlib
from unittest.mock import patch

q = types.ModuleType("installer")
exec(
    pathlib.Path("install.sh").read_text().split("<<'PY'\n", 1)[1].rsplit("\nPY", 1)[0],
    q.__dict__,
)


class Tests(unittest.TestCase):
    def test_install_rejects_active_conflicts_before_editing(self):
        with tempfile.TemporaryDirectory() as tmp:
            apt = pathlib.Path(tmp)
            parts = apt / "sources.list.d"
            parts.mkdir()
            for name, entry in (
                ("wrong.list", "deb https://enterprise.proxmox.com/debian/pve bookworm pve-enterprise"),
                ("test.list", "deb http://download.proxmox.com/debian/pve trixie pve-test"),
                ("test.sources", q.DESIRED.replace("pve-no-subscription", "pvetest")),
            ):
                path = parts / name
                path.write_text(entry)
                with self.assertRaises(ValueError):
                    q.plan_sources(apt)
                self.assertEqual(path.read_text(), entry)
                path.unlink()

    def test_sources(self):
        with tempfile.TemporaryDirectory() as t:
            apt = pathlib.Path(t)
            d = apt / "sources.list.d"
            d.mkdir()
            p = d / "custom.sources"
            p.write_text(q.DESIRED.replace("Components: pve", "Components:\n pve"))
            self.assertEqual(q.plan_sources(apt), ({}, False))
            p.write_text(
                "Types: deb\nURIs: https://enterprise.proxmox.com.evil.test/debian/pve\nSuites: trixie\nComponents: pve-enterprise\n"
            )
            self.assertNotIn(p, q.plan_sources(apt)[0])
            p.write_text(
                "Types: deb\nURIs: https://enterprise.proxmox.com/debian/ceph\nSuites: trixie\nComponents: enterprise\n"
            )
            changes, ceph = q.plan_sources(apt)
            self.assertTrue(ceph)
            self.assertIn("Enabled: no", changes[p])
            p.write_text(q.DESIRED)
            (d / "other.sources").write_text(q.DESIRED)
            self.assertRaises(ValueError, q.plan_sources, apt)

    def test_unknown_popup(self):
        self.assertRaises(ValueError, q.patch, "unknown")


    def test_rollback(self):
        with tempfile.TemporaryDirectory() as t:
            b = pathlib.Path(t)
            p = b / "target"
            p.write_bytes(b"new")
            (b / "0").write_bytes(b"old")
            h = lambda x: hashlib.sha256(x).hexdigest()
            m = {
                "state": "pending",
                "web": False,
                "files": [
                    {
                        "path": str(p),
                        "backup": "0",
                        "before": h(b"old"),
                        "after": h(b"new"),
                    }
                ],
            }
            with patch.object(q, "refresh"):
                q.rollback(b, m)
            self.assertEqual(p.read_bytes(), b"old")
            self.assertEqual(m["state"], "rolled-back")


class Safety(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = pathlib.Path(tmp.name)
        self.d = self.root / "sources.list.d"
        self.d.mkdir()

    def test_trust_override(self):
        p = self.d / "test.sources"
        p.write_text(q.DESIRED + "Trusted: yes\n")
        self.assertRaises(ValueError, q.plan_sources, self.root)
        p.unlink()
        (self.d / "test.list").write_text(
            f"deb [trusted=yes signed-by={q.KEY}] http://download.proxmox.com/debian/pve trixie pve-no-subscription\n"
        )
        self.assertRaises(ValueError, q.plan_sources, self.root)

    def test_mixed(self):
        (self.d / "test.sources").write_text(
            "URIs: https://enterprise.proxmox.com/debian/pve\n https://example.org/\n"
        )
        self.assertRaises(ValueError, q.plan_sources, self.root)

    def test_symlink(self):
        (self.d / "test.list").symlink_to(self.root / "missing")
        self.assertRaises(ValueError, q.plan_sources, self.root)

    def test_wrong_function(self):
        self.assertRaises(
            ValueError,
            q.patch,
            'checked_command:function(a) {},other:function(a){if(x.status !== "active"){Ext.Msg.show({title:"No valid subscription"});}else{a();}}',
        )

    def test_rollback_guards(self):
        p = self.root / "file"
        h = lambda data: hashlib.sha256(data).hexdigest()
        m = dict(
            state="pending",
            web=False,
            files=[dict(path=str(p), backup="0", before=h(b"old"), after=h(b"new"))],
        )
        (self.root / "0").write_bytes(b"bad")
        for data in (b"external", b"new"):
            p.write_bytes(data)
            self.assertRaises(RuntimeError, q.rollback, self.root, m)
            self.assertEqual(p.read_bytes(), data)

    def test_failed_refresh_and_retry(self):
        key = self.root / "key"
        key.touch()
        with patch.multiple(
            q, APT=self.root, STATE=self.root / "state", KEY=key, LOCKS=[]
        ), patch.object(q, "run"), patch.object(
            q.subprocess, "check_output", return_value=b""
        ), patch(
            "sys.argv", ["install.sh", "--keep-popup"]
        ), patch.object(
            q, "refresh", side_effect=q.subprocess.CalledProcessError(1, "apt-get")
        ):
            self.assertRaises(q.subprocess.CalledProcessError, q.main)
            self.assertFalse((self.d / "proxmox.sources").exists())
            self.assertEqual(
                q.json.loads(next(q.STATE.glob("*/manifest.json")).read_text())[
                    "state"
                ],
                "rolled-back",
            )
            with patch.object(q, "refresh"):
                q.main()
            self.assertEqual((self.d / "proxmox.sources").read_text(), q.DESIRED)
