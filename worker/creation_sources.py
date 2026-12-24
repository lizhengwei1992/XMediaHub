"""Conservative, text-only proposals from sampled visual analysis.

This module does not open media, call models, or treat ASR/summary text as visual
evidence. A proposal is not a suitability or continuous-action verification.
The caller must verify the source fingerprint, mount, resolved path and actual
clip before generation. All times are milliseconds relative to the source's
format start, matching the analysis worker's input ``ffmpeg -ss`` convention.
"""
import copy
from fractions import Fraction
import hashlib
import json
import math
import random
import re
import unicodedata


FORMAT = "xmediahub.analysis.v2"
MIN_CLIP_MS = 3000
MAX_CLIP_MS = 6000
_EXTENSIONS = {"mp4", "mov", "m4v", "mkv", "webm", "avi"}
_CHILD = re.compile(r"幼童|幼儿(?!园|教育)|小孩|孩子|小朋友|女童|男童|女孩|男孩|"
                    r"儿童(?!椅|座|高脚|绘本|读物|玩具|识字|涂色|自行车|滑板车|游乐|公园|设施)|"
                    r"\b(?:child|children|toddler|little girl|little boy)\b", re.I)
_NEGATION = re.compile(r"(?:无(?:明显|显著|严重|任何)?|未见(?:明显|显著)?|没有(?:出现|明显|显著|严重)?|"
                       r"不存在(?:明显|显著)?|不(?:存在|明显)?|not(?: visibly)?|no(?: visible| obvious)?)(?:的|地)?\s*$", re.I)
_BAD_QUALITY = (
    "光线较暗", "光线昏暗", "昏暗", "曝光不足", "严重欠曝", "过曝", "模糊", "虚焦", "遮挡",
    "出画", "被挡", "眩光", "low light", "dark scene", "dim light", "blurry", "blurred", "occluded",
    "out of focus", "overexposed", "underexposed", "out of frame",
)
_COMPLEX_MOTION = (
    "高速", "快速移动", "快速运动", "剧烈晃动", "强烈晃动", "大幅晃动", "镜头转动", "骑行",
    "骑车", "车流", "行驶", "跳跃", "奔跑", "追逐", "挥舞", "转圈", "翻滚", "镜头切换", "画面切换",
    "快速剪切", "密集人群", "拥挤", "high speed", "fast motion", "camera shake", "camera pan",
    "cycling", "riding", "running", "jumping", "chasing", "crowded", "scene cut", "fast cut",
)
# Each topic needs visible subject/object evidence AND an appropriate action.
# Generic holding alone cannot make an unrelated scene into an English lesson.
_TOPICS = (
    ("bubbles", 86, ("泡泡", "吹泡器", "bubble"), ("吹", "泡泡棒", "泡泡瓶", "触碰", "玩", "blow", "wand", "play")),
    ("toy_car", 84, ("玩具车", "玩具卡车", "玩具火车", "工程车玩具", "工程车", "toy car", "toy truck"), ("玩", "推", "手持", "拿", "操作", "play", "push", "hold")),
    ("drawing", 84, ("画笔", "马克笔", "蜡笔", "彩色笔", "涂色", "画画", "crayon", "marker", "drawing", "coloring"), ("涂色", "画画", "绘画", "握笔", "拿取画笔", "draw", "drawing", "color", "coloring")),
    ("water", 80, ("水杯", "杯子", "喝水", "饮水", "吸管杯", "cup", "water bottle"), ("喝", "饮水", "饮用", "扶", "拿杯", "捧杯", "持杯", "手持水杯", "drink", "drinking", "holding a cup", "holding the cup", "holding a water bottle")),
    ("snack", 80, ("饼干", "面包", "水果", "苹果", "香蕉", "cookie", "biscuit", "apple", "banana", "bread"), ("吃", "进食", "手持食物", "手持饼干", "拿", "eat", "eating", "hold", "holding")),
    ("ball", 81, ("皮球", "足球", "篮球", "一个球", "ball"), ("滚球", "传球", "玩球", "拍球", "踢球", "手持", "roll", "rolling", "pass", "play", "hold")),
    ("greeting", 82, ("挥手", "招手", "打招呼", "wave", "waving"), ("挥手", "招手", "打招呼", "wave", "waving")),
    ("reading", 78, ("绘本", "图画书", "读书", "storybook", "picture book"), ("阅读", "看书", "翻书", "指认", "read", "reading", "turning pages")),
    ("walking", 74, ("牵手", "手牵手", "散步", "慢走", "holding hands", "walking together"), ("走", "散步", "walk", "walking")),
)


def safe_relative_path(path):
    """Return a plain POSIX relative path; never normalize away traversal.

    This is lexical validation, not symlink/root validation. The caller must
    still resolve the joined source path inside its authorized mount.
    """
    if not isinstance(path, str) or not path or len(path) > 4096:
        raise ValueError("Invalid relative source path")
    if path.startswith(("/", "~")) or "\\" in path or ":" in path:
        raise ValueError("Absolute or ambiguous source path refused")
    if any(unicodedata.category(c).startswith("C") for c in path):
        raise ValueError("Control characters in source path")
    if any(part in ("", ".", "..") for part in path.split("/")):
        raise ValueError("Source path traversal or empty component refused")
    if re.search(r"%(?:2e|2f|5c)", path, flags=re.I):
        raise ValueError("Encoded path separators/dots refused")
    return path


def _integer(value, minimum=0):
    return isinstance(value, int) and not isinstance(value, bool) and minimum <= value < 10**12


def _identity(value):
    return isinstance(value, str) and 0 < len(value) <= 256 and not any(unicodedata.category(c).startswith("C") for c in value)


def _strings(value):
    return value if isinstance(value, list) and all(isinstance(x, str) for x in value) else []


def _affirmed(text, term):
    pattern = re.escape(term)
    if term.isascii():
        pattern = r"\b" + pattern + r"\b"
    return any(not _NEGATION.search(text[max(0, m.start()-24):m.start()])
               for m in re.finditer(pattern, text, flags=re.I))


def _has_child(text):
    for match in _CHILD.finditer(text):
        if _NEGATION.search(text[max(0, match.start()-24):match.start()]):
            continue
        # Avoid claims based only on a child's picture/toy or a distant crowd.
        prefix = text[max(0, match.start()-10):match.start()]
        if re.search(r"(?:画中|图案中的|卡通|远处的|distant\s+|cartoon\s+)$", prefix, re.I):
            continue
        suffix = text[match.end():match.end()+30]
        if re.match(r"(?:['’]s?)?\s+(?:chair|seat|book|toy|playground|bicycle)\b", suffix, re.I):
            continue
        return True
    return False


def _topic(description, actions, quality):
    visual = description + "。" + "。".join(actions)
    if not _has_child(description):
        return None
    if any(_affirmed(visual + "。" + "。".join(quality), term) for term in _BAD_QUALITY + _COMPLEX_MOTION):
        return None
    matched = []
    for name, base, objects, verbs in _TOPICS:
        if any(_affirmed(visual, noun) for noun in objects) and any(_affirmed(visual, verb) for verb in verbs):
            score = base
            if any(_affirmed("。".join(actions), verb) for verb in verbs):
                score += 5
            if any(_affirmed(visual + "。" + "。".join(quality), term) for term in ("光线明亮", "光线充足", "画面清晰", "镜头稳定", "well lit", "clear image", "steady camera")):
                score += 4
            if any(_affirmed(visual, term) for term in ("多人", "多名", "人群", "several people")):
                score -= 5
            if any(_affirmed("。".join(quality), term) for term in ("广角畸变", "wide-angle distortion")):
                score -= 3
            if any(_affirmed("。".join(quality), term) for term in ("略偏暗", "光线偏暗", "slightly dim")):
                score -= 4
            matched.append((name, score))
    return max(matched, key=lambda item: item[1]) if matched else None


def _recorded_video_bounds(asset, duration, index):
    """Use recorded video timing to avoid proposing an audio-only tail.

    Incomplete historical timing may still produce a proposal; fresh ffprobe
    verification remains mandatory. Invalid known timing is never used.
    """
    records = asset.get("streams")
    if not isinstance(records, list):
        return 0, duration
    matches = [x for x in records if isinstance(x, dict) and x.get("index") == index]
    if len(matches) != 1:
        return None
    video = matches[0]
    disposition = video.get("disposition", {})
    if video.get("codec_type") != "video" or not isinstance(disposition, dict) or disposition.get("attached_pic", 0) not in (0, "0", False):
        return None
    if video.get("duration") in (None, "N/A"):
        return 0, duration
    try:
        span = _fraction(video["duration"], "recorded video duration")
        offset = _fraction(video.get("start_time", asset.get("source_start_seconds", 0)), "recorded video start") - _fraction(asset.get("source_start_seconds", 0), "recorded format start")
        return max(0, math.ceil(offset*1000)), min(duration, math.floor((offset+span)*1000))
    except ValueError:
        return None


def build_candidates(batch):
    """Propose 3–6 s spans anchored on actually recorded visual sample times.

    Invalid individual records are skipped; an unsupported batch format raises.
    Window labels describe a collection of sparse frames, not each selected
    instant. ``topic``, ``score`` and the clip boundaries are inferred proposals.
    """
    if not isinstance(batch, dict) or batch.get("format") != FORMAT or not isinstance(batch.get("assets"), list):
        raise ValueError("Expected xmediahub.analysis.v2 assets")
    candidates = {}
    for asset in batch["assets"]:
        if not isinstance(asset, dict) or asset.get("kind") != "video":
            continue
        if asset.get("status") not in ("completed", "partial", "running"):
            continue
        if not all(_identity(asset.get(k)) for k in ("id", "version_id", "fingerprint")):
            continue
        duration, stream = asset.get("duration_ms"), asset.get("video_stream_index")
        if not _integer(duration, MIN_CLIP_MS) or not _integer(stream):
            continue
        bounds = _recorded_video_bounds(asset, duration, stream)
        if bounds is None or bounds[1]-bounds[0] < MIN_CLIP_MS:
            continue
        try:
            relative = safe_relative_path(asset.get("relative_path"))
        except ValueError:
            continue
        if relative.rsplit(".", 1)[-1].lower() not in _EXTENSIONS:
            continue
        if not isinstance(asset.get("windows"), list):
            continue
        for window in asset["windows"]:
            if not isinstance(window, dict) or window.get("status") != "succeeded" or not _identity(window.get("id")):
                continue
            description = window.get("description")
            if not isinstance(description, str) or not description.strip() or len(description) > 12000:
                continue
            if any(not isinstance(window.get(key), list) or not all(isinstance(x, str) for x in window[key])
                   for key in ("actions", "quality_notes")):
                continue
            decision = _topic(description, _strings(window.get("actions")), _strings(window.get("quality_notes")))
            if decision is None:
                continue
            start, end = window.get("start_ms"), window.get("end_ms")
            if not _integer(start) or not _integer(end, 1) or end <= start or start >= duration:
                continue
            start, end = max(start, bounds[0]), min(end, bounds[1])
            if end-start < MIN_CLIP_MS:
                continue
            # A stated sampling recipe alone does not prove an image was read.
            inputs = window.get("frame_inputs", [])
            if not isinstance(inputs, list):
                continue
            sampled = {item.get("source_ms") for item in inputs if isinstance(item, dict)
                       and _integer(item.get("source_ms")) and _identity(item.get("sha256"))}
            declared = window.get("sample_ms", [])
            if not isinstance(declared, list):
                continue
            samples = sorted({x for x in declared if _integer(x) and x in sampled and start <= x < end})
            length = min(MAX_CLIP_MS, end-start)
            for sample in samples:
                clip_start = max(start, min(sample-length//2, end-length))
                clip_end = clip_start+length
                topic, score = decision
                identity = [asset["id"], asset["version_id"], asset["fingerprint"], window["id"], clip_start, clip_end, topic]
                cid = hashlib.sha256(json.dumps(identity, separators=(",", ":"), ensure_ascii=False).encode()).hexdigest()[:24]
                value = {"candidate_id": cid, "asset_id": asset["id"], "version_id": asset["version_id"],
                         "fingerprint": asset["fingerprint"], "relative_path": relative, "video_stream_index": stream,
                         "start_ms": clip_start, "end_ms": clip_end, "source_duration_ms": duration,
                         "window_id": window["id"], "description": description.strip(), "topic": topic, "score": score,
                         "sample_ms": [x for x in samples if clip_start <= x < clip_end],
                         "coverage_note": "基于已成功视觉窗口的实际稀疏采样；主题、评分和3–6秒区间是选段建议，不证明区间内持续发生相同动作、适龄性或逐帧画质。生成前须复核原片。"}
                source_start = asset.get("source_start_seconds")
                if isinstance(source_start, (int, float)) and not isinstance(source_start, bool) and math.isfinite(source_start):
                    value["source_start_seconds"] = source_start
                if isinstance(window.get("uncertainty"), str):
                    value["observation_uncertainty"] = window["uncertainty"]
                candidates[cid] = value
    return sorted(candidates.values(), key=lambda item: (-item["score"], item["asset_id"], item["start_ms"], item["candidate_id"]))


def choose_candidate(candidates, recent_ids, seed, *, attempted_asset_ids=None):
    """Reproducible weighted selection, avoiding recent IDs/windows when possible.

    ``recent_ids`` is oldest-to-newest. When every candidate has been used,
    reuse the least recently used candidate. Long assets do not gain extra
    selection weight merely because they contain more sampled windows.
    ``attempted_asset_ids`` belongs only to the current job. Try another asset
    before returning to an already inspected one, including when that fresh
    asset has an older candidate in the cross-job history.
    """
    if not isinstance(seed, int) or isinstance(seed, bool):
        raise ValueError("An integer selection seed is required")
    if not isinstance(recent_ids, list) or not all(isinstance(x, str) for x in recent_ids):
        raise ValueError("Recent candidate IDs must be a chronological list")
    if attempted_asset_ids is None:
        attempted_asset_ids = []
    if not isinstance(attempted_asset_ids, list) or not all(_identity(x) for x in attempted_asset_ids):
        raise ValueError("Attempted asset IDs must be a list of source identities")
    if not isinstance(candidates, list) or not candidates:
        raise ValueError("No eligible source scenes")
    by_id = {}
    for item in candidates:
        if not isinstance(item, dict) or not all(_identity(item.get(k)) for k in ("candidate_id", "asset_id", "window_id")):
            raise ValueError("Invalid source candidate identity")
        score = item.get("score")
        if not isinstance(score, (int, float)) or isinstance(score, bool) or not math.isfinite(score) or not 0 < score <= 100:
            raise ValueError("Invalid candidate score")
        cid = item["candidate_id"]
        if cid in by_id and by_id[cid] != item:
            raise ValueError("Conflicting source candidate ID")
        by_id[cid] = item
    fresh_assets = {cid: item for cid, item in by_id.items() if item["asset_id"] not in attempted_asset_ids}
    if fresh_assets:
        by_id = fresh_assets
    recent = {cid: index for index, cid in enumerate(recent_ids)}
    pool = [item for cid, item in by_id.items() if cid not in recent]
    if not pool:
        oldest = min(recent[cid] for cid in by_id)
        pool = [item for cid, item in by_id.items() if recent[cid] == oldest]
    else:
        used_windows = {(by_id[cid]["asset_id"], by_id[cid]["window_id"]) for cid in recent if cid in by_id}
        fresh_windows = [item for item in pool if (item["asset_id"], item["window_id"]) not in used_windows]
        if fresh_windows:
            pool = fresh_windows
    groups = {}
    for item in sorted(pool, key=lambda item: item["candidate_id"]):
        groups.setdefault(item["asset_id"], []).append(item)
    names = sorted(groups)
    rng = random.Random(seed)
    name = rng.choices(names, weights=[sum(x["score"] for x in groups[n])/len(groups[n]) for n in names], k=1)[0]
    return copy.deepcopy(rng.choices(groups[name], weights=[x["score"] for x in groups[name]], k=1)[0])


def _fraction(value, label):
    try:
        number = Fraction(str(value))
    except (ValueError, ZeroDivisionError, TypeError):
        raise ValueError("Invalid " + label) from None
    if abs(number) > 10**9:
        raise ValueError("Unreasonable " + label)
    return number


def validate_probed_range(candidate, ffprobe_json, *, minimum_ms=MIN_CLIP_MS, maximum_ms=MAX_CLIP_MS):
    """Validate against the selected video's actual duration, not an audio tail.

    Returns verified timing metadata. Never silently shortens the candidate,
    switches streams, trusts an attached picture, or substitutes format length
    for an unavailable video-stream length. Fingerprint checks remain external.
    """
    if not isinstance(candidate, dict) or not isinstance(ffprobe_json, dict):
        raise ValueError("Candidate and ffprobe records are required")
    start, end, index = (candidate.get(k) for k in ("start_ms", "end_ms", "video_stream_index"))
    if not _integer(start) or not _integer(end, 1) or not minimum_ms <= end-start <= maximum_ms or not _integer(index):
        raise ValueError("Invalid requested clip range")
    if not _integer(candidate.get("source_duration_ms"), end):
        raise ValueError("Clip exceeds recorded source duration")
    streams = ffprobe_json.get("streams", [])
    if not isinstance(streams, list):
        raise ValueError("Missing probe streams")
    matches = [stream for stream in streams if isinstance(stream, dict) and stream.get("index") == index]
    if len(matches) != 1 or matches[0].get("codec_type") != "video":
        raise ValueError("Selected source video stream is unavailable")
    video = matches[0]
    disposition = video.get("disposition", {})
    if not isinstance(disposition, dict) or disposition.get("attached_pic", 0) not in (0, "0", False):
        raise ValueError("Attached picture cannot be used as a source video")
    if not _integer(video.get("width"), 1) or not _integer(video.get("height"), 1):
        raise ValueError("Invalid source video dimensions")
    if video.get("duration") not in (None, "N/A"):
        duration = _fraction(video["duration"], "video duration")
    elif video.get("duration_ts") is not None and video.get("time_base") is not None:
        duration = _fraction(video["duration_ts"], "duration ticks") * _fraction(video["time_base"], "time base")
    else:
        raise ValueError("Cannot verify source video duration")
    if duration <= 0:
        raise ValueError("Nonpositive source video duration")
    fmt = ffprobe_json.get("format", {})
    if not isinstance(fmt, dict):
        raise ValueError("Invalid probe format")
    video_start = _fraction(video.get("start_time", 0), "video start")
    if "start_time" not in fmt and video_start != 0:
        raise ValueError("Nonzero video start without a known format start")
    format_start = _fraction(fmt.get("start_time", 0), "format start")
    recorded_start = candidate.get("source_start_seconds")
    if recorded_start is not None and abs(_fraction(recorded_start, "recorded source start")-format_start) > Fraction(1, 1000):
        raise ValueError("Source start time changed since analysis")
    offset = video_start-format_start
    if Fraction(start, 1000) < offset or Fraction(end, 1000) > offset+duration:
        raise ValueError("Requested clip exceeds the actual video stream")
    return {"video_stream_index": index, "start_ms": start, "end_ms": end,
            "video_duration_ms": int(duration*1000), "video_start_offset_ms": float(offset*1000),
            "source_start_seconds": float(format_start), "width": video["width"], "height": video["height"]}
