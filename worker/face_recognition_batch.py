#!/usr/bin/env python3
"""Match one new image batch against human-confirmed references, then stop.

Only cached JSON is read. Originals, previews and extraction results are never
modified. Automatically matched faces are not added to the reference gallery.
"""
import argparse
from collections import Counter, defaultdict
import hashlib
import json
import math
from pathlib import Path
import time

import face_enrichment as extraction
import face_seed_batch as seeds

METHOD = "sface_human_gallery_v1"
PARAMETERS = {"similarityThreshold": .70, "supportThreshold": .65,
              "singleReferenceThreshold": .80, "personMargin": .08,
              "samePhotoMargin": .08, "reviewMinFacePixelsExclusive": 256}


def select_unvisited(items, count, seed, visited):
    seen = set(visited)
    return seeds.select_items([item for item in items if item["versionID"] not in seen], count, seed)


def prepare_gallery(gallery, library_id, recipe):
    """Accept only the catalog's manual layer, tied to the extraction recipe."""
    if (gallery.get("format") != "xmediahub.people-gallery.v1" or
            gallery.get("libraryID") != library_id or
            not isinstance(gallery.get("galleryFingerprint"), str) or not gallery["galleryFingerprint"]):
        raise ValueError("Invalid gallery identity or fingerprint")
    for key in ("visitedVersionIDs", "excludedFaceIDs"):
        if not isinstance(gallery.get(key), list) or not all(isinstance(v, str) and v for v in gallery[key]):
            raise ValueError("Invalid gallery " + key)
    known, known_by_photo = {}, defaultdict(set)
    for row in gallery.get("knownFaces", []):
        key = row["faceID"]
        value = (row["versionID"], row["personID"])
        if key in known and known[key] != value:
            raise ValueError("Conflicting manual face identity")
        known[key] = value
        known_by_photo[row["versionID"]].add(row["personID"])
    references, ids, incompatible = [], set(), 0
    for row in gallery.get("exemplars", []):
        if (row["faceID"] in ids or known.get(row["faceID"]) != (row["versionID"], row["personID"]) or
                row.get("origin", "human") not in ("human", "manual")):
            raise ValueError("References must be unique human-confirmed faces")
        ids.add(row["faceID"])
        if row["recipe"] != recipe:
            incompatible += 1
            continue
        vector = seeds.normalized_vector(row["embedding"])
        references.append({**row, "vector": vector})
    if not references:
        raise ValueError("No compatible human reference embeddings")
    # Every human-reviewed photo is skipped, even if an older export omitted it.
    visited = set(gallery["visitedVersionIDs"]) | set(known_by_photo)
    return references, known_by_photo, visited, incompatible


class HumanMatcher:
    def __init__(self, references):
        import numpy as np
        self.references = references
        self.vectors = np.asarray([row["vector"] for row in references])
        self.people = defaultdict(list)
        for index, row in enumerate(references):
            self.people[row["personID"]].append(index)

    def match(self, face):
        scores = self.vectors @ seeds.normalized_vector(face["embedding"])
        candidates = []
        for person, indices in self.people.items():
            # Two near-duplicate face records from one photo are only one vote.
            by_photo = {}
            for index in indices:
                row, score = self.references[index], float(scores[index])
                old = by_photo.get(row["versionID"])
                if old is None or score > old[0] or (score == old[0] and row["faceID"] < old[1]):
                    by_photo[row["versionID"]] = (score, row["faceID"])
            support = sorted(by_photo.values(), key=lambda row: (-row[0], row[1]))
            candidates.append((support[0][0], person, support))
        candidates.sort(key=lambda row: (-row[0], row[1]))
        score, person, support = candidates[0]
        competitor = candidates[1][0] if len(candidates) > 1 else -1.
        margin = min(1., max(0., score - competitor))
        diagnostics = {"similarity": min(1., max(-1., score)), "margin": margin}
        if score < PARAMETERS["similarityThreshold"]:
            return None, {"reason": "below_similarity", **diagnostics}
        if margin < PARAMETERS["personMargin"]:
            return None, {"reason": "ambiguous_person", **diagnostics}
        if len(support) >= 2:
            if support[1][0] < PARAMETERS["supportThreshold"]:
                return None, {"reason": "insufficient_independent_support", **diagnostics}
            ids = [row[1] for row in support[:2]]
        else:
            if score < PARAMETERS["singleReferenceThreshold"]:
                return None, {"reason": "single_reference_requires_stronger_match", **diagnostics}
            ids = [support[0][1]]
        return {"faceID": face["id"], "personID": person, "referenceFaceIDs": ids,
                **diagnostics}, {"reason": "matched", **diagnostics}


def resolve_same_photo(matches, faces, known_by_photo):
    """Never associate two detected faces in one photograph with the same person."""
    by_id = {face["id"]: face for face in faces}
    candidates, rejected = defaultdict(list), {}
    for match in matches:
        version = by_id[match["faceID"]]["versionID"]
        if match["personID"] in known_by_photo.get(version, set()):
            rejected[match["faceID"]] = "known_person_already_in_photo"
        else:
            candidates[(version, match["personID"])].append(match)
    accepted = []
    for entries in candidates.values():
        entries.sort(key=lambda row: (-row["similarity"], row["faceID"]))
        if len(entries) > 1 and entries[0]["similarity"] - entries[1]["similarity"] < PARAMETERS["samePhotoMargin"]:
            for row in entries: rejected[row["faceID"]] = "ambiguous_same_photo"
            continue
        accepted.append(entries[0])
        for row in entries[1:]: rejected[row["faceID"]] = "same_photo_identity_conflict"
    return sorted(accepted, key=lambda row: row["faceID"]), rejected


def build(manifest, records, recipe, preview_root, gallery, *, sample_size=2000, seed=0):
    started = time.time()
    references, known, visited, incompatible = prepare_gallery(gallery, manifest["libraryID"], recipe)
    selected = select_unvisited(manifest["items"], sample_size, seed, visited)
    if not selected:
        raise ValueError("No unvisited images remain for a new batch")
    matcher = HumanMatcher(references)
    excluded = set(gallery["excludedFaceIDs"])
    observations, candidates, proposed, outcomes, deferred = [], [], [], {}, []
    image_counts = Counter()
    for item in selected:
        record = extraction.load(Path(records) / (item["versionID"] + ".json"))
        if record.get("state") != "complete" or record.get("identity") != extraction.identity(item, recipe):
            raise ValueError("Missing or stale extraction record: " + item["versionID"])
        if not record.get("faces"): image_counts["withoutDetectedFaces"] += 1
        for raw in record.get("faces", []):
            if raw.get("versionID") != item["versionID"]:
                raise ValueError("Face references a different image version")
            face = dict(raw); face.pop("clusterID", None)
            observations.append(face)
            if face["id"] in excluded:
                outcomes[face["id"]] = {"reason": "human_reviewed_or_ignored"}
                continue
            if (face.get("embeddingStatus") != "computed" or
                    face.get("qualityDetails", {}).get("rejectionReasons")):
                outcomes[face["id"]] = {"reason": "quality_rejected"}
                deferred.append({"faceID": face["id"], "versionID": face["versionID"], "reason": "quality_rejected"})
                continue
            try:
                seeds.normalized_vector(face.get("embedding", []))
            except ValueError:
                outcomes[face["id"]] = {"reason": "invalid_embedding"}
                deferred.append({"faceID": face["id"], "versionID": face["versionID"], "reason": "invalid_embedding"})
                continue
            face["originalFacePixels"] = seeds.original_face_size(face, record.get("decode", {}))
            candidates.append(face)
            match, outcome = matcher.match(face)
            outcomes[face["id"]] = outcome
            if match: proposed.append(match)
    if len({face["id"] for face in observations}) != len(observations):
        raise ValueError("Duplicate face ID in cached records")
    matches, conflicts = resolve_same_photo(proposed, candidates, known)
    for face_id, reason in conflicts.items(): outcomes[face_id] = {**outcomes[face_id], "reason": reason}
    matched = {row["faceID"] for row in matches}
    unknown = []
    for face in candidates:
        if face["id"] in matched: continue
        if all(value > PARAMETERS["reviewMinFacePixelsExclusive"] for value in face["originalFacePixels"]):
            unknown.append(face)
        else:
            deferred.append({"faceID": face["id"], "versionID": face["versionID"], "reason": "unmatched_small_face"})
    clusters, clustering = seeds.cluster_faces(unknown)
    emitted = [face for face in candidates if face["id"] in matched] + unknown
    versions = sorted(item["versionID"] for item in selected)
    code_hash = hashlib.sha256(Path(__file__).read_bytes()).hexdigest()
    cluster_hash = hashlib.sha256(Path(seeds.__file__).read_bytes()).hexdigest()
    run_id = "people-recognition-" + extraction.digest({"library": manifest["libraryID"], "recipe": recipe,
        "versions": versions, "seed": seed, "method": METHOD, "parameters": PARAMETERS,
        "gallery": gallery["galleryFingerprint"], "code": code_hash, "clusterCode": cluster_hash})[:32]
    envelope = {"format": "xmediahub.people.v1", "libraryID": manifest["libraryID"], "runID": run_id,
                "recipe": recipe, "previewRoot": preview_root.rstrip("/"), "processedVersionIDs": versions,
                "faces": [{key: face[key] for key in ("id", "versionID", "bbox", "quality", "preview", "embedding", "clusterID")
                           if key in face} for face in sorted(emitted, key=lambda face: face["id"])],
                "clusters": clusters,
                "reviewBatch": {"title": "人物匹配 · 新一批 " + format(len(selected), ",") + " 张",
                                "selectedImages": len(selected), "minFacePixels": 256, "method": METHOD,
                                "detectedFaces": len(observations), "deferredFaces": len(deferred), "reviewFaces": len(unknown)},
                "recognition": {"galleryFingerprint": gallery["galleryFingerprint"], "method": METHOD, "matches": matches}}
    audit = {"state": "awaiting_labels", "runID": run_id, "method": METHOD, "parameters": PARAMETERS,
             "recipe": recipe, "codeSHA256": code_hash, "clusterCodeSHA256": cluster_hash,
             "galleryFingerprint": gallery["galleryFingerprint"], "seed": seed,
             "selectedImages": len(selected), "selectedVersionIDs": versions,
             "previouslyVisitedImages": len(visited), "sourceCounts": dict(Counter(item["sourceID"] for item in selected)),
             "processed": len(selected), "failed": 0, "humanReferenceFaces": len(references),
             "humanReferencePeople": len(matcher.people), "incompatibleReferenceFaces": incompatible,
             "detectedFaces": len(observations), "qualityEligibleFaces": len(candidates),
             "matchedFaces": len(matches), "matchedImages": len({face["versionID"] for face in candidates if face["id"] in matched}),
             "matchedPeople": len({row["personID"] for row in matches}),
             "matchedByPerson": dict(Counter(row["personID"] for row in matches)),
             "reviewFaces": len(unknown), "reviewImages": len({face["versionID"] for face in unknown}),
             "reviewGroups": len(clusters), "clustering": clustering,
             "deferredFaces": len(deferred), "deferred": deferred,
             "outcomeCounts": dict(Counter(row["reason"] for row in outcomes.values())),
             "faceOutcomes": outcomes, "imagesWithoutDetectedFaces": image_counts["withoutDetectedFaces"],
             "humanLabelsWritten": 0, "machineMatchesPromotedToReferences": 0,
             "descriptionTasksPaused": True, "elapsed": time.time() - started}
    return envelope, audit


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ("manifest", "records", "recipe-json", "preview-mac-root", "gallery", "state"):
        parser.add_argument("--" + key, required=True)
    parser.add_argument("--sample-size", "--count", type=int, default=2000)
    parser.add_argument("--seed", type=int, required=True)
    args = parser.parse_args()
    manifest = json.loads(Path(args.manifest).read_text())
    gallery = json.loads(Path(args.gallery).read_text())
    recipe = json.loads(Path(args.recipe_json).read_text())["recipe"]
    envelope, audit = build(manifest, args.records, recipe, args.preview_mac_root, gallery,
                            sample_size=args.sample_size, seed=args.seed)
    state = Path(args.state); state.mkdir(parents=True, exist_ok=True)
    extraction.pictures.write(state / "people.json", envelope)
    extraction.pictures.write(state / "audit.json", audit)
    extraction.pictures.write(state / "progress.json", {key: value for key, value in audit.items()
                                                       if key not in ("faceOutcomes", "selectedVersionIDs", "deferred")})
    print(json.dumps({key: audit[key] for key in ("state", "selectedImages", "matchedFaces", "reviewFaces", "reviewGroups", "deferredFaces")}, ensure_ascii=False))


if __name__ == "__main__":
    main()
