#!/usr/bin/env python3
"""Run one offline ComfyUI stage in an owned process, then release its resources.

Protocol is implemented independently from the reference application's client.
Only JSON control data crosses loopback; media stays in the job's NAS directory.
CLI flags are pinned to ComfyUI 07ba321a68cefffcdbfd7874bd2b18d41990c515.
"""
import argparse
from contextlib import contextmanager
import fcntl
import json
import math
import os
from pathlib import Path, PurePosixPath
import re
import signal
import socket
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid


class ComfyError(RuntimeError):
    """Safe, bounded diagnostic suitable for a task's public status."""


FIXED_FLAGS = ["--disable-auto-launch", "--preview-method", "none", "--offline",
               "--disable-partner-nodes", "--disable-manager-ui", "--disable-assets",
               "--disable-metadata", "--disable-all-custom-nodes", "--cache-none",
               "--disable-dynamic-vram", "--disable-comfy-compiler"]
SAFE_EXTRA_FLAGS = {"--lowvram", "--normalvram", "--disable-pinned-memory",
                    "--disable-smart-memory", "--disable-async-offload", "--disable-cuda-malloc",
                    "--use-pytorch-cross-attention", "--fp32-vae", "--fp16-vae", "--bf16-vae",
                    "--fp16-unet", "--bf16-unet", "--fp8_e4m3fn-unet", "--fp8_e5m2-unet"}
PATH_INPUTS = {"filename_prefix", "path", "file_path", "image", "video", "audio", "mask",
               "directory", "input_directory", "output_directory", "save_path", "filename",
               "input_path", "output_path", "image_path", "video_path", "audio_path"}
MODEL_INPUTS = {"ckpt_name", "unet_name", "vae_name", "clip_name", "clip_name1", "clip_name2",
                "lora_name", "control_net_name", "style_model_name"}
SECRET_KEYS = {"api_key", "apikey", "authorization", "auth_token", "password", "access_token"}


def absolute(value, label, *, file=False, directory=False):
    if not isinstance(value, (str, Path)):
        raise ComfyError("Invalid " + label + " path")
    value = str(value)
    if not value.startswith("/") or any(c in value for c in "\0\n\r"):
        raise ComfyError("Invalid " + label + " path")
    path = Path(value)
    if path == Path("/") or ".." in path.parts:
        raise ComfyError("Unsafe " + label + " path")
    if file and not path.is_file() or directory and not path.is_dir():
        raise ComfyError("Missing " + label + " path")
    return path  # Preserve a venv interpreter's symlink, which determines sys.prefix.


def number(config, key, default, minimum, maximum):
    value = config.get(key, default)
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value) or not minimum <= value <= maximum:
        raise ComfyError("Invalid " + key)
    return value


def verify_job_mount(config, job):
    root = absolute(config.get("output_root"), "output root", directory=True).resolve()
    if job == root or not job.is_relative_to(root):
        raise ComfyError("ComfyUI job must be inside the isolated output root")
    with os.scandir(job) as entries:
        next(entries, None)
    try:
        records = json.loads(subprocess.check_output(
            ["findmnt", "-J", "-T", str(job), "-o", "FSTYPE,SOURCE,OPTIONS"], text=True, timeout=10))["filesystems"]
        mount = records[0]
        valid = (len(records) == 1 and mount["fstype"] == "cifs" and
                 mount["source"].rstrip("/") == config["output_share"].rstrip("/") and
                 "rw" in mount["options"].split(","))
    except (OSError, ValueError, KeyError, IndexError, subprocess.SubprocessError):
        raise ComfyError("Cannot verify the creation NAS mount") from None
    if not valid:
        raise ComfyError("Expected writable creation NAS mount is unavailable")


def safe_job_path(job, value):
    if not isinstance(value, str) or not value or any(c in value for c in "\0\n\r\\"):
        raise ComfyError("Invalid graph media path")
    if value.endswith((" [input]", " [output]", " [temp]")):
        value = value.rsplit(" [", 1)[0]
    p = PurePosixPath(value)
    if ".." in p.parts or value.startswith(("http:", "https:", "file:", "data:")):
        raise ComfyError("Graph paths cannot escape the job directory")
    result = Path(value) if p.is_absolute() else job / value
    if not result.resolve().is_relative_to(job):
        raise ComfyError("Graph paths cannot escape the job directory")
    return result


def verify_local_state(path):
    try:
        records = json.loads(subprocess.check_output(
            ["findmnt", "-J", "-T", str(path), "-o", "FSTYPE"], text=True, timeout=10))["filesystems"]
        filesystem = records[0]["fstype"]
    except (OSError, ValueError, KeyError, IndexError, subprocess.SubprocessError):
        raise ComfyError("Cannot verify the private local ComfyUI state directory") from None
    if len(records) != 1 or filesystem in ("cifs", "smb3", "smbfs", "nfs", "nfs4", "9p", "drvfs", "autofs") or filesystem.startswith("fuse"):
        raise ComfyError("ComfyUI user state must be on the local Linux filesystem")


def validate_graph(graph, job):
    if not isinstance(graph, dict) or not graph or len(graph) > 1000:
        raise ComfyError("Expected a nonempty ComfyUI API graph")
    for node_id, node in graph.items():
        if not isinstance(node_id, str) or not re.fullmatch(r"[A-Za-z0-9_.:-]{1,100}", node_id):
            raise ComfyError("Invalid graph node identifier")
        if not isinstance(node, dict) or not isinstance(node.get("class_type"), str) or not isinstance(node.get("inputs"), dict):
            raise ComfyError("Invalid graph node")
        def inspect(value, key=""):
            if key.lower() in SECRET_KEYS:
                raise ComfyError("Credentials are not accepted in generation graphs")
            if isinstance(value, dict):
                for name, item in value.items():
                    if not isinstance(name, str):
                        raise ComfyError("Invalid graph field")
                    inspect(item, name)
            elif isinstance(value, list):
                for item in value:
                    inspect(item)
            elif isinstance(value, str):
                if len(value) > 20000 or "\0" in value or re.search(r"(?:https?|data|file)://|data:[^\s]*;base64,", value, re.I):
                    raise ComfyError("Graphs accept local paths and text, not remote media or inline payloads")
                if key in PATH_INPUTS:
                    safe_job_path(job, value)
                if key in MODEL_INPUTS and (PurePosixPath(value).is_absolute() or ".." in PurePosixPath(value).parts or "\\" in value):
                    raise ComfyError("Model names must be relative to the configured model directories")
            elif value is not None and not isinstance(value, (int, float, bool)):
                raise ComfyError("Graph contains non-JSON data")
        inspect(node["inputs"])
    try:
        if len(json.dumps(graph, allow_nan=False).encode()) > 4 * 1024 * 1024:
            raise ComfyError("Graph exceeds the control-message limit")
    except (ValueError, TypeError, RecursionError):
        raise ComfyError("Graph contains invalid JSON values") from None


def build_command(config, job, user, temp):
    python = absolute(config.get("comfy_python"), "ComfyUI Python", file=True)
    root = absolute(config.get("comfy_root"), "ComfyUI root", directory=True).resolve()
    main = absolute(root / "main.py", "ComfyUI entry point", file=True)
    if not os.access(python, os.X_OK):
        raise ComfyError("ComfyUI Python is not executable")
    paths = config.get("comfy_model_paths")
    paths = [paths] if isinstance(paths, str) else paths
    if not isinstance(paths, list) or not paths:
        raise ComfyError("ComfyUI model path configuration is required")
    paths = [str(absolute(p, "model configuration", file=True)) for p in paths]
    port = number(config, "comfy_port", 8818, 1024, 65535)
    if int(port) != port:
        raise ComfyError("Invalid ComfyUI port")
    custom = config.get("comfy_custom_nodes", [])
    if not isinstance(custom, list) or any(not isinstance(n, str) or not re.fullmatch(r"[A-Za-z0-9_.-]+", n) or "manager" in n.lower() or n in (".", "..") for n in custom):
        raise ComfyError("Invalid custom-node allowlist")
    extra = config.get("comfy_extra_args", [])
    if not isinstance(extra, list) or any(not isinstance(arg, str) or arg not in SAFE_EXTRA_FLAGS for arg in extra):
        raise ComfyError("Unsupported ComfyUI extra argument")
    # Read flags, do not execute an unconfigured startup merely to ask for help.
    try:
        declared = (root / "comfy/cli_args.py").read_text()
    except OSError:
        raise ComfyError("Cannot verify the installed ComfyUI CLI") from None
    flags = FIXED_FLAGS + extra + ["--listen", "--port", "--input-directory", "--output-directory",
                                    "--temp-directory", "--user-directory", "--extra-model-paths-config", "--reserve-vram"]
    if custom:
        flags += ["--whitelist-custom-nodes"]
    if any(flag.startswith("--") and flag not in declared for flag in flags):
        raise ComfyError("Installed ComfyUI does not support the pinned offline runtime flags")
    command = [str(python), "-u", str(main), "--listen", "127.0.0.1", "--port", str(int(port)),
               "--input-directory", str(job), "--output-directory", str(job), "--temp-directory", str(temp),
               "--user-directory", str(user), "--extra-model-paths-config", *paths, *FIXED_FLAGS,
               "--reserve-vram", str(number(config, "comfy_reserve_vram", 3, 0, 24)), *extra]
    if custom:
        command += ["--whitelist-custom-nodes", *custom]
    return command, root, int(port)


@contextmanager
def port_lock(user_root, port):
    path = user_root / ("port-" + str(port) + ".lock")
    fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, "a+") as handle:
        try:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise ComfyError("Another owned ComfyUI stage is already running") from None
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as probe:
            try:
                # Reuse an exited stage's TIME_WAIT port, never an active listener.
                probe.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                probe.bind(("127.0.0.1", port))
            except OSError:
                raise ComfyError("ComfyUI port is occupied; the existing process was left untouched") from None
        yield


def listener_owned(process, port):
    """None: not listening yet. False: another listener. True: our main owns it.

    The bind probe has a race with unrelated programs. Linux socket-inode
    ownership closes that gap before any graph is sent to the port.
    """
    try:
        rows = Path("/proc/net/tcp").read_text().splitlines()[1:]
        inodes = {row.split()[9] for row in rows if row.split()[1] == f"0100007F:{port:04X}" and row.split()[3] == "0A"}
        if not inodes:
            return None
        sockets = set()
        for fd in Path(f"/proc/{process.pid}/fd").iterdir():
            try:
                target = os.readlink(fd)
                if target.startswith("socket:["):
                    sockets.add(target[8:-1])
            except FileNotFoundError:
                pass
        return inodes.issubset(sockets)
    except (OSError, IndexError):
        raise ComfyError("Cannot verify the Linux ComfyUI listener owner") from None


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        raise ComfyError("ComfyUI control requests cannot follow redirects")


def request_json(port, path, log, timeout, payload=None):
    if path != "/system_stats" and path != "/prompt" and not re.fullmatch(r"/history/[A-Za-z0-9_-]{1,128}", path):
        raise ComfyError("Unsupported ComfyUI control endpoint")
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())
    request = urllib.request.Request(f"http://127.0.0.1:{port}" + path,
                                    data=None if payload is None else json.dumps(payload, allow_nan=False).encode(),
                                    headers={"Content-Type": "application/json"})
    try:
        with opener.open(request, timeout=timeout) as response:
            raw = response.read(16 * 1024 * 1024 + 1)
        if len(raw) > 16 * 1024 * 1024:
            raise ComfyError("ComfyUI control response exceeds its size limit")
        value = json.loads(raw)
        if not isinstance(value, dict):
            raise ComfyError("Invalid ComfyUI control response")
        return value
    except urllib.error.HTTPError as error:
        log.write("Control HTTP error " + str(error.code) + ": " + error.read(65536).decode(errors="replace") + "\n")
        log.flush()
        raise ComfyError("ComfyUI control request failed (HTTP " + str(error.code) + "); see the private stage log") from None
    except (ValueError, UnicodeError):
        raise ComfyError("ComfyUI returned invalid JSON") from None


def stop_owned(process, grace):
    # Signal only the session created by this Popen, even if its leader exited.
    try:
        os.killpg(process.pid, signal.SIGTERM)
    except ProcessLookupError:
        pass
    except PermissionError:
        if process.poll() is None:
            raise ComfyError("Cannot stop the owned ComfyUI process") from None
    try:
        process.wait(timeout=grace)
    except subprocess.TimeoutExpired:
        pass
    # A loader subprocess may outlive the main process or ignore SIGTERM.
    try:
        os.killpg(process.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    except PermissionError:
        if process.poll() is None:
            raise ComfyError("Cannot stop the owned ComfyUI process") from None
    try:
        process.wait(timeout=10)
    except subprocess.TimeoutExpired:
        raise ComfyError("The owned ComfyUI process did not stop") from None


def completion(entry, prompt_id, log):
    if not isinstance(entry, dict):
        raise ComfyError("Invalid ComfyUI history entry")
    status = entry.get("status", {})
    if not isinstance(status, dict):
        raise ComfyError("Invalid ComfyUI execution status")
    messages = status.get("messages", [])
    errors = [m for m in messages if (isinstance(m, (list, tuple)) and m and m[0] in ("execution_error", "execution_interrupted")) or
              (isinstance(m, dict) and m.get("type") in ("execution_error", "execution_interrupted"))]
    if entry.get("error") or status.get("error") or status.get("status_str") in ("error", "cancelled", "canceled") or errors:
        log.write("Execution failed: " + json.dumps(status, ensure_ascii=False) + "\n"); log.flush()
        raise ComfyError("ComfyUI generation failed; see the private stage log")
    if "prompt" in entry and isinstance(entry["prompt"], list) and len(entry["prompt"]) > 1 and entry["prompt"][1] != prompt_id:
        raise ComfyError("ComfyUI returned history for another task")
    return status.get("status_str") == "success" and status.get("completed") is True


def run_graph(config, graph, job_directory, stage, timeout=7200):
    """Return the completed history entry, with its server-assigned prompt_id.

    Exceptions expose generic diagnostics; full node errors stay in the job log.
    The caller must already own the GPU lease. This function never stops any
    process that it did not launch and does not fetch/upload media over HTTP.
    """
    if not isinstance(config, dict) or not isinstance(stage, str) or not re.fullmatch(r"[a-z][a-z0-9_-]{0,40}", stage):
        raise ComfyError("Invalid ComfyUI stage configuration")
    timeout = number({"timeout": timeout}, "timeout", 7200, .1, 86400)
    deadline = time.monotonic() + timeout
    job = absolute(job_directory, "job directory", directory=True).resolve()
    verify_job_mount(config, job)
    validate_graph(graph, job)
    state = absolute(config.get("state_root"), "state root", directory=True).resolve()
    user_root = absolute(config.get("comfy_user_directory", state / "comfy-user"), "ComfyUI user directory").resolve()
    output = absolute(config["output_root"], "output root").resolve()
    if user_root.is_relative_to(output) or user_root == state:
        raise ComfyError("ComfyUI user state must use a private local directory")
    user_root.mkdir(parents=True, exist_ok=True, mode=0o700)
    if user_root.stat().st_uid != os.geteuid() or user_root.stat().st_mode & 0o077:
        raise ComfyError("ComfyUI user directory must be private (mode 700)")
    verify_local_state(user_root)
    run_id = stage + "-" + uuid.uuid4().hex
    user = user_root / run_id; user.mkdir(mode=0o700)
    temp = job / ("comfy-temp-" + run_id); temp.mkdir(mode=0o700)
    command, root, port = build_command(config, job, user, temp)
    interval = number(config, "comfy_poll_interval", 1, .02, 10)
    request_timeout = number(config, "comfy_request_timeout", 5, .1, 30)
    # /prompt validates local inputs and model listings synchronously. NAS
    # reads can take longer than status polling; submit once with a separate
    # bounded timeout, never retry an ambiguously accepted POST.
    submit_timeout = number(config, "comfy_submit_timeout", 120, .1, 600)
    startup_deadline = min(deadline, time.monotonic() + number(config, "comfy_startup_timeout", 180, .1, 600))
    # Leave room for the outer worker's ten-second cancellation grace period.
    grace = number(config, "comfy_shutdown_timeout", 5, .1, 60)
    environment = {k: v for k, v in os.environ.items() if k.lower() not in ("http_proxy", "https_proxy", "all_proxy")
                   and not k.upper().endswith(("_API_KEY", "_TOKEN"))}
    environment.update(HF_HUB_OFFLINE="1", TRANSFORMERS_OFFLINE="1", HF_HUB_DISABLE_TELEMETRY="1",
                       DO_NOT_TRACK="1", COMFYUI_DISABLE_PRODUCT_TIPS="1", PYTHONUNBUFFERED="1")
    path = job / ("comfy-" + stage + ".log")
    if path.is_symlink():
        raise ComfyError("Stage log cannot be a symlink")
    with port_lock(user_root, port), os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_APPEND | os.O_NOFOLLOW, 0o600), "a", buffering=1) as log:
        process = None
        try:
            process = subprocess.Popen(command, cwd=root, env=environment, stdin=subprocess.DEVNULL,
                                       stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
            def check():
                if process.poll() is not None:
                    raise ComfyError("The owned ComfyUI process exited; see the private stage log")
                if time.monotonic() >= deadline:
                    raise ComfyError("ComfyUI stage timed out; partial artifacts were preserved")
                owner = listener_owned(process, port)
                if owner is False:
                    raise ComfyError("ComfyUI port belongs to another process; it was left untouched")
                return owner
            def request(path, payload=None, budget=None):
                if check() is not True:
                    raise ComfyError("The owned ComfyUI control listener disappeared")
                return request_json(port, path, log, min(request_timeout if budget is None else budget,
                                                        max(.01, deadline - time.monotonic())), payload)
            while True:
                owner = check()
                if owner is True:
                    try:
                        stats = request("/system_stats")
                        if isinstance(stats.get("system"), dict) and isinstance(stats.get("devices"), list):
                            break
                    except (urllib.error.URLError, TimeoutError, ConnectionError):
                        pass
                if time.monotonic() >= startup_deadline:
                    raise ComfyError("ComfyUI did not become ready; see the private stage log")
                time.sleep(min(interval, max(0, deadline - time.monotonic())))
            response = request("/prompt", {"prompt": graph, "client_id": str(uuid.uuid4())}, budget=submit_timeout)
            prompt_id = response.get("prompt_id")
            if response.get("error") or not isinstance(prompt_id, str) or not re.fullmatch(r"[A-Za-z0-9_-]{1,128}", prompt_id):
                log.write("Prompt rejected: " + json.dumps(response, ensure_ascii=False) + "\n")
                raise ComfyError("ComfyUI did not accept the stage graph; see the private stage log")
            log.write("Accepted prompt_id=" + prompt_id + "\n")
            while True:
                try:
                    history = request("/history/" + prompt_id)
                except (urllib.error.URLError, TimeoutError, ConnectionError):
                    # History is read-only. A transient transport delay should
                    # not discard a running GPU stage or submit a duplicate.
                    check()
                    time.sleep(min(interval, max(0, deadline - time.monotonic())))
                    continue
                entry = history.get(prompt_id)
                if entry is not None and completion(entry, prompt_id, log):
                    return {**entry, "prompt_id": prompt_id}
                time.sleep(min(interval, max(0, deadline - time.monotonic())))
        except (OSError, ValueError) as error:
            log.write("Control failure: " + type(error).__name__ + "\n"); log.flush()
            raise ComfyError("ComfyUI control connection failed; see the private stage log") from None
        finally:
            if process is not None:
                stop_owned(process, grace)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    run = sub.add_parser("run")
    for arg in ("config", "graph", "job-directory", "stage"):
        run.add_argument("--" + arg, required=True)
    run.add_argument("--timeout", type=float, default=7200)
    args = parser.parse_args(argv)
    cancelling = False
    def cancelled(_signum, _frame):
        nonlocal cancelling
        if not cancelling:
            cancelling = True
            raise ComfyError("ComfyUI stage was interrupted; partial artifacts were preserved")
    signal.signal(signal.SIGTERM, cancelled)
    signal.signal(signal.SIGINT, cancelled)
    try:
        config_path = absolute(args.config, "configuration", file=True)
        graph_path = absolute(args.graph, "graph", file=True)
        if config_path.stat().st_size > 1024 * 1024 or graph_path.stat().st_size > 4 * 1024 * 1024:
            raise ComfyError("Control file exceeds its size limit")
        config = json.loads(config_path.read_text())
        graph = json.loads(graph_path.read_text())
        history = run_graph(config, graph, args.job_directory, args.stage, args.timeout)
        print(json.dumps(history, ensure_ascii=False))
        return 0
    except ComfyError as error:
        print(str(error), file=sys.stderr)
    except Exception as error:
        # Do not expose config contents, graph text, HTTP responses or credentials.
        print("ComfyUI stage failed (" + type(error).__name__ + "); see the private stage log", file=sys.stderr)
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
