"""Explicit ordered clips for the English cartoon recipe. Control traffic is JSON."""
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import uuid

from creation import DIRECTED_TEMPLATE, check_mount, read_json, within
from creation_sources import safe_relative_path, validate_probed_range
from creation_source_workflow import (
    SourceWorkflow, SourceWorkflowError, fingerprint, read_probe,
    verify_mount, video_settings,
)


def sample_digest(path, size):
    with path.open("rb") as src:
        content = src.read(65536)
        if size > 65536:
            src.seek(max(65536, size - 65536))
            content += src.read(65536)
    return hashlib.sha256(content).hexdigest()


def normalize_id(value):
    try:
        return uuid.UUID(value).hex
    except (ValueError, TypeError, AttributeError):
        raise ValueError("制作请求编号无效。") from None


def validate_request(req):
    if not isinstance(req, dict) or set(req) != {
        "requestID", "libraryID", "inputs", "protocolVersion", "workflowID", "outputFolder"
    } or req["protocolVersion"] != 2 or req["workflowID"] != "children.scene-english":
        raise ValueError("制作协议或工作流版本不兼容。")
    normalize_id(req["requestID"])
    if not isinstance(req["libraryID"], str) or not 1 <= len(req["libraryID"]) <= 160:
        raise ValueError("缺少资料库标识。")
    if not isinstance(req["outputFolder"], str) or not re.fullmatch(r"[\w -]{0,60}", req["outputFolder"]):
        raise ValueError("作品目录名只能包含文字、数字、空格、横线和下划线。")
    if not isinstance(req["inputs"], list) or not 1 <= len(req["inputs"]) <= 4:
        raise ValueError("请选择一至四个视频片段。")
    for item in req["inputs"]:
        if not isinstance(item, dict) or set(item) != {
            "sourceID", "assetID", "versionID", "relativePath", "byteSize",
            "modifiedAtMS", "startMS", "endMS", "sampleDigest"
        }:
            raise ValueError("片段引用不完整。")
        if any(not isinstance(item[k], str) or not 1 <= len(item[k]) <= 160
               for k in ("sourceID", "assetID", "versionID")):
            raise ValueError("片段标识无效。")
        safe_relative_path(item["relativePath"])
        if (not isinstance(item["sampleDigest"], str) or not re.fullmatch(r"[0-9a-f]{64}", item["sampleDigest"])
            or any(type(item[k]) is not int or item[k] < 0 for k in ("byteSize", "startMS", "endMS", "modifiedAtMS"))
            or not 500 <= item["endMS"] - item["startMS"] <= 15000):
            raise ValueError("选段长度需为 0.5 至 15 秒，并绑定原件版本。")
    return hashlib.sha256(json.dumps(req, ensure_ascii=False, separators=(",", ":"), sort_keys=True).encode()).hexdigest()


def inspect_input(config, item):
    binding = config.get("directed_sources", {}).get(item["sourceID"])
    if not isinstance(binding, dict) or not all(isinstance(binding.get(k), str) for k in ("source_root", "source_share")):
        raise ValueError("制作节点尚未绑定所选来源。")
    c = dict(config, **{k: binding[k] for k in ("source_root", "source_share")})
    root = Path(c["source_root"])
    if not root.is_absolute() or root.is_symlink() or not root.is_dir():
        raise ValueError("制作节点的来源目录不可用。")
    verify_mount(root, [c["source_share"]], readonly=True)
    path = root
    for component in safe_relative_path(item["relativePath"]).split("/"):
        path = path / component
        if path.is_symlink():
            raise ValueError("原片位置包含符号链接。")
    if not path.resolve(strict=True).is_relative_to(root.resolve()) or not path.is_file():
        raise ValueError("已选原片不可读。")
    stat = path.stat()
    if (stat.st_size != item["byteSize"] or stat.st_mtime_ns // 1000000 != item["modifiedAtMS"]
            or sample_digest(path, stat.st_size) != item["sampleDigest"]):
        raise ValueError("所选素材版本已变化，请更新资料库并重新选择。")
    probe = read_probe(c, path)
    videos = [s for s in probe.get("streams", []) if s.get("codec_type") == "video"
              and not s.get("disposition", {}).get("attached_pic")]
    if not videos:
        raise ValueError("所选文件没有可用的视频轨道。")
    candidate = {"relative_path": item["relativePath"], "asset_id": item["assetID"], "topic": "家庭生活",
                 "video_stream_index": videos[0]["index"], "source_duration_ms": item["endMS"],
                 "start_ms": item["startMS"], "end_ms": item["endMS"], "fingerprint": fingerprint(path)}
    validate_probed_range(candidate, probe, minimum_ms=500, maximum_ms=15000)
    if path.stat().st_mtime_ns != stat.st_mtime_ns or path.stat().st_size != stat.st_size:
        raise ValueError("核对期间原片发生变化。")
    return c, candidate


def control(worker, action, req):
    if action == "history":
        records = []
        for path in worker.state_root.glob("*.json"):
            if not re.fullmatch(r"[0-9a-f]{32}\.json", path.name) or path.stat().st_size > 2097152:
                continue
            state = read_json(path)
            if state.get("id") != path.stem or not state.get("final_video_relative_path") or state.get("state") != "succeeded":
                continue
            records.append({key: state.get(key) for key in (
                "id", "state", "theme", "template_id", "final_video_relative_path", "created_at"
            )})
        return sorted(records, key=lambda r: r["created_at"] or "", reverse=True)[:100]
    if action == "capabilities":
        return {"protocolVersion": 2, "workflowID": "children.scene-english",
                "sourceIDs": sorted(worker.config.get("directed_sources", {})),
                "minimumMS": 500, "maximumMS": 15000, "maximumInputs": 4,
                "shotDurationSeconds": float(video_settings(worker.config)[4])}
    if action in ("lookup_request", "status_by_id"):
        field = "requestID" if action == "lookup_request" else "jobID"
        job = normalize_id(req.get(field))
        path = worker.state_root / (job + ".json")
        if not path.exists():
            return {"found": False}
        record = read_json(path)
        if action == "lookup_request" and normalize_id(record.get("request_id")) != job:
            raise ValueError("请求归属不一致。")
        return record
    digest = validate_request(req)
    job = normalize_id(req["requestID"])
    if action == "submit_directed":
        existing = worker.state_root / (job + ".json")
        if existing.exists():
            record = read_json(existing)
            if record.get("request_digest") != digest:
                raise ValueError("同一个请求编号已经绑定其他制作内容。")
            return record
    for item in req["inputs"]:
        inspect_input(worker.config, item)
    check_mount(worker.output, worker.config["output_share"])
    if action == "prepare_inputs":
        return {"prepared": True, "digest": digest, "count": len(req["inputs"])}
    if action != "submit_directed":
        raise ValueError("无法识别的制作操作。")
    return worker.enqueue("儿童场景英语", DIRECTED_TEMPLATE, selection_mode="directed",
                          request_id=req["requestID"], request_digest=digest, directed_request=req)


def execute_directed(worker, lease):
    req = worker.state["directed_request"]
    if validate_request(req) != worker.state["request_digest"]:
        raise SourceWorkflowError("提交清单校验失败。")
    lease.assert_idle()
    worker.save(state="running", stage="preparing", worker_pid=os.getpid(), progress=.03,
                message="正在核对所选原片的版本与时间范围。")
    prepared = []
    sources = []
    for number, item in enumerate(req["inputs"], 1):
        c, candidate = inspect_input(worker.config, item)
        workflow = SourceWorkflow(worker)
        workflow.c = c
        workflow.directory = workflow.directory / ("input-" + str(number))
        workflow.directory.mkdir(exist_ok=False)
        _, control_path, checks = workflow.prepare_candidate(candidate, number, directed=True)
        verdict = workflow.review(candidate, checks)
        if not verdict["accepted"]:
            raise SourceWorkflowError(f"第 {number} 个选段未通过场景核对。"+verdict["reason"])
        source = {"asset_id": item["assetID"], "asset_name": Path(item["relativePath"]).name,
                  "source_id": item["sourceID"], "version_id": item["versionID"], "relative_path": item["relativePath"],
                  "start_ms": item["startMS"], "end_ms": item["endMS"],
                  "reason": verdict["reason"], "coverage_note": verdict["coverage_note"]}
        worker.save(source=source, stage="planning", message=f"正在为第 {number} 个选段准备英语台词。")
        workflow.publish_source(control_path)
        sources.append(dict(worker.state["source"]))
        workflow.plan(candidate, verdict)
        prepared.append((workflow, worker.state["shots"][0], worker.state["video_prompt"]))
    lease.acquire()
    shots = []
    worker.save(stage="stylizing", sources=sources, source=sources[0],
                understanding_model_suspended=lease.suspended)
    for number, (workflow, shot, prompt) in enumerate(prepared, 1):
        shot.update(input_index=number-1, same_source_replay=False)
        worker.save(stage="stylizing", progress=.30 + .45 * (number-1)/len(prepared), shots=[shot],
                    video_prompt=prompt, message=f"正在绘制第 {number} 个选段。")
        workflow.generate()
        shots.append(shot)
    worker.save(shots=shots, narration_note="每个镜头依次取自手选片段，旁白为新编学习用语。")
    prepared[0][0].voice_and_compose()
    rendered = within(worker.output, worker.state["final_video_relative_path"], worker.state["id"], must_exist=True)
    digest = hashlib.sha256()
    with rendered.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    worker.save(final_video_sha256=digest.hexdigest())
    if req["outputFolder"]:
        directory = worker.output / "exports" / req["outputFolder"]
        if any(path.is_symlink() for path in (worker.output/"exports", directory)):
            raise SourceWorkflowError("作品目录不能使用符号链接。")
        directory.mkdir(parents=True, exist_ok=True)
        dest = directory / (worker.state["id"]+".mp4")
        # Publish via an exclusive temporary file then a rename within the chosen directory.
        tmp = dest.with_suffix(".partial")
        with rendered.open("rb") as src, tmp.open("xb") as out:
            shutil.copyfileobj(src, out)
            out.flush()
            os.fsync(out.fileno())
        os.replace(tmp, dest)
        worker.save(final_video_relative_path=str(dest.relative_to(worker.output)))
