#!/usr/bin/env python3
"""Read-only CPU acceptance of a published xmediahub.voice-seeds.v1 batch.

No model inference or media writes. --output is an optional private QA JSON.
Every WAV is fully decoded. A bounded, deterministic selection is independently
re-extracted from its source interval and compared as native PCM16; this assumes
the v1 runtime's unchanged, unenhanced, non-normalized source cuts.
"""
from __future__ import annotations

import argparse
import array
import hashlib
import json
import math
from pathlib import Path
import subprocess
import sys
from typing import Any


class VerificationError(ValueError):
    pass


def require(condition: bool, message: str) -> None:
    if not condition:
        raise VerificationError(message)


def number(value: Any, label: str, *, integer: bool = False) -> float | int:
    require(type(value) in ((int,) if integer else (int, float)), f"{label}: expected a number")
    require(math.isfinite(value), f"{label}: non-finite number")
    return value


def text(value: Any, label: str) -> str:
    require(isinstance(value, str) and bool(value.strip()) and "\x00" not in value, f"{label}: expected nonempty text")
    return value


def relative_file(root: Path, relative: Any) -> Path:
    raw = text(relative, "relative path")
    path = Path(raw)
    require(not path.is_absolute() and ".." not in path.parts and "\\" not in raw, "unsafe relative path")
    base = root.resolve(strict=True)
    resolved = (base / path).resolve(strict=True)
    require(resolved.is_relative_to(base) and resolved.is_file(), "file is missing or escapes its root")
    return resolved


def load_manifest(path: Path) -> dict[str, Any]:
    require(path.is_file() and 0 < path.stat().st_size <= 16 * 1024 * 1024, "manifest must be a bounded regular JSON file")
    def invalid_constant(value: str) -> None:
        raise VerificationError(f"non-finite JSON number: {value}")
    def unique_pairs(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
        result: dict[str, Any] = {}
        for key, value in pairs:
            require(key not in result, f"duplicate JSON key: {key}")
            result[key] = value
        return result
    data = json.loads(path.read_text(), parse_constant=invalid_constant, object_pairs_hook=unique_pairs)
    validate_manifest(data)
    return data


def validate_manifest(data: Any) -> None:
    require(isinstance(data, dict) and data.get("format") == "xmediahub.voice-seeds.v1", "unexpected manifest format")
    for field in ("batchID", "createdAt", "title", "sourceLabel", "method"):
        text(data.get(field), field)
    for collection in ("sources", "groups", "samples"):
        values = data.get(collection)
        require(isinstance(values, list) and 0 < len(values) <= 10000, f"{collection}: expected a nonempty bounded array")
        require(all(isinstance(value, dict) for value in values), f"{collection}: entries must be objects")
        ids = [text(value.get("id"), f"{collection} id") for value in values]
        require(len(set(ids)) == len(ids), f"{collection}: duplicate ids")
    sources = {source["id"]: source for source in data["sources"]}
    for source in sources.values():
        text(source.get("relativePath"), "source relativePath")
        require(number(source.get("fileSize"), "source fileSize", integer=True) > 0, "empty source")
        require(number(source.get("durationMs"), "source duration", integer=True) > 0, "invalid source duration")
    coverage = data.get("coverage")
    require(isinstance(coverage, dict), "missing coverage")
    require(number(coverage.get("videoCount"), "coverage videoCount", integer=True) == len(sources), "coverage/source count mismatch")
    require(number(coverage.get("analyzedSeconds"), "coverage analyzedSeconds") > 0, "missing actual analyzed duration")
    text(coverage.get("description"), "coverage description")
    audio_paths: set[str] = set()
    for sample in data["samples"]:
        source = sources.get(sample.get("sourceID"))
        require(source is not None, "sample refers to unknown source")
        start = number(sample.get("startMs"), "sample startMs", integer=True)
        end = number(sample.get("endMs"), "sample endMs", integer=True)
        require(0 <= start < end <= source["durationMs"], "sample interval exceeds source")
        audio = text(sample.get("audioRelativePath"), "sample audioRelativePath")
        require(audio not in audio_paths, "multiple samples alias the same WAV path")
        audio_paths.add(audio)
        digest = sample.get("audioSHA256")
        require(digest is None or (isinstance(digest, str) and len(digest) == 64 and
                                  all(char in "0123456789abcdef" for char in digest)), "invalid audio SHA256")
        require(sample.get("transcript") is None or isinstance(sample["transcript"], str), "transcript must be text or null")
        quality = sample.get("quality")
        require(isinstance(quality, dict), "sample lacks quality evidence")
        require(quality.get("tier") in ("good", "review", "poor"), "invalid quality tier")
        require(quality.get("overlap") in ("unknown", "detected", "not_detected"), "overlap status must be explicit")
        text(quality.get("method"), "quality method")
        require(isinstance(quality.get("reasons"), list) and all(isinstance(x, str) and x.strip() for x in quality["reasons"]), "invalid quality reasons")
        metrics = quality.get("metrics")
        require(isinstance(metrics, dict) and bool(metrics), "quality must contain measurements")
        for key, value in metrics.items():
            text(key, "metric name")
            number(value, "quality metric")
    assigned: list[str] = []
    for group in data["groups"]:
        members = group.get("sampleIDs")
        require(isinstance(members, list) and bool(members) and all(isinstance(x, str) for x in members), "empty or invalid candidate group")
        assigned.extend(members)
    require(len(assigned) == len(set(assigned)), "sample belongs to more than one group")
    require(set(assigned) == {s["id"] for s in data["samples"]}, "group coverage differs from samples")


def command(argv: list[str], timeout: float) -> bytes:
    result = subprocess.run(argv, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout, check=False)
    require(result.returncode == 0, f"{Path(argv[0]).name} failed: {result.stderr.decode(errors='replace')[-1200:]}")
    return result.stdout


def probe(path: Path, ffprobe: str, timeout: float) -> dict[str, Any]:
    return json.loads(command([ffprobe, "-v", "error", "-select_streams", "a:0", "-show_entries",
                              "stream=codec_name,sample_rate,channels,duration:format=duration,start_time,format_name",
                              "-of", "json", str(path)], timeout))


def pcm(path: Path, ffmpeg: str, timeout: float, start_ms: int | None = None,
        end_ms: int | None = None) -> bytes:
    args = [ffmpeg, "-nostdin", "-v", "error", "-xerror"]
    if start_ms is not None:
        args += ["-ss", f"{start_ms / 1000:.3f}"]
    args += ["-i", str(path)]
    if start_ms is not None and end_ms is not None:
        args += ["-t", f"{(end_ms - start_ms) / 1000:.3f}"]
    args += ["-map", "0:a:0", "-vn", "-c:a", "pcm_s16le", "-f", "s16le", "pipe:1"]
    return command(args, timeout)


def pcm_stats(raw: bytes) -> dict[str, float | int]:
    require(len(raw) > 0 and len(raw) % 2 == 0, "empty or truncated decoded PCM")
    samples = array.array("h")
    samples.frombytes(raw)
    if sys.byteorder != "little":
        samples.byteswap()
    peak = max(abs(min(samples)), abs(max(samples))) / 32768
    rms = math.sqrt(sum(value * value for value in samples) / len(samples)) / 32768
    return {"decodedPCMBytes": len(raw), "peak": peak, "rms": rms,
            "clippedFraction": sum(abs(value) >= 32767 for value in samples) / len(samples)}


def compare_pcm(raw: bytes, expected: bytes) -> dict[str, Any]:
    require(len(raw) == len(expected) and len(raw) > 0, "source/sample decoded frame counts differ")
    actual = array.array("h", raw)
    reference = array.array("h", expected)
    if sys.byteorder != "little":
        actual.byteswap()
        reference.byteswap()
    delta = max(abs(a - b) for a, b in zip(actual, reference))
    # Different FFmpeg AAC builds can round float decoded samples differently
    # when writing PCM16. No temporal shift, gain fit or alignment is permitted.
    require(delta <= 2, "sample does not match independently decoded source interval")
    return {"sourcePCMExact": raw == expected, "sourcePCMMaxDeltaLSB": delta,
            "sourcePCMFrameCountExact": True, "sourcePCMAllowedDeltaLSB": 2}


def verify(path: Path, source_root: Path, *, ffmpeg: str = "ffmpeg", ffprobe: str = "ffprobe",
           source_pcm_checks: int = 3, timeout: float = 120) -> dict[str, Any]:
    manifest_sha = hashlib.sha256(path.read_bytes()).hexdigest()
    data = load_manifest(path)
    require(source_pcm_checks >= 0, "source PCM count cannot be negative")
    sources: dict[str, tuple[Path, dict[str, Any]]] = {}
    for source in data["sources"]:
        file = relative_file(source_root, source["relativePath"])
        require(file.stat().st_size == source["fileSize"], f"source changed: {source['id']}")
        info = probe(file, ffprobe, timeout)
        require(bool(info.get("streams")), f"source lacks audio: {source['id']}")
        duration = float(info["format"]["duration"])
        require(abs(duration - source["durationMs"] / 1000) <= 0.5, "source duration differs from manifest")
        sources[source["id"]] = (file, info)
    selected = {g["sampleIDs"][0] for g in data["groups"][:source_pcm_checks]}
    records = []
    warnings = []
    resolved_audio_paths: set[Path] = set()
    for sample in data["samples"]:
        file = relative_file(path.parent, sample["audioRelativePath"])
        require(file not in resolved_audio_paths, "different sample paths resolve to the same audio")
        resolved_audio_paths.add(file)
        digest = hashlib.sha256(file.read_bytes()).hexdigest()
        require(sample.get("audioSHA256") is None or sample["audioSHA256"] == digest, "sample WAV SHA256 does not match published manifest")
        info = probe(file, ffprobe, timeout)
        require(info.get("format", {}).get("format_name") == "wav", "sample must be WAV")
        require(len(info.get("streams", [])) == 1, "sample must have a decodable audio track")
        stream = info["streams"][0]
        require(stream.get("codec_name") == "pcm_s16le", "v1 reference cut must be uncompressed PCM16 WAV")
        rate, channels = int(stream["sample_rate"]), int(stream["channels"])
        source_file, source_info = sources[sample["sourceID"]]
        source_stream = source_info["streams"][0]
        require(rate == int(source_stream["sample_rate"]) and channels == int(source_stream["channels"]),
                "v1 original cut changed sample rate/channel count")
        raw = pcm(file, ffmpeg, timeout)
        duration = len(raw) / (2 * rate * channels)
        require(abs(duration - (sample["endMs"] - sample["startMs"]) / 1000) <= max(0.025, 1 / rate),
                f"WAV duration differs from source interval: {sample['id']}")
        measurements = pcm_stats(raw)
        if measurements["rms"] < 0.00001:
            warnings.append({"sampleID": sample["id"], "reason": "decoded audio is effectively silent"})
        comparison: dict[str, Any] = {"sourcePCMExact": None, "sourcePCMFrameCountExact": None}
        if sample["id"] in selected:
            expected = pcm(source_file, ffmpeg, timeout, sample["startMs"], sample["endMs"])
            comparison = compare_pcm(raw, expected)
        require(hashlib.sha256(file.read_bytes()).hexdigest() == digest, "sample changed during validation")
        records.append({"sampleID": sample["id"], "sha256": digest,
                        "publishedSHA256Verified": sample.get("audioSHA256") is not None,
                        "sampleRate": rate, "channels": channels, "durationSeconds": duration,
                        "qualityTier": sample["quality"]["tier"],
                        "overlapStatus": sample["quality"]["overlap"], **comparison, **measurements})
    require(hashlib.sha256(path.read_bytes()).hexdigest() == manifest_sha, "manifest changed during validation")
    return {"format": "xmediahub.voice-seeds.qa.v1", "batchID": data["batchID"], "state": "passed",
            "manifestSHA256": manifest_sha, "sourceCount": len(sources),
            "sampleCount": len(records), "groupCount": len(data["groups"]),
            "fullyDecodedSamples": len(records), "sourcePCMCheckedSamples": len(selected),
            "identityVerified": False, "humanListeningCompleted": False,
            "qualityScoresIndependentlyValidated": False, "warnings": warnings, "samples": records}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("manifest", type=Path)
    parser.add_argument("--source-root", type=Path, required=True)
    parser.add_argument("--output", type=Path, help="Private QA report; never a source or audio file")
    parser.add_argument("--source-pcm-checks", type=int, default=3)
    parser.add_argument("--timeout", type=float, default=120)
    parser.add_argument("--ffmpeg", default="ffmpeg")
    parser.add_argument("--ffprobe", default="ffprobe")
    args = parser.parse_args()
    try:
        if args.output:
            require(args.output.suffix == ".json" and args.output.resolve() != args.manifest.resolve(), "QA output must be a distinct JSON file")
            require(not args.output.exists(), "QA output already exists; choose a new report filename")
        result = verify(args.manifest, args.source_root, ffmpeg=args.ffmpeg, ffprobe=args.ffprobe,
                        source_pcm_checks=args.source_pcm_checks, timeout=args.timeout)
        if args.output:
            args.output.parent.mkdir(parents=True, exist_ok=True)
            with args.output.open("x") as out:
                json.dump(result, out, indent=2, ensure_ascii=False)
                out.write("\n")
        print(json.dumps({key: result[key] for key in ("state", "batchID", "sampleCount", "groupCount", "sourceCount", "fullyDecodedSamples", "sourcePCMCheckedSamples", "humanListeningCompleted")}, ensure_ascii=False))
        return 0
    except (VerificationError, OSError, ValueError, subprocess.TimeoutExpired) as exc:
        print(json.dumps({"state": "failed", "error": str(exc)}, ensure_ascii=False), file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
