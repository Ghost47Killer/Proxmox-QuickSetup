import contextlib
import io
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch, mock_open, Mock
from test_installer import q

PLAN = "Inst pve-manager [9.3.1] (9.3.2 Proxmox)\n1 upgraded, 0 newly installed, 0 to remove and 0 not upgraded."
HOSTS = list(q.SERVERS)
ENTERPRISE = b"Types: deb\nURIs: https://enterprise.proxmox.com/debian/pve\nSuites: trixie\nComponents: pve-enterprise\n"
LEGACY = (
    f"deb [signed-by={q.KEY}] http://download.proxmox.com/debian/pve trixie pve-no-subscription\n"
)


class Environment(unittest.TestCase):
    def setUp(self):
        self.stack = contextlib.ExitStack()
        self.addCleanup(self.stack.close)
        self.root = Path(self.stack.enter_context(tempfile.TemporaryDirectory()))
        self.parts = self.root / "sources.list.d"
        self.parts.mkdir()
        self.log = io.StringIO()
        self.stack.enter_context(contextlib.redirect_stdout(self.log))
        key = self.root / "deb.gpg"
        key.touch()
        self.stack.enter_context(
            patch.multiple(
                q,
                APT=self.root,
                STATE=self.root / "backup",
                BASE=self.root / "js",
                LOCKS=[],
                DEBKEY=key,
            )
        )
        q.STATE.mkdir(mode=0o700)
        self.ent = self.parts / "enterprise.sources"
        self.ent.write_bytes(ENTERPRISE)
        self.legacy = self.root / "sources.list"
        self.legacy.write_text("deb https://example.org/vendor trixie main\n")
        self.original = q.snapshot()


class Sources(Environment):
    def test_channels_and_native_architecture(self):
        for raw in (ENTERPRISE.replace(b"trixie", b"bookworm"),
                    b"Types: deb\nURIs: https://download.proxmox.com/debian/pve\nSuites: trixie\nComponents: pvetest\n",
                    b"Types: deb\nURIs: http://deb.debian.org/debian\nSuites: trixie\nComponents: main\nArchitectures-Remove: amd64\n"):
            with self.assertRaises(ValueError):
                q.update_plan({self.ent: raw})
        with self.assertRaises(ValueError):
            q.update_plan({self.legacy: b"deb [arch-=amd64] http://deb.debian.org/debian trixie main\n"})
        q.update_plan({self.ent: ENTERPRISE.replace(b"trixie", b"bookworm") + b"Enabled: no\n"})

    def test_add_missing_and_preserve(self):
        for enabled in (b"", b"Enabled: no\n"):
            self.ent.write_bytes(ENTERPRISE + enabled)
            files = q.snapshot()
            changes, target = q.update_plan(files)
            self.assertEqual(len(changes), 4)
            self.assertFalse(changes.keys() & files.keys())
            merged = {**files, **{k: v.encode() for k, v in changes.items()}}
            self.assertEqual(q.update_plan(merged), ({}, target))
            self.assertEqual(files, q.snapshot())

    def test_debian_formats(self):
        self.legacy.write_text(
            "deb http://deb.debian.org/debian trixie main\ndeb http://security.debian.org/debian-security trixie-security main\n"
        )
        (self.parts / "updates.sources").write_text(
            "Types: deb deb-src\nURIs: https://deb.debian.org/debian\nSuites: trixie-updates\nComponents: main contrib\n"
        )
        self.assertEqual(list(q.update_plan(q.snapshot())[0].values()), [q.DESIRED])

    def test_duplicates(self):
        for text in [
            LEGACY * 2,
            "deb http://deb.debian.org/debian trixie main\n" * 2,
            LEGACY.replace("signed-by", "trusted=yes signed-by"),
            LEGACY.replace("trixie", "bookworm"),
            "deb http://deb.debian.org/debian bookworm main\n",
        ]:
            self.legacy.write_text(text)
            self.assertRaises(ValueError, q.update_plan, q.snapshot())

    def test_conflicting_target(self):
        (self.parts / "quicksetup-pve.sources").write_bytes(ENTERPRISE)
        self.assertRaises(ValueError, q.update_plan, q.snapshot())

    def test_only_pve_redirected(self):
        for path, entry in [(self.legacy, LEGACY), (self.parts / "alt.sources", q.DESIRED)]:
            content = "# http://download.proxmox.com/debian/pve\n" + entry
            path.write_text(content)
            files = q.snapshot()
            _, target = q.update_plan(files)
            with tempfile.TemporaryDirectory() as tmp:
                b = Path(tmp)
                q.apt_sources(b, files, target, HOSTS[1])
                for p, data in files.items():
                    new = (b / HOSTS[1] / p.relative_to(q.APT)).read_bytes()
                    if p == path:
                        self.assertEqual(
                            new.decode(),
                            content.splitlines(True)[0] + entry.replace(q.DEFAULT, HOSTS[1]),
                        )
                    else:
                        self.assertEqual(data, new)
            self.assertEqual(files, q.snapshot())
            path.unlink()

    def test_external_edit(self):
        def operation(b, m):
            p = Path(m["files"][0]["path"])
            p.write_text("external")
            raise RuntimeError("stop")

        changes, _ = q.update_plan(self.original)
        with self.assertRaisesRegex(RuntimeError, "External modification"):
            q.transact(self.original, changes, operation)
        self.assertEqual(next(iter(changes)).read_text(), "external")


class Console(Environment):
    def test_menu(self):
        for choice in ("0", "", "1", "2"):
            with patch("builtins.open", mock_open(read_data=choice + "\n")):
                result = q.options([])
                if choice in ("", "0"):
                    self.assertIsNone(result)
                else:
                    self.assertEqual(result.update, choice == "2")
        self.assertIn(Path("VERSION").read_text().strip(), self.log.getvalue())

    def test_unattended(self):
        for mode in ("install", "update", "recover", "keep-popup", "allow-ceph-disable"):
            self.assertTrue(getattr(q.options(["--" + mode]), mode.replace("-", "_")))
        with contextlib.redirect_stderr(io.StringIO()):
            self.assertRaises(SystemExit, q.options, ["--update", "--allow-ceph-disable"])

    def test_lock(self):
        with patch.object(q, "LOCKS", [self.ent]), patch.object(
            q.fcntl, "lockf", side_effect=BlockingIOError
        ):
            self.assertRaisesRegex(RuntimeError, "busy", q.check_locks)

    def test_health(self):
        with patch.object(q.subprocess, "run", return_value=Mock(returncode=0)) as run:
            q.health()
            self.assertIn("https://127.0.0.1:8006/", run.call_args.args[0])
        with patch.object(q.time, "sleep"), patch.object(
            q.subprocess, "run", return_value=Mock(returncode=1)
        ):
            self.assertRaises(RuntimeError, q.health)


class Network(Environment):
    def test_order(self):
        def probe(h):
            value = times[HOSTS.index(h)]
            if value is None:
                raise ValueError("offline")
            return value

        with patch.object(q, "probe", side_effect=probe):
            for times, order in [
                ([99, 4, 1, 2], [0, 2, 3, 1]),
                ([None, 4, 1, 2], [2, 3, 1]),
                ([None, None, 1, None], [2]),
            ]:
                self.assertEqual(q.servers(), [HOSTS[i] for i in order])
            times = [None] * 4
            self.assertRaises(RuntimeError, q.servers)

    def test_bad_response(self):
        with patch.object(
            q.subprocess, "run", return_value=Mock(returncode=0, stdout="404", stderr="")
        ):
            self.assertRaises(ValueError, q.probe, q.DEFAULT)

    def test_wrong_metadata(self):
        def fake(cmd, **kw):
            if cmd[0] == "sqv":
                Path(cmd[-2]).write_text("Origin: Debian\n")
            return Mock(returncode=0, stdout="200")

        with patch.object(q.subprocess, "run", side_effect=fake):
            self.assertRaises(ValueError, q.probe, q.DEFAULT)

    def test_noninteractive(self):
        child = Mock(stdout=io.StringIO("first\nsecond\n"))
        child.wait.return_value = 0
        with patch.object(q.subprocess, "Popen", return_value=child) as run:
            self.assertEqual(q.apt([], "dist-upgrade"), "first\nsecond\n")
            self.assertEqual(run.call_args.kwargs["env"]["DEBIAN_FRONTEND"], "noninteractive")
            self.assertEqual(run.call_args.kwargs["stdin"], subprocess.DEVNULL)
            self.assertIn("first\nsecond\n", self.log.getvalue())

    def test_streaming_preserves_failure_output(self):
        def lines():
            yield "Downloading packages\n"
            self.assertIn("Downloading packages", self.log.getvalue())
            yield "Repository failed\n"
        from unittest.mock import MagicMock
        stream = MagicMock()
        stream.__iter__.side_effect = lines
        child = Mock(stdout=stream)
        child.wait.return_value = 42
        with patch.object(q.subprocess, "Popen", return_value=child):
            with self.assertRaises(subprocess.CalledProcessError) as raised:
                q.apt([], "update")
        self.assertEqual(raised.exception.output, "Downloading packages\nRepository failed\n")
        self.assertEqual(raised.exception.returncode, 42)
        child.kill.assert_not_called()


class Update(Environment):
    def setUp(self):
        super().setUp()
        self.fail = None
        self.message = "timeout"
        self.plan = PLAN
        self.calls = []
        self.stack.enter_context(
            patch.multiple(
                q,
                servers=lambda: HOSTS,
                system_version=lambda: "9.3.1",
                inventory=lambda: {"proxmox-ve": "9", "pve-manager": "9"},
                audit_packages=Mock(),
                run=Mock(),
                health=Mock(),
                apt=self.apt,
            )
        )

    def apt(self, opts, *args):
        self.calls.append(args)
        self.assertEqual(self.ent.read_bytes(), ENTERPRISE)
        if self.fail in args:
            if self.message == "timeout":
                self.fail = None
            raise subprocess.CalledProcessError(1, ["apt-get", *args], output=self.message)
        return self.plan

    def count(self, arg):
        return sum(arg in x for x in self.calls)

    def test_success_twice(self):
        q.prepare_update()
        configured = q.snapshot()
        q.prepare_update()
        self.assertEqual(q.snapshot(), configured)
        self.assertEqual(self.count("--no-download"), 2)
        self.assertEqual(self.count("--no-remove"), 4)
        self.assertEqual(self.count("autoremove") + self.count("reboot"), 0)
        for call in q.run.call_args_list:
            self.assertNotIn("reboot", call.args)
        self.assertIn("UPDATE COMPLETED", self.log.getvalue())
        self.assertNotIn(b"cdn.proxmox.com", b"".join(configured.values()))
        q.health.assert_called()

    def test_refresh_failover(self):
        self.fail = "update"
        q.prepare_update()
        self.assertEqual(self.count("update"), 2)
        self.assertIn("CDN used: North America", self.log.getvalue())

    def test_download_failover(self):
        self.fail = "--download-only"
        q.prepare_update()
        self.assertEqual(self.count("--download-only"), 2)
        self.assertEqual(self.count("--no-download"), 1)

    def test_bounded(self):
        self.fail = "update"
        self.message = "connection refused"
        self.assertRaises(RuntimeError, q.prepare_update)
        self.assertEqual(self.count("update"), 4)
        self.assertEqual(q.snapshot(), self.original)

    def test_authentication(self):
        self.fail = "update"
        for error in [
            "NO_PUBKEY",
            "invalid signature",
            "401 Unauthorized enterprise.proxmox.com",
        ]:
            self.message = error
            self.calls.clear()
            self.assertRaises((RuntimeError, subprocess.CalledProcessError), q.prepare_update)
            self.assertEqual(self.count("update"), 1)
            self.assertEqual(q.snapshot(), self.original)

    def test_removal(self):
        for name in (
            "proxmox-ve",
            "pve-manager",
            "qemu-server",
            "pve-cluster",
            "corosync",
            "pve-container",
        ):
            self.plan = "Remv " + name + "\n" + PLAN
            self.assertRaises(RuntimeError, q.prepare_update)
            self.assertEqual(q.snapshot(), self.original)
        self.assertEqual(self.count("--download-only"), 0)

    def test_install_failure_no_retry(self):
        self.fail = "--no-download"
        self.assertRaises(subprocess.CalledProcessError, q.prepare_update)
        self.assertEqual(self.count("update"), 1)
        self.assertEqual(self.count("--no-download"), 1)
        self.assertEqual(q.snapshot(), self.original)
        self.assertIn("not rolled back", self.log.getvalue())

    def test_signal(self):
        with patch.object(q, "servers", side_effect=KeyboardInterrupt):
            self.assertRaises(KeyboardInterrupt, q.prepare_update)
        self.assertEqual(q.snapshot(), self.original)

    def test_recover(self):
        q.prepare_update()
        b = next(q.STATE.glob("transaction-*"))
        m = q.json.loads((b / "manifest.json").read_text())
        m["state"] = "pending"
        q.save_manifest(b, m)
        with patch("sys.argv", ["install.sh", "--recover"]):
            q.main()
            q.main()
        self.assertEqual(q.snapshot(), self.original)

    def test_unsupported_after_upgrade(self):
        with patch.object(q, "verified_popup", return_value=True):
            q.prepare_update()
        self.assertIn("WARN", self.log.getvalue())
        self.assertNotIn("restart", str(q.run.call_args_list))


class Additional(Environment):
    def test_download_plan_changed(self):
        changes, target = q.update_plan(self.original)
        with patch.object(
            q, "apt", side_effect=["", PLAN, "", PLAN.replace("9.3.2", "9.3.3")]
        ) as runner:
            with self.assertRaisesRegex(RuntimeError, "plan changed"):
                q.packages(self.root, {}, self.original, (self.legacy, 0, "deb"), HOSTS, {})
            self.assertEqual(runner.call_count, 4)

    def test_reject_unverified_metadata(self):
        with patch.object(
            q.subprocess,
            "run",
            side_effect=[
                Mock(returncode=0, stdout="200"),
                subprocess.CalledProcessError(1, ["sqv"]),
            ],
        ):
            self.assertRaises(subprocess.CalledProcessError, q.probe, q.DEFAULT)

    def test_restore_unknown_leaves_pair_untouched(self):
        q.BASE.mkdir()
        for name in q.JS:
            (q.BASE / name).write_bytes(b"unrecognized")
        self.assertTrue(q.restore_popup().startswith("WARN"))
        for name in q.JS:
            self.assertEqual((q.BASE / name).read_bytes(), b"unrecognized")

    def test_retention(self):
        for n in range(7):
            q.transact({}, {}, operation=lambda b, m: None)
        self.assertEqual(len(list(q.STATE.glob("transaction-*"))), 5)

    def test_no_patch_no_restart(self):
        with patch.object(q, "popup_state", return_value=({}, {})), patch.object(q, "run") as run:
            self.assertEqual(q.restore_popup(), "OK verified")
            run.assert_not_called()
