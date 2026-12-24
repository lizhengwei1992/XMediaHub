#!/usr/bin/env python3
"""Build a small face-labeling batch from cached, immutable face observations.

This job reads JSON only. It neither opens originals nor runs a content model,
copies previews, assigns names, or changes the previous extraction records.
"""
import argparse
from collections import Counter
import heapq
import hashlib
import json
import math
from pathlib import Path
import random
import time

import face_enrichment as extraction

METHOD = "sface_constrained_representative_v2"
DEFAULTS = {"anchorThreshold": .60, "centroidThreshold": .65,
            "pairFloor": .45, "ambiguityMargin": .04}


def select_items(items, count, seed):
    """Sample images before looking for faces; stable against manifest order."""
    images = sorted((item for item in items if item.get("kind") == "image"), key=lambda item: item["versionID"])
    if count <= 0 or len({item["versionID"] for item in images}) != len(images):
        raise ValueError("Positive sample size and unique image versions required")
    return random.Random(seed).sample(images, min(count, len(images)))


def original_face_size(face, decode):
    """Measure the clipped face box in EXIF-oriented original pixels, not preview pixels."""
    if decode.get("coordinateSpace") != "exif_corrected_normalized_top_left":
        raise ValueError("Unknown face coordinate space")
    size, box = decode.get("orientedSize", []), face.get("bbox", [])
    if (len(size) != 2 or len(box) != 4 or
            not all(isinstance(x, (int, float)) and math.isfinite(x) for x in size + box) or
            min(size) <= 0 or min(box[2:]) <= 0):
        raise ValueError("Invalid original size or face box")
    x, y, width, height = box
    return [max(0., min(1., x + width) - max(0., x)) * size[0],
            max(0., min(1., y + height) - max(0., y)) * size[1]]


def normalized_vector(value):
    import numpy as np
    array = np.asarray(value, dtype=np.float64)
    if array.shape != (128,) or not np.isfinite(array).all():
        raise ValueError("Expected finite 128-dimensional SFace vector")
    norm = float(np.linalg.norm(array))
    if not .95 <= norm * norm <= 1.05:
        raise ValueError("Expected normalized SFace vector")
    return array / norm


def filter_record(record, min_face_pixels=256):
    accepted, rejected = [], Counter()
    for raw in record.get("faces", []):
        pixels = original_face_size(raw, record.get("decode", {}))
        if not all(value > min_face_pixels for value in pixels):
            rejected["face_not_larger_than_minimum"] += 1
            continue
        if (raw.get("embeddingStatus") != "computed" or
                raw.get("qualityDetails", {}).get("rejectionReasons")):
            rejected["quality_rejected"] += 1
            continue
        try:
            normalized_vector(raw.get("embedding", []))
        except ValueError:
            rejected["invalid_embedding"] += 1
            continue
        face = dict(raw)
        face.pop("clusterID", None)
        face["originalFacePixels"] = pixels
        accepted.append(face)
    return accepted, rejected


def cluster_faces(faces, parameters=None, labels=None):
    """Consolidate compatible groups around a real representative, without chains.

    Every final member has cosine >= .60 to one *actual* member and >= .65
    to the normalized centroid. The .45 all-pairs floor blocks distant ends
    of similarity chains. Every proposed merge checks the entire resulting
    group, same-photo cannot-links and distinct human-confirmed identities.
    An ambiguous match to two distinguishable, supported groups stays separate.
    Thresholds are heuristics for review candidates, not identity probabilities.
    """
    import numpy as np
    params = {**DEFAULTS, **(parameters or {})}
    for key, value in params.items():
        if not math.isfinite(value) or not 0 <= value <= 1:
            raise ValueError("Invalid clustering parameter: " + key)
    labels = labels or {}
    ordered = sorted(faces, key=lambda face: (-face["quality"], face["id"]))
    for face in ordered:
        face.pop("clusterID", None)
    if not ordered:
        return [], {"ambiguousFaces": 0, "singletons": 0, "groupSizes": []}
    vectors = np.asarray([normalized_vector(face["embedding"]) for face in ordered])
    similarities = np.clip(vectors @ vectors.T, -1., 1.)
    groups = {index: [index] for index in range(len(ordered))}
    centers = {index: vectors[index].copy() for index in groups}
    sources = {index: {ordered[index]["versionID"]} for index in groups}
    identities = {index: {labels[ordered[index]["id"]]} if ordered[index]["id"] in labels else set()
                  for index in groups}
    queue, next_id = [], len(groups)

    def propose(left, right):
        score = float(centers[left] @ centers[right])
        if score >= params["centroidThreshold"]:
            heapq.heappush(queue, (-score, left, right))

    for left in groups:
        for right in groups:
            if left < right: propose(left, right)
    while queue:
        _, left, right = heapq.heappop(queue)
        if left not in groups or right not in groups:
            continue
        if sources[left] & sources[right] or len(identities[left] | identities[right]) > 1:
            continue
        members = groups[left] + groups[right]
        pair_scores = similarities[np.ix_(members, members)]
        if float(pair_scores.min()) < params["pairFloor"]:
            continue
        if float(pair_scores.min(axis=1).max()) < params["anchorThreshold"]:
            continue
        center = vectors[members].sum(axis=0); center /= np.linalg.norm(center)
        if float((vectors[members] @ center).min()) < params["centroidThreshold"]:
            continue
        groups[next_id] = members; centers[next_id] = center
        sources[next_id] = sources[left] | sources[right]
        identities[next_id] = identities[left] | identities[right]
        for mapping in (groups, centers, sources, identities):
            del mapping[left]; del mapping[right]
        for other in groups:
            if other != next_id: propose(other, next_id)
        next_id += 1

    anchors = {}
    for group, members in groups.items():
        # Tie-break on quality order, giving a deterministic clear real example.
        scores = similarities[np.ix_(members, members)].min(axis=1)
        anchors[group] = min((members[index] for index in range(len(members))
                             if abs(float(scores[index]) - float(scores.max())) < 1e-10))
    ambiguous = set()
    for group, members in groups.items():
        for index in members:
            if len(members) < 2 or index == anchors[group] or ordered[index]["id"] in labels:
                continue
            own = min(float(similarities[index, anchors[group]]), float(vectors[index] @ centers[group]))
            for other, alternatives in groups.items():
                # A single unexplained face is not evidence of a competing identity.
                # Close representatives may be two views of the same unknown person;
                # do not fragment their candidates by interpreting this as ambiguity.
                if other == group or len(alternatives) < 2 or float(similarities[anchors[group], anchors[other]]) >= params["anchorThreshold"]:
                    continue
                if ordered[index]["versionID"] in sources[other]:
                    continue
                anchor = float(similarities[index, anchors[other]])
                centroid = float(vectors[index] @ centers[other])
                if (anchor >= params["anchorThreshold"] and centroid >= params["centroidThreshold"] and
                        float(similarities[index, alternatives].min()) >= params["pairFloor"] and
                        own - min(anchor, centroid) < params["ambiguityMargin"]):
                    ambiguous.add(index)
                    break

    result, group_sizes, representative_minima, centroid_minima = [], [], [], []
    for group, members in groups.items():
        members = [index for index in members if index not in ambiguous]
        # Removing ambiguous members can move a centroid; re-establish the final
        # centroid guarantee rather than reporting the pre-filter merge invariant.
        while len(members) >= 2:
            center = vectors[members].sum(axis=0); center /= np.linalg.norm(center)
            scores = vectors[members] @ center
            rejected = [index for index, score in zip(members, scores) if score < params["centroidThreshold"]]
            if not rejected: break
            ambiguous.update(rejected)
            members = [index for index in members if index not in rejected]
        if len(members) < 2:
            continue
        pair_scores = similarities[np.ix_(members, members)]
        representative_minimum = float(pair_scores.min(axis=1).max())
        if representative_minimum < params["anchorThreshold"]:
            ambiguous.update(members); continue
        minimum = float(pair_scores.min())
        cluster_id = "candidate-" + extraction.digest({"method": METHOD, "parameters": params,
                                                       "faces": sorted(ordered[index]["id"] for index in members)})[:32]
        for index in members:
            ordered[index]["clusterID"] = cluster_id
        result.append({"id": cluster_id, "minimumSimilarity": minimum})
        group_sizes.append(len(members)); representative_minima.append(representative_minimum)
        centroid_minima.append(float((vectors[members] @ center).min()))
    return result, {"ambiguousFaces": len(ambiguous),
                    "singletons": sum("clusterID" not in face for face in ordered),
                    "groupSizes": sorted(group_sizes, reverse=True),
                    "minimumRepresentativeSimilarity": min(representative_minima, default=None),
                    "minimumCentroidSimilarity": min(centroid_minima, default=None)}


def suggest_from_confirmed(embedding, exemplars, threshold=.65, margin=.08):
    """Future explicit matching step: return a suggestion, never a confirmation.

    `exemplars` is personID -> a list of user-confirmed embeddings. Keeping
    separate views lets a frontal face and side face support the same person.
    This helper is not invoked by the batch runner.
    """
    query = normalized_vector(embedding)
    scores = [(max(float(query @ normalized_vector(vector)) for vector in values), person)
              for person, values in exemplars.items() if values]
    scores.sort(key=lambda row: (-row[0], row[1]))
    if not scores or scores[0][0] < threshold:
        return {"status": "unknown", "personID": None}
    if len(scores) > 1 and scores[0][0] - scores[1][0] < margin:
        return {"status": "ambiguous", "personID": None}
    return {"status": "suggested", "personID": scores[0][1], "similarity": min(1., scores[0][0]),
            "requiresConfirmation": True}


def build(manifest, records, recipe, preview_root, *, sample_size=1000, seed=0,
          min_face_pixels=256, labels=None, parameters=None):
    started = time.time()
    selected = select_items(manifest["items"], sample_size, seed)
    faces, rejected, observations = [], Counter(), 0
    source_counts = Counter(item["sourceID"] for item in selected)
    no_detection, no_eligible = 0, 0
    for item in selected:
        record = extraction.load(Path(records) / (item["versionID"] + ".json"))
        if record.get("state") != "complete" or record.get("identity") != extraction.identity(item, recipe):
            raise ValueError("Missing or stale extraction record: " + item["versionID"])
        if any(face.get("versionID") != item["versionID"] for face in record.get("faces", [])):
            raise ValueError("Face record references a different image version")
        good, excluded = filter_record(record, min_face_pixels)
        faces.extend(good); rejected.update(excluded); observations += len(record.get("faces", []))
        no_detection += not bool(record.get("faces"))
        no_eligible += not bool(good)
    if len({face["id"] for face in faces}) != len(faces):
        raise ValueError("Duplicate face ID in source observations")
    clusters, clustering = cluster_faces(faces, parameters, labels)
    params = {**DEFAULTS, **(parameters or {})}
    selected_versions = sorted(item["versionID"] for item in selected)
    selection_hash = extraction.digest(selected_versions)
    code_hash = hashlib.sha256(Path(__file__).read_bytes()).hexdigest()
    label_constraints_hash = extraction.digest({face["id"]: labels[face["id"]] for face in faces
                                               if labels and face["id"] in labels})
    run_id = "people-seed-" + extraction.digest({"library": manifest["libraryID"], "recipe": recipe,
        "selection": selection_hash, "seed": seed, "minFacePixels": min_face_pixels,
        "method": METHOD, "parameters": params, "constraints": label_constraints_hash, "codeSHA256": code_hash})[:32]
    envelope = {"format": "xmediahub.people.v1", "libraryID": manifest["libraryID"], "runID": run_id,
                "recipe": recipe, "previewRoot": preview_root.rstrip("/"),
                "processedVersionIDs": selected_versions,
                "faces": [{key: face[key] for key in ("id", "versionID", "bbox", "quality", "preview", "embedding", "clusterID")
                           if key in face} for face in faces], "clusters": clusters,
                "reviewBatch": {"title": "清晰人脸 · 随机 " + format(len(selected), ",") + " 张",
                                "selectedImages": len(selected), "minFacePixels": min_face_pixels, "method": METHOD}}
    audit = {"state": "awaiting_labels", "method": METHOD, "parameters": params, "codeSHA256": code_hash,
             "runID": run_id, "recipe": recipe, "seed": seed, "selectionHash": selection_hash,
             "populationImages": sum(item.get("kind") == "image" for item in manifest["items"]),
             "selectedImages": len(selected), "selectedVersionIDs": selected_versions,
             "sourceCounts": dict(source_counts), "processed": len(selected), "failed": 0,
             "detectedFaces": observations, "eligibleFaces": len(faces), "clusters": len(clusters),
             "imagesWithoutDetectedFaces": no_detection, "imagesWithoutEligibleFaces": no_eligible,
             "rejections": dict(rejected), "minFacePixelsExclusive": min_face_pixels,
             "minimumAcceptedDimensions": [min((face["originalFacePixels"][axis] for face in faces), default=None) for axis in (0, 1)],
             "coordinateSpace": "exif_corrected_original_pixels", "clustering": clustering,
             "confirmedIdentityConstraintCount": sum(bool(labels and face["id"] in labels) for face in faces),
             "labelsPropagated": 0, "descriptionTasksPaused": True, "elapsed": time.time() - started}
    return envelope, audit


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ("manifest", "records", "recipe-json", "state", "preview-mac-root"):
        parser.add_argument("--" + key, required=True)
    parser.add_argument("--sample-size", type=int, default=1000)
    parser.add_argument("--seed", type=int, required=True)
    parser.add_argument("--min-face-pixels", type=int, default=256)
    parser.add_argument("--labels", help="Optional JSON faceID -> manually confirmed personID; constraints only")
    args = parser.parse_args()
    if args.min_face_pixels <= 0:
        parser.error("--min-face-pixels must be positive")
    manifest = json.loads(Path(args.manifest).read_text())
    recipe = json.loads(Path(args.recipe_json).read_text())["recipe"]
    labels = json.loads(Path(args.labels).read_text()) if args.labels else None
    if labels is not None and (not isinstance(labels, dict) or
            any(not isinstance(key, str) or not isinstance(value, str) or not value for key, value in labels.items())):
        raise ValueError("Labels must map face IDs to confirmed person IDs")
    envelope, audit = build(manifest, args.records, recipe, args.preview_mac_root,
        sample_size=args.sample_size, seed=args.seed, min_face_pixels=args.min_face_pixels, labels=labels)
    state = Path(args.state); state.mkdir(parents=True, exist_ok=True)
    extraction.pictures.write(state / "people.json", envelope)
    extraction.pictures.write(state / "audit.json", audit)
    extraction.pictures.write(state / "progress.json", {key: value for key, value in audit.items() if key != "selectedVersionIDs"})
    print(json.dumps({key: audit[key] for key in ("state", "selectedImages", "eligibleFaces", "clusters", "clustering")}, ensure_ascii=False))


if __name__ == "__main__":
    main()
