"""Optional, process-scoped Windows sleep prevention for a WSL creation job.

No power plan is changed. The helper's one Windows thread owns the request;
stdin EOF releases it even when the Python worker exits without cleanup.
"""
import base64
import os
from pathlib import Path
import re
import secrets
import selectors
import subprocess
import time


POWERSHELL = Path("/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe")
INTEROP_ROOT = Path("/run/WSL")


class PowerError(RuntimeError):
    """Safe, user-facing failure without subprocess output or environment data."""


def interop_socket(*, prefer_init=False):
    def valid(path):
        return (path.parent == INTEROP_ROOT and path.name.endswith("_interop") and
                not path.is_symlink() and path.is_socket())

    def init_socket():
        path = INTEROP_ROOT / "1_interop"
        try:
            # WSL creates this alias when systemd owns PID 1. Accept only this
            # known alias, with a direct socket target inside the same root.
            if path.is_symlink():
                target = Path(os.readlink(path))
                if not target.is_absolute():
                    target = path.parent / target
                if target.parent != INTEROP_ROOT or not re.fullmatch(r"[1-9][0-9]*_interop", target.name):
                    return None
                path = target
            return str(path) if valid(path) else None
        except OSError:
            return None

    stable = init_socket()
    if prefer_init and stable:
        return stable
    configured = os.environ.get("WSL_INTEROP")
    if configured == str(INTEROP_ROOT / "1_interop") and stable:
        return stable
    if configured and valid(Path(configured)):
        return str(Path(configured))
    if stable:
        return stable
    try:
        candidates = [p for p in INTEROP_ROOT.glob("*_interop") if valid(p)]
        if candidates:
            return str(max(candidates, key=lambda p: (p.stat().st_mtime_ns, p.name)))
    except OSError:
        pass
    raise PowerError("已启用临时防休眠，但未找到可用的 WSL Windows 互操作通道。")


def powershell_script(nonce):
    if not re.fullmatch(r"[0-9a-f]{32}", nonce):
        raise ValueError("Invalid power helper nonce")
    # Decimal uint32 constants avoid Windows PowerShell's signed hex conversion.
    # No ES_DISPLAY_REQUIRED flag: the monitor may turn off as usual.
    return r'''$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class XMediaHubPower {
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern uint SetThreadExecutionState(uint flags);
}
'@
$held = $false
$code = 1
try {
    if ([XMediaHubPower]::SetThreadExecutionState([uint32]2147483649) -eq 0) {
        throw 'Power request was rejected'
    }
    $held = $true
    [Console]::WriteLine('XMEDIAHUB_POWER_READY NONCE ' + $PID)
    [Console]::Out.Flush()
    [void][Console]::ReadLine()
    $code = 0
} catch {
    $code = 1
} finally {
    if ($held) {
        if ([XMediaHubPower]::SetThreadExecutionState([uint32]2147483648) -eq 0) {
            $code = 2
        }
        if ($code -eq 0) {
            try {
                [Console]::WriteLine('XMEDIAHUB_POWER_RELEASED NONCE ' + $PID)
                [Console]::Out.Flush()
            } catch {}
        }
    }
}
exit $code
'''.replace("NONCE", nonce)


class WindowsAwake:
    """Own only the helper Popen object; never signal a discovered Windows PID."""
    START_TIMEOUT = 20
    STOP_TIMEOUT = 15
    ABORT_TIMEOUT = 3
    MAX_OUTPUT = 32768

    def __init__(self, config):
        self.enabled = config.get("keep_windows_awake", False)
        self.process = None
        self.windows_pid = None
        self.nonce = None
        self._buffer = b""
        self._ready = False
        self.selected_interop_socket = None
        self.release_diagnostics = None
        self._release_failure = None

    def acquire(self):
        if type(self.enabled) is not bool:
            raise PowerError("keep_windows_awake 必须是 true 或 false。")
        if not self.enabled:
            return
        if self._release_failure is not None:
            raise PowerError(self._release_failure)
        if self.process is not None:
            raise PowerError("本任务的临时防休眠请求已经启动。")
        if not POWERSHELL.is_file():
            raise PowerError("已启用临时防休眠，但标准 Windows PowerShell 不可用。")
        self.selected_interop_socket = interop_socket(prefer_init=True)
        environment = dict(os.environ, WSL_INTEROP=self.selected_interop_socket)
        self._buffer = b""
        self._ready = False
        self.windows_pid = None
        self.release_diagnostics = None
        self.nonce = secrets.token_hex(16)
        encoded = base64.b64encode(powershell_script(self.nonce).encode("utf-16le")).decode("ascii")
        try:
            self.process = subprocess.Popen(
                [str(POWERSHELL), "-NoProfile", "-NonInteractive", "-EncodedCommand", encoded],
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                bufsize=0, close_fds=True, start_new_session=True, env=environment)
            self._wait_ready()
        except BaseException as error:
            try:
                self.release()
            except PowerError as cleanup:
                raise cleanup from None
            if isinstance(error, (KeyboardInterrupt, SystemExit, PowerError)):
                raise
            if isinstance(error, OSError):
                raise PowerError("无法启动临时防休眠辅助进程。") from None
            raise

    def _wait_ready(self):
        deadline = time.monotonic() + self.START_TIMEOUT
        total = 0
        with selectors.DefaultSelector() as selector:
            selector.register(self.process.stdout, selectors.EVENT_READ)
            while True:
                while b"\n" in self._buffer:
                    line, self._buffer = self._buffer.split(b"\n", 1)
                    if line.startswith(b"XMEDIAHUB_POWER_READY "):
                        expected = rb"XMEDIAHUB_POWER_READY " + self.nonce.encode("ascii") + rb" ([1-9][0-9]{0,9})\r?"
                        match = re.fullmatch(expected, line)
                        if not match:
                            raise PowerError("临时防休眠辅助进程的身份握手无效。")
                        self.windows_pid = int(match.group(1))
                        self._ready = True
                        return
                remaining = deadline - time.monotonic()
                if remaining <= 0 or not selector.select(remaining):
                    raise PowerError("临时防休眠辅助进程启动超时。")
                data = os.read(self.process.stdout.fileno(), 4096)
                if not data:
                    raise PowerError("临时防休眠辅助进程未成功申请系统保持唤醒。")
                self._buffer += data
                total += len(data)
                if total > self.MAX_OUTPUT:
                    raise PowerError("临时防休眠辅助进程返回了异常输出。")

    def release(self):
        process = self.process
        if process is None:
            # A repeated cleanup call must not turn an unconfirmed release
            # into success just because the owned launcher has been reaped.
            if self._release_failure is not None:
                raise PowerError(self._release_failure)
            return
        self.release_diagnostics = {
            "ready_observed": self._ready,
            "exited_before_release": process.poll() is not None,
            "returncode": None,
            "released_marker_matched": False,
            "output_bytes": 0,
            "confirmed": False,
            "timed_out": False,
        }
        try:
            if process.stdin is not None:
                try:
                    process.stdin.close()  # EOF, never a long-lived detached request.
                except BrokenPipeError:
                    pass
                process.stdin = None
            try:
                output, _ = process.communicate(timeout=self.STOP_TIMEOUT)
            except subprocess.TimeoutExpired:
                # Reap only our own Linux/WSL launcher. A forced launcher exit
                # cannot prove its Windows thread cleared the request.
                self._abort_owned_launcher(process)
                self.release_diagnostics.update(returncode=process.poll(), timed_out=True)
                raise PowerError("临时防休眠辅助进程释放超时，尚未确认 Windows 请求已清除。") from None
            output = self._buffer + (output or b"")
            self.release_diagnostics.update(returncode=process.returncode, output_bytes=len(output))
            if self._ready:
                expected = f"XMEDIAHUB_POWER_RELEASED {self.nonce} {self.windows_pid}".encode("ascii")
                matched = expected in [line.strip() for line in output.splitlines()]
                self.release_diagnostics["released_marker_matched"] = matched
                if process.returncode != 0 or not matched:
                    raise PowerError("临时防休眠辅助进程未确认释放 Windows 请求。"
                                     f" (returncode={process.returncode}, released_marker={matched})")
                self.release_diagnostics["confirmed"] = True
        except PowerError as error:
            self._release_failure = str(error)
            raise
        except OSError:
            self.release_diagnostics["returncode"] = process.poll()
            self._release_failure = "临时防休眠辅助进程的关闭未能确认，请检查 Windows 请求状态。"
            raise PowerError(self._release_failure) from None
        finally:
            if process.poll() is not None:
                if process.stdout is not None:
                    process.stdout.close()
                self.process = None
                self._ready = False

    def _abort_owned_launcher(self, process):
        try:
            process.terminate()
            process.communicate(timeout=self.ABORT_TIMEOUT)
        except subprocess.TimeoutExpired:
            process.kill()
            try:
                process.communicate(timeout=self.ABORT_TIMEOUT)
            except subprocess.TimeoutExpired:
                pass
        except OSError:
            pass

    def __enter__(self):
        self.acquire()
        return self

    def __exit__(self, exc_type, exc, tb):
        self.release()
