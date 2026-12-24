#!/usr/bin/env python3
"""Explicit, bounded photo descriptions. The SSH protocol only carries JSON.

The worker's private config owns all paths, UNC bindings and the local model.
The command line never contains a photo name, model prompt or credential.
"""
import argparse
import contextlib
import fcntl
import importlib.util
import ipaddress
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import stat
import subprocess
import sys
import time
import urllib.parse
import urllib.request
import uuid

import picture_enrichment as pictures


class RequestError(Exception):
    """Only fixed, user-facing text may escape the worker."""


def require(ok, message="照片批次格式无效，请重新选择照片。"):
    if not ok:
        raise RequestError(message)


def label(value, limit=128):
    return (isinstance(value, str) and 0 < len(value) <= limit and
            not re.search(r"[\x00-\x1f\x7f\ud800-\udfff]", value) and len(value.encode()) <= limit)


def job_key(value):
    require(label(value, 36) and re.fullmatch(r"[0-9a-fA-F-]{36}", value))
    try:
        key = str(uuid.UUID(value))
    except ValueError:
        raise RequestError("批次编号无效。") from None
    require(value.lower() == key)
    return key


def load_json(stream):
    raw = stream.read(256 * 1024 + 1)
    require(len(raw) <= 256 * 1024, "批次清单过大，请减少照片数量。")
    obj = json.loads(raw)
    require(isinstance(obj, dict))
    return obj


def read_json(path):
    with path.open("rb") as stream:
        return load_json(stream)


def validate_config(cfg):
    message = "照片分析节点配置无效，请检查本机路径和来源映射。"
    require(label(cfg["libraryID"]) and label(cfg["model"]), message)
    require(cfg.get("backend", "llama.cpp") in ("llama.cpp", "vllm"), "照片分析节点的推理后端配置无效。")
    require(isinstance(cfg["roots"], dict) and isinstance(cfg["mounts"], dict), message)
    for name in ["stateRoot", "lease", "holdPath", "pausePath", "powerPath"]:
        if name == "powerPath" and not cfg.get(name):
            continue
        path = Path(cfg[name])
        require(path.is_absolute() and path != Path("/") and ".." not in path.parts, message)
        require(not path.is_relative_to("/mnt"), message)
        require(not any(path.is_relative_to(root) for root in cfg["roots"].values()), message)
    for source, root in cfg["roots"].items():
        require(label(source) and Path(root).is_absolute() and ".." not in Path(root).parts, message)
        mount = cfg["mounts"].get(source)
        require(isinstance(mount, str) and mount.startswith("//") and len(mount.split("/")) >= 4, message)


def validate_context(context):
    require(isinstance(context, dict) and set(context) <= {"people", "place"})
    require(len(json.dumps(context, ensure_ascii=False, allow_nan=False).encode()) <= 8192)
    if "place" in context:
        place = context["place"]
        require(isinstance(place, dict) and set(place) == {"displayName", "precision"})
        require(label(place["displayName"], 1024) and label(place["precision"]))
    people = context.get("people", [])
    require(isinstance(people, list))
    for person in people:
        require(isinstance(person, dict) and set(person) == {"personID", "name", "bbox"})
        require(label(person["personID"]) and label(person["name"], 512))
        box = person["bbox"]
        require(isinstance(box, list) and len(box) == 4)
        require(all(type(n) in (int, float) and 0 <= n <= 1 for n in box))
        x, y, w, h = box
        require(w > 0 and h > 0 and x + w <= 1.00001 and y + h <= 1.00001)


def validate(cfg, req, action):
    require(req["libraryID"] == cfg["libraryID"], "算力节点未绑定当前资料库。")
    key = job_key(req["jobID"])
    fields = {"jobID", "libraryID"}
    if action in ("status", "stop"):
        require(set(req) == fields)
        return key
    require(set(req) == fields | {"items"})
    items = req["items"]
    require(isinstance(items, list) and 1 <= len(items) <= 20, "每批请选择 1 至 20 张照片。")
    for item in items:
        require(item["sourceID"] in cfg["roots"], "该来源未配置算力节点的只读 NAS 映射。")
        if action == "check":
            require(set(item) == {"sourceID"})
            continue
        require(set(item) <= {"assetID", "versionID", "sourceID", "kind", "relativePath",
                              "byteSize", "modifiedAtMS", "sampleDigest", "context"})
        require(item["kind"] == "image" and label(item["assetID"]) and label(item["versionID"]))
        require(type(item["byteSize"]) is int and item["byteSize"] > 0 and type(item["modifiedAtMS"]) is int)
        require(re.fullmatch("[a-f0-9]{64}", item["sampleDigest"]))
        path = item["relativePath"]
        require(label(path, 4096) and "\\" not in path and not any(p in ("", ".", "..") for p in path.split("/")))
        validate_context(item.get("context", {}))
    if action != "check":
        for field in ("assetID", "versionID"):
            require(len({item[field] for item in items}) == len(items), "批次中存在重复照片。")
    return key


def description_recipe(cfg):
    return pictures.VLLM_DESCRIPTION_RECIPE if cfg.get("backend") == "vllm" else pictures.DESCRIPTION_RECIPE


def snapshot(req, cfg, state, issues=()):
    return dict(jobID=req["jobID"], libraryID=cfg["libraryID"], model=cfg["model"],
                recipeVersion=description_recipe(cfg), state=state, results=[], issues=list(issues))


def verify_mount(cfg, source):
    # Never resolve/stat a root until its exact mount and server have been verified.
    # In particular an old, still mounted SMB address may now be another device.
    root = str(Path(cfg["roots"][source]))
    expected = cfg["mounts"][source]
    rows = []
    for line in Path("/proc/mounts").read_text().splitlines():
        device, target, kind, options = line.split()[:4]
        device, target = [re.sub(r"\\([0-7]{3})", lambda m: chr(int(m[1], 8)), s) for s in (device, target)]
        if target == root and kind != "autofs":
            rows.append((device, kind, set(options.split(","))))
    if not rows:
        raise RequestError("算力节点未挂载该照片来源，请先连接 NAS。")
    if len(rows) != 1 or rows[0][0] != expected:
        raise RequestError("NAS 挂载地址与已核验的共享不一致，请先修复挂载。")
    _, kind, options = rows[0]
    if kind != "cifs" or "ro" not in options or "rw" in options:
        raise RequestError("照片来源必须使用只读的 SMB 挂载。")
    host = expected.split("/")[2]
    try:
        address = ipaddress.ip_address(host)
    except ValueError:
        return  # A configured hostname was checked against the UNC above.
    if any(opt.startswith("addr=") and opt[5:] != str(address) for opt in options):
        raise RequestError("算力节点实际连接的 NAS 地址与配置不一致。")


def model_ready(cfg):
    url = urllib.parse.urlsplit(cfg["endpoint"])
    if (url.scheme not in ("http", "https") or url.path not in ("", "/") or
            url.query or url.fragment or url.username is not None or
            not ipaddress.ip_address(url.hostname).is_loopback):
        return False
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), pictures.NoRedirect())
    with opener.open(cfg["endpoint"].rstrip("/") + "/v1/models", timeout=3) as response:
        models = load_json(response)["data"]
    return any(row["id"] == cfg["model"] for row in models)


@contextlib.contextmanager
def locked(path, *, existing=False):
    # An incorrect GPU lease must never quietly create another lock namespace.
    mode = os.O_RDONLY if existing else os.O_RDWR | os.O_CREAT
    with os.fdopen(os.open(path, mode | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600),
                   "rb" if existing else "rb+") as handle:
        require(stat.S_ISREG(os.fstat(handle.fileno()).st_mode), "任务锁配置无效。")
        fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        yield


def flags(cfg):
    reasons = []
    for key, message in (("holdPath", "画面描述已暂停，待人物核对完成后再恢复。"),
                         ("pausePath", "算力节点正在为创作任务暂停照片分析。")):
        try:
            Path(cfg[key]).lstat()
            reasons.append(message)
        except FileNotFoundError:
            pass
    return reasons


def preflight(cfg, items, *, readonly=True):
    issues = flags(cfg)
    for source in dict.fromkeys(item["sourceID"] for item in items):
        try:
            verify_mount(cfg, source)
        except RequestError as error:
            if str(error) not in issues:
                issues.append(str(error))
        except OSError:
            issues.append("无法核对算力节点的挂载表。")
    try:
        with locked(Path(cfg["lease"]), existing=True):
            pass
    except BlockingIOError:
        issues.append("其他任务正在使用 GPU，请稍后重试。")
    except (OSError, RequestError):
        issues.append("无法访问共享 GPU 任务锁。")
    try:
        if not model_ready(cfg):
            issues.append("本机视觉模型与配置不符，请检查服务地址与模型名称。")
    except Exception:
        issues.append("算力节点的本机视觉模型尚未就绪，请先启动模型服务。")
    if not shutil.which("tmux"):
        issues.append("算力节点缺少 tmux，无法托管批次。")
    if cfg.get("powerPath") and not (Path(cfg["powerPath"]) / "creation_power.py").is_file():
        issues.append("算力节点缺少配置的防休眠组件。")
    active = Path(cfg["stateRoot"]) / "active.json"
    if active.exists() and current(active.parent / job_key(read_json(active)["jobID"]),
                                   readonly=readonly)["state"] == "running":
        issues.append("已有照片批次运行中，请稍后重试。")
    return issues


def awake(cfg):
    if not cfg.get("powerPath"):
        return contextlib.nullcontext()
    spec = importlib.util.spec_from_file_location("creation_power", Path(cfg["powerPath"]) / "creation_power.py")
    power = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(power)
    return power.WindowsAwake({"keep_windows_awake": True})


def describe(cfg, item):
    def verified():
        verify_mount(cfg, item["sourceID"])
        return pictures.source_path(item, cfg["roots"])

    try:
        image, _ = pictures.describe(verified())
    except (ValueError, OSError):
        return {"error": "原图已变化或无法解码，请核对来源并重新登记。"}
    try:
        with locked(Path(cfg["lease"]), existing=True):
            reasons = flags(cfg)
            if reasons:
                raise RequestError(reasons[0])
            if not model_ready(cfg):
                raise RequestError("视觉模型已切换，请检查后重试。")
            content, _ = pictures.infer_description(image, cfg["endpoint"], cfg["model"], item.get("context"),
                                                    backend=cfg.get("backend", "llama.cpp"))
    except BlockingIOError:
        raise RequestError("GPU 已被其他任务占用，请稍后补充剩余照片。") from None
    except OSError:
        raise RequestError("GPU 任务锁或视觉模型不可用，请检查算力节点。") from None
    except RequestError:
        raise
    except Exception:
        return {"error": "视觉模型未返回有效的画面描述。"}
    try:
        verified()
    except (ValueError, OSError):
        return {"error": "分析期间原图已变化，本次结果未采用。"}
    text = content["description"].strip()
    if (text in ("", "尚未运行该提取器", "尚未生成内容摘要") or
            re.search(r"[\x00-\x08\x0b\x0c\x0e-\x1f\ud800-\udfff]", text) or len(text.encode()) > 2048):
        return {"error": "模型返回的画面描述为空或过长。"}
    return {"description": text}


def process(cfg, folder):
    # Lock ownership, not a persisted PID, determines whether a job survived.
    with locked(folder / "worker.lock"):
        status = folder / "status.json"
        result = read_json(status)
        if result["state"] != "running":
            return
        try:
            req = read_json(folder / "request.json")
            require(validate(cfg, req, "start") == folder.name and result["model"] == cfg["model"])
            require(result["recipeVersion"] == description_recipe(cfg), "照片描述配方已更新，请重新检查。")
            with awake(cfg):
                for item in req["items"][len(result["results"]):]:
                    if (folder / "stop").exists():
                        result["state"] = "stopped"
                        break
                    reasons = flags(cfg)
                    if reasons:
                        result.update(state="blocked", issues=reasons)
                        break
                    row = describe(cfg, item)
                    result["results"].append(dict(assetID=item["assetID"], versionID=item["versionID"], **row))
                    pictures.write(status, result)
                else:
                    result["state"] = "complete"
        except RequestError as error:
            result.update(state="blocked", issues=[str(error)])
        except Exception:
            result.update(state="failed", issues=["批次执行中断，请核对节点环境后补充剩余照片。"])
        pictures.write(status, result)


def current(folder, *, stop=False, readonly=False, library=None):
    status = folder / "status.json"
    require(status.is_file(), "未找到该照片批次，请重新检查节点。")
    result = read_json(status)
    require(job_key(result["jobID"]) == folder.name and
            (library is None or result["libraryID"] == library), "批次不属于当前资料库。")
    if result["state"] == "running":
        if stop:
            (folder / "stop").touch(mode=0o600)
        if time.time() - status.stat().st_mtime > 30:
            try:
                with locked(folder / "worker.lock", existing=True):
                    result = read_json(status)
                    if result["state"] == "running":
                        result.update(state="failed", issues=["后台任务已中断，已完成的描述仍可保留。"])
                        if not readonly:
                            pictures.write(status, result)
            except BlockingIOError:
                pass
    return result


def dispatch(cfg, req, action, config_file):
    validate_config(cfg)
    key = validate(cfg, req, action)
    root = Path(cfg["stateRoot"])
    folder = root / key
    if action in ("status", "stop"):
        return current(folder, stop=action == "stop", library=cfg["libraryID"])
    if action == "check":
        issues = preflight(cfg, req["items"])
        return snapshot(req, cfg, "blocked" if issues else "ready", issues)

    root.mkdir(mode=0o700, parents=True, exist_ok=True)
    with locked(root / "launch.lock"):
        if folder.exists():
            require(read_json(folder / "request.json") == req, "批次编号已用于另一份清单，请重新检查。")
            return current(folder, library=cfg["libraryID"])
        issues = preflight(cfg, req["items"], readonly=False)
        if issues:
            return snapshot(req, cfg, "blocked", issues)
        folder.mkdir(mode=0o700)
        (folder / "worker.lock").touch(mode=0o600)
        result = snapshot(req, cfg, "running")
        pictures.write(folder / "request.json", req)
        pictures.write(folder / "status.json", result)
        pictures.write(root / "active.json", {"jobID": key})
        command = [sys.executable, str(Path(__file__).resolve()), "--config", str(config_file.resolve()),
                   "_run", "--job", key]
        try:
            subprocess.run(["tmux", "new-session", "-d", "-s", "xmh-photo-" + key,
                            "-n", "descriptions", "exec " + shlex.join(command)],
                           check=True, timeout=8, stdin=subprocess.DEVNULL,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        except (OSError, subprocess.CalledProcessError, subprocess.TimeoutExpired):
            # A timeout can race an already-launched child. Never replace its checkpoint.
            try:
                with locked(folder / "worker.lock"):
                    result = read_json(folder / "status.json")
                    if result["state"] == "running":
                        result.update(state="failed", issues=["未能启动照片批次，请检查 tmux。"])
                        pictures.write(folder / "status.json", result)
            except BlockingIOError:
                pass
        return current(folder, library=cfg["libraryID"])


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser()
    parser.add_argument("--config", required=True, type=Path)
    parser.add_argument("action", choices=["check", "start", "status", "stop", "_run"])
    parser.add_argument("--job")
    args = parser.parse_args()
    req, cfg = {}, {}
    try:
        cfg = read_json(args.config)
        if args.action == "_run":
            validate_config(cfg)
            process(cfg, Path(cfg["stateRoot"]) / job_key(args.job))
            return
        req = load_json(sys.stdin.buffer)
        result = dispatch(cfg, req, args.action, args.config)
    except Exception as error:
        reason = str(error) if isinstance(error, RequestError) else "请检查照片分析节点的配置、权限和批次清单。"
        result = snapshot({"jobID": req.get("jobID") if label(req.get("jobID")) else ""},
                          {"libraryID": cfg.get("libraryID", ""), "model": cfg.get("model", ""),
                           "backend": cfg.get("backend")},
                          "blocked", [reason])
    print(json.dumps(result, ensure_ascii=False, allow_nan=False))


if __name__ == "__main__":
    main()
