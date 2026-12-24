import base64
from contextlib import ExitStack
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import unittest
from unittest.mock import MagicMock, Mock, patch

import creation_power as power
import creation_source_workflow as workflow


class WindowsAwakeTests(unittest.TestCase):
    def setUp(self):
        self.stack = ExitStack()
        self.addCleanup(self.stack.close)
        self.nonce = "a" * 32
        self.pid = 4242
        self.process = Mock(returncode=None)
        self.process.poll.side_effect = lambda: self.process.returncode
        self.process.communicate.side_effect = self.finish
        self.popen = self.stack.enter_context(patch.object(power.subprocess, "Popen", return_value=self.process))
        self.exists = self.stack.enter_context(patch.object(Path, "is_file", return_value=True))
        self.interop = self.stack.enter_context(patch.object(power, "interop_socket", return_value="/run/WSL/9_interop"))
        self.stack.enter_context(patch.object(power.secrets, "token_hex", return_value=self.nonce))
        selector = MagicMock()
        self.selector = selector.__enter__.return_value
        self.selector.select.return_value = [object()]
        self.stack.enter_context(patch.object(power.selectors, "DefaultSelector", return_value=selector))
        self.read = self.stack.enter_context(patch.object(power.os, "read", return_value=self.ready()))

    def ready(self):
        return f"XMEDIAHUB_POWER_READY {self.nonce} {self.pid}\r\n".encode()

    def finish(self, **kwargs):
        self.process.returncode = 0
        return f"XMEDIAHUB_POWER_RELEASED {self.nonce} {self.pid}\r\n".encode(), None

    def test_disabled_by_default_and_boolean_configuration_is_strict(self):
        with power.WindowsAwake({}):
            pass
        self.popen.assert_not_called(); self.exists.assert_not_called(); self.interop.assert_not_called()
        with self.assertRaisesRegex(power.PowerError, "true 或 false"):
            power.WindowsAwake({"keep_windows_awake": "true"}).acquire()
        self.popen.assert_not_called()

    def test_encoded_helper_uses_system_only_request_and_eof_lifetime(self):
        lease = power.WindowsAwake({"keep_windows_awake": True})
        stdin = self.process.stdin
        with lease:
            self.assertEqual(lease.windows_pid, self.pid)
            self.process.communicate.assert_not_called()
        args, kwargs = self.popen.call_args
        self.assertEqual(args[0][:4], [str(power.POWERSHELL), "-NoProfile", "-NonInteractive", "-EncodedCommand"])
        script = base64.b64decode(args[0][4]).decode("utf-16le")
        self.assertIn("SetThreadExecutionState([uint32]2147483649)", script)
        self.assertIn("finally", script)
        self.assertIn("SetThreadExecutionState([uint32]2147483648)", script)
        self.assertIn("[Console]::ReadLine()", script)
        self.assertNotIn("powercfg", script.lower())
        self.assertEqual(kwargs["env"]["WSL_INTEROP"], "/run/WSL/9_interop")
        self.assertTrue(kwargs["close_fds"]); self.assertTrue(kwargs["start_new_session"])
        self.interop.assert_called_once_with(prefer_init=True)
        self.assertEqual(lease.selected_interop_socket, "/run/WSL/9_interop")
        self.assertTrue(lease.release_diagnostics["confirmed"])
        self.assertTrue(lease.release_diagnostics["released_marker_matched"])
        self.assertEqual(lease.release_diagnostics["returncode"], 0)
        stdin.close.assert_called_once()
        self.process.communicate.assert_called_once_with(timeout=lease.STOP_TIMEOUT)
        self.process.terminate.assert_not_called(); self.process.kill.assert_not_called()
        self.assertIsNone(lease.process)
        lease.release()  # Idempotent after a confirmed exit.
        self.process.communicate.assert_called_once()

    def test_fragmented_ready_output_keeps_nonce_and_pid_check(self):
        message = self.ready()
        self.read.side_effect = [b"diagnostic\n" + message[:17], message[17:]]
        with power.WindowsAwake({"keep_windows_awake": True}) as lease:
            self.assertEqual(lease.windows_pid, self.pid)
        self.assertEqual(self.read.call_count, 2)

    def test_wrong_ready_nonce_is_rejected_and_pipe_is_closed(self):
        self.read.return_value = self.ready().replace(self.nonce.encode(), b"b" * 32)
        stdin = self.process.stdin
        with self.assertRaisesRegex(power.PowerError, "身份握手无效"):
            power.WindowsAwake({"keep_windows_awake": True}).acquire()
        stdin.close.assert_called_once()
        self.process.communicate.assert_called_once()

    def test_start_timeout_closes_stdin_and_waits_for_its_own_helper(self):
        self.selector.select.return_value = []
        stdin = self.process.stdin
        with self.assertRaisesRegex(power.PowerError, "启动超时"):
            power.WindowsAwake({"keep_windows_awake": True}).acquire()
        stdin.close.assert_called_once()
        self.process.communicate.assert_called_once()

    def test_early_exit_or_missing_powershell_is_explicit_failure(self):
        self.exists.return_value = False
        with self.assertRaisesRegex(power.PowerError, "PowerShell 不可用"):
            power.WindowsAwake({"keep_windows_awake": True}).acquire()
        self.popen.assert_not_called()
        self.exists.return_value = True
        self.read.return_value = b""
        with self.assertRaisesRegex(power.PowerError, "未成功申请"):
            power.WindowsAwake({"keep_windows_awake": True}).acquire()

    def test_exception_in_scope_still_releases_before_propagating(self):
        stdin = self.process.stdin
        with self.assertRaises(KeyboardInterrupt):
            with power.WindowsAwake({"keep_windows_awake": True}):
                raise KeyboardInterrupt()
        stdin.close.assert_called_once()
        self.process.communicate.assert_called_once()

    def test_missing_release_confirmation_is_not_success(self):
        lease = power.WindowsAwake({"keep_windows_awake": True}); lease.acquire()
        def finish(**kwargs):
            self.process.returncode = 0
            return b"", None
        self.process.communicate.side_effect = finish
        with self.assertRaisesRegex(power.PowerError, "未确认释放"):
            lease.release()
        self.assertFalse(lease.release_diagnostics["confirmed"])
        self.assertFalse(lease.release_diagnostics["released_marker_matched"])
        self.assertEqual(lease.release_diagnostics["returncode"], 0)
        self.assertIsNone(lease.process)
        with self.assertRaisesRegex(power.PowerError, "未确认释放"):
            lease.release()
        with self.assertRaisesRegex(power.PowerError, "未确认释放"):
            lease.acquire()
        self.process.communicate.assert_called_once()

    def test_nonzero_exit_with_matching_release_marker_remains_failure(self):
        lease = power.WindowsAwake({"keep_windows_awake": True}); lease.acquire()
        def finish(**kwargs):
            self.process.returncode = 1
            return f"XMEDIAHUB_POWER_RELEASED {self.nonce} {self.pid}\r\n".encode(), None
        self.process.communicate.side_effect = finish
        with self.assertRaisesRegex(power.PowerError, "returncode=1, released_marker=True"):
            lease.release()
        self.assertTrue(lease.release_diagnostics["released_marker_matched"])
        self.assertFalse(lease.release_diagnostics["confirmed"])

    def test_release_marker_must_match_both_nonce_and_pid(self):
        for marker in (f"XMEDIAHUB_POWER_RELEASED {'b'*32} {self.pid}",
                       f"XMEDIAHUB_POWER_RELEASED {self.nonce} {self.pid+1}"):
            with self.subTest(marker=marker):
                self.process.returncode = None
                lease = power.WindowsAwake({"keep_windows_awake": True}); lease.acquire()
                def finish(**kwargs):
                    self.process.returncode = 0
                    return marker.encode(), None
                self.process.communicate.side_effect = finish
                with self.assertRaisesRegex(power.PowerError, "released_marker=False"):
                    lease.release()

    def test_buffered_release_fragment_and_early_exit_are_recorded(self):
        marker = f"XMEDIAHUB_POWER_RELEASED {self.nonce} {self.pid}\r\n".encode()
        self.read.return_value = self.ready() + marker[:20]
        lease = power.WindowsAwake({"keep_windows_awake": True}); lease.acquire()
        self.process.returncode = 0
        self.process.communicate.side_effect = lambda **kwargs: (marker[20:], None)
        lease.release()
        self.assertTrue(lease.release_diagnostics["confirmed"])
        self.assertTrue(lease.release_diagnostics["exited_before_release"])
        self.assertEqual(lease.release_diagnostics["output_bytes"], len(marker))

    def test_release_timeout_only_terminates_owned_launcher_and_reports_uncertainty(self):
        lease = power.WindowsAwake({"keep_windows_awake": True}); lease.acquire()
        attempts = []
        def finish(**kwargs):
            attempts.append(kwargs)
            if len(attempts) == 1:
                raise subprocess.TimeoutExpired("owned helper", 15)
            self.process.returncode = -15
            return b"", None
        self.process.communicate.side_effect = finish
        with patch.object(power.os, "kill") as kill, self.assertRaisesRegex(power.PowerError, "尚未确认"):
            lease.release()
        self.process.terminate.assert_called_once(); self.process.kill.assert_not_called(); kill.assert_not_called()
        self.assertTrue(lease.release_diagnostics["timed_out"])
        self.assertFalse(lease.release_diagnostics["confirmed"])
        self.assertEqual(lease.release_diagnostics["returncode"], -15)


class InteropTests(unittest.TestCase):
    def test_existing_socket_is_required_and_current_environment_is_preferred(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            first, second = root/"1_interop", root/"2_interop"
            with socket.socket(socket.AF_UNIX) as a, socket.socket(socket.AF_UNIX) as b:
                a.bind(str(first)); b.bind(str(second))
                os.utime(first, ns=(100,100)); os.utime(second, ns=(200,200))
                with patch.object(power, "INTEROP_ROOT", root), patch.dict(os.environ, {"WSL_INTEROP":str(second)}):
                    self.assertEqual(power.interop_socket(),str(second))
                    self.assertEqual(power.interop_socket(prefer_init=True),str(first))
                    os.environ["WSL_INTEROP"] = str(root/"missing_interop")
                    self.assertEqual(power.interop_socket(),str(first))
            first.unlink(); second.unlink()
            first.write_text("not a socket")
            with patch.object(power, "INTEROP_ROOT", root), patch.dict(os.environ, {"WSL_INTEROP":str(first)}):
                with self.assertRaises(power.PowerError): power.interop_socket()

    def test_systemd_init_alias_is_resolved_only_to_direct_in_root_socket(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp); alias = root/"1_interop"; target = root/"2_interop"
            with socket.socket(socket.AF_UNIX) as sock:
                sock.bind(str(target)); alias.symlink_to(target)
                with patch.object(power, "INTEROP_ROOT", root), patch.dict(os.environ, {}, clear=True):
                    self.assertEqual(power.interop_socket(prefer_init=True),str(target))
                    os.environ["WSL_INTEROP"] = str(alias)
                    self.assertEqual(power.interop_socket(),str(target))
                    # General aliases remain rejected, even if they name a socket.
                    other = root/"3_interop"; other.symlink_to(target)
                    os.environ["WSL_INTEROP"] = str(other)
                    self.assertEqual(power.interop_socket(),str(target))

    def test_init_alias_cannot_escape_root_or_follow_another_alias(self):
        with tempfile.TemporaryDirectory() as temp:
            outer = Path(temp); root = outer/"interop"; root.mkdir()
            target = outer/"2_interop"; alias = root/"1_interop"
            with socket.socket(socket.AF_UNIX) as sock:
                sock.bind(str(target)); alias.symlink_to(target)
                with patch.object(power, "INTEROP_ROOT", root), patch.dict(os.environ, {}, clear=True):
                    with self.assertRaises(power.PowerError): power.interop_socket(prefer_init=True)
                    alias.unlink(); intermediate = root/"2_interop"
                    intermediate.symlink_to(target); alias.symlink_to(intermediate)
                    with self.assertRaises(power.PowerError): power.interop_socket(prefer_init=True)


class SourcePowerIntegrationTests(unittest.TestCase):
    def run_job(self, *, execute_error=None, restore_error=None, power_error=None):
        events = []
        worker = Mock(config={"keep_windows_awake":True},state={"stage":"selecting"})
        awake, gpu = Mock(), Mock(suspended=True)
        awake.acquire.side_effect = lambda: events.append("awake")
        def execute(lease):
            events.append("execute")
            if execute_error: raise execute_error
        def restore():
            events.append("restore")
            if restore_error: raise restore_error
        def release():
            events.append("release")
            if power_error: raise power_error
        gpu.restore.side_effect = restore; awake.release.side_effect = release
        with patch.object(power,"WindowsAwake",return_value=awake), patch.object(workflow,"SourceWorkflow") as source:
            source.return_value.execute.side_effect = execute
            result = workflow.run_source_job(worker, lambda config: gpu)
        return result, events, worker

    def test_power_request_covers_execution_and_qwen_restoration(self):
        code,events,worker=self.run_job()
        self.assertEqual(code,0);self.assertEqual(events,["awake","execute","restore","release"])
        self.assertEqual(worker.save.call_args.kwargs["state"],"succeeded")

    def test_interruption_and_qwen_restore_failure_still_release(self):
        code,events,worker=self.run_job(execute_error=KeyboardInterrupt(),restore_error=RuntimeError("fixture"))
        self.assertEqual(code,1);self.assertEqual(events,["awake","execute","restore","release"])
        self.assertIn("尚未恢复",worker.save.call_args.kwargs["message"])

    def test_unconfirmed_release_marks_job_failed(self):
        code,events,worker=self.run_job(power_error=power.PowerError("Windows 请求尚未确认释放。"))
        self.assertEqual(code,1);self.assertEqual(events[-2:],["restore","release"])
        self.assertIn("尚未确认释放",worker.save.call_args.kwargs["message"])


if __name__ == "__main__":
    unittest.main()
