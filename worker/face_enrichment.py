#!/usr/bin/env python3
"""Resumable NAS-only YuNet/SFace extraction; anonymous candidates await labels."""
import argparse
import concurrent.futures
import hashlib
import json
import math
import os
from pathlib import Path
import threading
import time

import picture_enrichment as pictures

VERSION = "face-candidates-v1"
PARAMETERS = {"maxEdge": 1600, "scoreThreshold": .9, "minFacePixels": 40,
              "minSharpness": 15, "minEyeRatio": .12, "clusterThreshold": .6}
LOCAL = threading.local()


def digest(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def identity(item, recipe):
    return {**{k: item[k] for k in ("assetID", "versionID", "byteSize", "modifiedAtMS", "sampleDigest")},
            "recipe": recipe}


def load(path):
    try:
        return json.loads(path.read_text())
    except (OSError, ValueError):
        return {}


def validate_models(path):
    manifest = json.loads(Path(path).read_text())
    for name in ("yunet", "sface"):
        model = manifest["models"][name]
        if hashlib.sha256(Path(model["path"]).read_bytes()).hexdigest() != model["sha256"]:
            raise ValueError("Model hash mismatch: " + name)
    return manifest


def engines(models):
    import cv2
    if not hasattr(LOCAL, "engines"):
        cv2.setNumThreads(2)
        detector = cv2.FaceDetectorYN.create(models["yunet"]["path"], "", (320, 320), .9, .3, 5000,
                                            cv2.dnn.DNN_BACKEND_OPENCV, cv2.dnn.DNN_TARGET_CPU)
        recognizer = cv2.FaceRecognizerSF.create(models["sface"]["path"], "",
                                                cv2.dnn.DNN_BACKEND_OPENCV, cv2.dnn.DNN_TARGET_CPU)
        LOCAL.engines = (detector, recognizer)
    return LOCAL.engines


def extract(item, roots, models, recipe, preview_root):
    import cv2
    import numpy as np
    from PIL import Image, ImageOps
    import pillow_heif
    pillow_heif.register_heif_opener()
    path = pictures.source_path(item, roots)
    with Image.open(path) as source:
        original_size = list(source.size)
        oriented = ImageOps.exif_transpose(source).convert("RGB")
        oriented_size = list(oriented.size)
        oriented.thumbnail((PARAMETERS["maxEdge"], PARAMETERS["maxEdge"]), Image.Resampling.LANCZOS)
        bgr = cv2.cvtColor(np.asarray(oriented), cv2.COLOR_RGB2BGR)
    height, width = bgr.shape[:2]
    detector, recognizer = engines(models)
    detector.setInputSize((width, height))
    _, detections = detector.detect(bgr)
    detections = sorted([] if detections is None else detections, key=lambda d: tuple(float(x) for x in d[:4]))
    faces = []
    for number, detection in enumerate(detections):
        x, y, w, h = (float(x) for x in detection[:4])
        left, top = max(0, x), max(0, y)
        right, bottom = min(width, x + w), min(height, y + h)
        if right <= left or bottom <= top:
            continue
        points = detection[4:14].reshape(5, 2)
        aligned = recognizer.alignCrop(bgr, detection)
        sharpness = float(cv2.Laplacian(cv2.cvtColor(aligned, cv2.COLOR_BGR2GRAY), cv2.CV_64F).var())
        eye_ratio = float(np.linalg.norm(points[0] - points[1])) / max(w, 1)
        reasons = []
        if min(w, h) < PARAMETERS["minFacePixels"]: reasons.append("small_face")
        if sharpness < PARAMETERS["minSharpness"]: reasons.append("blurred_alignment")
        if eye_ratio < PARAMETERS["minEyeRatio"]: reasons.append("small_eye_separation")
        bbox = [left / width, top / height, (right - left) / width, (bottom - top) / height]
        face_id = "face-" + digest({"version": item["versionID"], "recipe": recipe,
                                    "bbox": [round(v, 6) for v in bbox], "number": number})[:32]
        quality = float(detection[-1]) * min(1, min(w, h) / 160) ** .25 * min(1, sharpness / 100) ** .25
        face = {"id": face_id, "versionID": item["versionID"], "bbox": bbox,
                "quality": max(0, min(1, quality)), "detectionScore": float(detection[-1]),
                "qualityDetails": {"sharpness": sharpness, "facePixels": [w, h],
                                   "eyeRatio": eye_ratio, "rejectionReasons": reasons},
                "embeddingStatus": "quality_rejected" if reasons else "computed",
                "preview": face_id + ".jpg"}
        if not reasons:
            vector = recognizer.feature(aligned).flatten()
            norm = float(np.linalg.norm(vector))
            if vector.size == 128 and np.isfinite(vector).all() and norm > 0:
                face["embedding"] = [float(v) for v in vector / norm]
            else:
                face["embeddingStatus"] = "invalid_embedding"
        # Small derived previews are written directly on isolated NAS output.
        side = max(w, h) * 1.35
        cx, cy = x + w / 2, y + h / 2
        crop = oriented.crop((max(0, int(cx - side / 2)), max(0, int(cy - side / 2)),
                              min(width, int(cx + side / 2)), min(height, int(cy + side / 2))))
        crop.thumbnail((160, 160), Image.Resampling.LANCZOS)
        temporary = preview_root / (face_id + ".tmp")
        crop.save(temporary, format="JPEG", quality=85)
        temporary.replace(preview_root / face["preview"])
        faces.append(face)
    pictures.source_path(item, roots)
    return {"state": "complete", "identity": identity(item, recipe), "faces": faces,
            "decode": {"originalSize": original_size, "orientedSize": oriented_size,
                       "analysisSize": [width, height], "coordinateSpace": "exif_corrected_normalized_top_left"}}


def cluster(faces, threshold=.6):
    """Greedy complete-link, O(n²*d), no global pair table or repeated group merges.

    A normalized centroid is a safe candidate filter: if every member clears the
    threshold, its normalized mean must also clear it. Acceptance then checks
    every member and the same-image cannot-link. Quality order is deterministic.
    """
    import numpy as np
    eligible = sorted((f for f in faces if f.get("embeddingStatus") == "computed" and "embedding" in f),
                      key=lambda f: (-f["quality"], f["id"]))
    if not eligible: return []
    vectors = np.asarray([f["embedding"] for f in eligible], dtype=np.float32)
    if vectors.shape[1] != 128 or not np.isfinite(vectors).all(): raise ValueError("Invalid embedding matrix")
    norms = np.linalg.norm(vectors, axis=1, keepdims=True)
    if np.any(norms == 0): raise ValueError("Zero embedding")
    vectors /= norms
    centers = np.empty_like(vectors)
    groups, sources, sums, minimums = [], [], [], []
    for i, face in enumerate(eligible):
        vector = vectors[i]
        candidates = np.flatnonzero(centers[:len(groups)] @ vector >= threshold)
        accepted = None
        for candidate in candidates:
            if face["versionID"] in sources[candidate]: continue
            score = float(np.min(vectors[groups[candidate]] @ vector))
            if score >= threshold and (accepted is None or score > accepted[0]): accepted = (score, int(candidate))
        if accepted is None:
            groups.append([i]); sources.append({face["versionID"]}); sums.append(vector.copy()); minimums.append(None)
            centers[len(groups) - 1] = vector
        else:
            score, target = accepted
            groups[target].append(i); sources[target].add(face["versionID"])
            sums[target] += vector; centers[target] = sums[target] / np.linalg.norm(sums[target])
            minimums[target] = score if minimums[target] is None else min(minimums[target], score)
    result = []
    for group, minimum in zip(groups, minimums):
        if len(group) < 2: continue
        cluster_id = "candidate-" + digest(sorted(eligible[i]["id"] for i in group))[:32]
        for i in group: eligible[i]["clusterID"] = cluster_id
        result.append({"id": cluster_id, "minimumSimilarity": minimum})
    return result


def run(args):
    import cv2
    import PIL
    import pillow_heif
    import fcntl
    state = Path(args.state); state.mkdir(parents=True, exist_ok=True)
    records = state / "records"; records.mkdir(exist_ok=True)
    models = validate_models(args.models)
    recipe_details = {"version": VERSION, "models": {k: v["sha256"] for k, v in models["models"].items()},
                      "parameters": PARAMETERS, "opencv": cv2.__version__, "pillow": PIL.__version__,
                      "heif": pillow_heif.__version__, "codeSHA256": hashlib.sha256(Path(__file__).read_bytes()).hexdigest()}
    recipe = "faces-" + digest(recipe_details)[:24]
    preview_root = Path(args.preview_root) / recipe
    preview_root.mkdir(parents=True, exist_ok=True)
    pictures.write(preview_root / ".xmediahub-owner.json", {"owner": "XMediaHub face candidates", "recipe": recipe})
    pictures.write(state / "recipe.json", {"recipe": recipe, **recipe_details, "modelProvenance": models})
    lock = (state / "run.lock").open("a"); fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    started = time.time()
    def one(item, roots):
        target = records / (item["versionID"] + ".json")
        previous = load(target)
        attempts = previous.get("attempts", 0) if previous.get("identity") == identity(item, recipe) else 0
        for attempt in range(attempts, 3):
            began = time.time()
            try:
                result = extract(item, roots, models["models"], recipe, preview_root)
                result.update(attempts=attempt + 1, seconds=time.time() - began)
                pictures.write(target, result); return result
            except Exception as error:
                result = {"state": "failed", "identity": identity(item, recipe), "attempts": attempt + 1, "error": str(error)}
                pictures.write(target, result)
                if attempt < 2: time.sleep(2 ** (attempt + 1))
        return load(target)
    while True:
        manifest = load(Path(args.manifest))
        items = manifest.get("items", [])
        pending = [item for item in items if (lambda r: r.get("identity") != identity(item, recipe) or
                    (r.get("state") != "complete" and r.get("attempts", 0) < 3))(load(records / (item["versionID"] + ".json")))]
        completed = len(items) - len(pending)
        with concurrent.futures.ThreadPoolExecutor(max_workers=args.workers) as pool:
            futures = {pool.submit(one, item, manifest["roots"]): item for item in pending}
            for future in concurrent.futures.as_completed(futures):
                row = future.result(); completed += 1
                pictures.write(state / "progress.json", {"state": "extracting", "indexed": len(items), "expected": args.expected,
                               "checked": completed, "current": row["identity"]["versionID"], "lastState": row["state"],
                               "elapsed": time.time() - started, "recipe": recipe})
        if len(items) < args.expected:
            time.sleep(15); continue
        all_records = [load(records / (item["versionID"] + ".json")) for item in items]
        success = [r for r in all_records if r.get("state") == "complete"]
        faces = [face for r in success for face in r["faces"]]
        pictures.write(state / "progress.json", {"state": "clustering", "images": len(success), "faces": len(faces), "recipe": recipe})
        clusters = cluster(faces, PARAMETERS["clusterThreshold"])
        public_faces = [{k: f[k] for k in ("id", "versionID", "bbox", "quality", "preview", "embedding", "clusterID") if k in f} for f in faces]
        run_id = "people-" + digest({"library": manifest["libraryID"], "recipe": recipe,
                                    "versions": sorted(x["versionID"] for x in items)})[:32]
        envelope = {"format": "xmediahub.people.v1", "libraryID": manifest["libraryID"], "runID": run_id,
                    "recipe": recipe, "previewRoot": args.preview_mac_root.rstrip("/") + "/" + recipe,
                    "faces": public_faces, "clusters": clusters,
                    "processedVersionIDs": [r["identity"]["versionID"] for r in success]}
        pictures.write(state / "people.json", envelope)
        failed = [r.get("identity", {}).get("versionID") for r in all_records if r.get("state") != "complete"]
        pictures.write(state / "progress.json", {"state": "awaiting_labels", "expected": args.expected,
                       "processed": len(success), "failedVersionIDs": failed, "failed": len(failed), "faces": len(faces),
                       "embeddings": sum("embedding" in f for f in faces), "clusters": len(clusters),
                       "elapsed": time.time() - started, "recipe": recipe, "descriptionTasksPaused": True})
        break


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    for name in ("manifest", "models", "state", "preview-root", "preview-mac-root"):
        parser.add_argument("--" + name, required=True)
    parser.add_argument("--expected", type=int, required=True)
    parser.add_argument("--workers", type=int, default=2)
    run(parser.parse_args())
