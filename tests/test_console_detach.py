"""Detached console tests use temporary files and never start a real service."""
import io
import os
from pathlib import Path
import contextlib
import tempfile
import unittest
from unittest.mock import Mock, patch
from test_installer import q


class ConsoleDetach(unittest.TestCase):
    def test_only_interactive_non_ssh_parent_detaches(self):
        with patch.dict(os.environ, {}, clear=True), patch.object(q.os, "isatty", return_value=True):
            self.assertTrue(q.use_detached_console())
            os.environ["SSH_CONNECTION"] = "fixture"
            self.assertFalse(q.use_detached_console())
            del os.environ["SSH_CONNECTION"]
            os.environ["QUICKSETUP_WORKER"] = "1"
            self.assertFalse(q.use_detached_console())
        with patch.dict(os.environ, {}, clear=True), patch.object(q.os, "isatty", return_value=False):
            self.assertFalse(q.use_detached_console())

    def test_explicit_worker_actions_preserved(self):
        for args in (["--recover"], ["--update"], ["--install", "--keep-popup"],
                     ["--install", "--allow-ceph-disable"]):
            self.assertEqual(q.worker_arguments(q.options(args)), args)
        self.assertEqual(q.worker_arguments(q.options(["--keep-popup"])),
                         ["--install", "--keep-popup"])

    def test_worker_staged_privately_and_rejects_shared_source(self):
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp)
            source=root/"source.sh"
            source.write_text("fixture")
            source.chmod(0o600)
            stage=root/"proxmox-quicksetup-job-fixture"
            stage.mkdir(mode=0o700)
            with patch.dict(os.environ, {"QUICKSETUP_SOURCE":str(source)}), \
                 patch.object(q.tempfile,"mkdtemp",return_value=str(stage)):
                job,script,log=q.stage_console_worker()
                self.assertEqual(job,stage)
                self.assertEqual(script.read_bytes(),source.read_bytes())
                self.assertEqual(script.stat().st_mode & 0o777,0o700)
                self.assertEqual(log.stat().st_mode & 0o777,0o600)
                source.chmod(0o666)
                with self.assertRaisesRegex(RuntimeError,"root-owned"):
                    q.stage_console_worker()

    def test_detach_never_pipes_to_browser_and_returns_worker_failure(self):
        with tempfile.TemporaryDirectory() as tmp:
            job=Path(tmp); script=job/"install.sh"; log=job/"run.log"
            log.write_text("Configuration changes verified\n")
            for code in (0,1):
                child=Mock(returncode=code); child.poll.return_value=code
                out=io.StringIO()
                with patch.object(q,"stage_console_worker",return_value=(job,script,log)), \
                     patch.object(q.shutil,"which",return_value="/usr/bin/systemd-run"), \
                     patch.object(q.fcntl,"flock") as unlock, patch.object(q.os,"close") as close, \
                     patch.object(q.subprocess,"Popen",return_value=child) as launch, \
                     contextlib.redirect_stdout(out):
                    if code:
                        with self.assertRaisesRegex(RuntimeError,"failed"):
                            q.detach_console(q.options(["--install"]))
                    else:
                        q.detach_console(q.options(["--install"]))
                    cmd=launch.call_args.args[0]
                    self.assertIn("--wait",cmd)
                    self.assertIn("--setenv=QUICKSETUP_WORKER=1",cmd)
                    self.assertIn("--property=StandardOutput=append:"+str(log),cmd)
                    self.assertNotIn("--pipe",cmd)
                    self.assertNotIn("--pty",cmd)
                    self.assertEqual(cmd[-1],"--install")
                    self.assertTrue(launch.call_args.kwargs["start_new_session"])
                    unlock.assert_called_once_with(9,q.fcntl.LOCK_UN)
                    close.assert_called_once_with(9)
                    self.assertIn("Configuration changes verified",out.getvalue())
                    self.assertEqual("finished successfully" in out.getvalue(),not code)

    def test_restart_health_must_finish_before_transaction_is_complete(self):
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp); state=root/"backup"; state.mkdir(); base=root/"js";base.mkdir()
            target=base/"toolkit.js";target.write_bytes(b"old")
            def restart(*args):
                self.assertEqual(args,("systemctl","restart","pveproxy"))
                self.assertEqual(q.json.loads(next(state.glob("*/manifest.json")).read_text())["state"],"pending")
                self.assertEqual(target.read_bytes(),b"new")
            with patch.multiple(q,STATE=state,BASE=base), \
                 patch.object(q,"toolkit_version",return_value="fixture"), \
                 patch.object(q,"verified_popup",return_value=True), \
                 patch.object(q,"refresh"),patch.object(q,"run",side_effect=restart), \
                 patch.object(q,"health") as health,contextlib.redirect_stdout(io.StringIO()) as out:
                q.transact({target:b"old"},{target:"new"})
                health.assert_called_once()
                self.assertEqual(q.json.loads(next(state.glob("*/manifest.json")).read_text())["state"],"complete")
                self.assertLess(out.getvalue().index("Configuration changes verified"),out.getvalue().index("[OK] Proxmox HTTPS"))
