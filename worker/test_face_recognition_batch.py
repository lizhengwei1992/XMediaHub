import copy
import json
import math
from pathlib import Path
import tempfile
import unittest

import face_enrichment as extraction
import face_recognition_batch as batch
from test_face_seed_batch import face, decode


def reference(name, person, version, angle=0, recipe="recipe"):
    return {"faceID": name, "personID": person, "versionID": version, "recipe": recipe,
            "quality": 1., "embedding": face(name, version, angle)["embedding"]}


def gallery(refs=None):
    refs = refs if refs is not None else [reference("a1", "a", "a-v1"), reference("a2", "a", "a-v2", 10),
                                         reference("b1", "b", "b-v1", 150), reference("b2", "b", "b-v2", 160)]
    return {"format": "xmediahub.people-gallery.v1", "libraryID": "library", "galleryFingerprint": "fingerprint",
            "exemplars": refs, "visitedVersionIDs": [], "excludedFaceIDs": [row["faceID"] for row in refs],
            "knownFaces": [{key: row[key] for key in ("faceID", "versionID", "personID")} for row in refs]}


def matcher(refs=None):
    rows, _, _, _ = batch.prepare_gallery(gallery(refs), "library", "recipe")
    return batch.HumanMatcher(rows)


class MatchingTests(unittest.TestCase):
    def test_two_references_and_margin_are_required(self):
        match, result = matcher().match(face("query", "q-v", 5))
        self.assertEqual(match["personID"], "a")
        self.assertEqual(set(match["referenceFaceIDs"]), {"a1", "a2"})
        self.assertGreater(match["margin"], .08)
        self.assertEqual(result["reason"], "matched")
        refs = [reference("a", "a", "a1", -20), reference("a2", "a", "a2", -25),
                reference("b", "b", "b1", 20), reference("b2", "b", "b2", 25)]
        match, result = matcher(refs).match(face("q", "q-v", 0))
        self.assertIsNone(match)
        self.assertEqual(result["reason"], "ambiguous_person")

    def test_one_good_reference_cannot_overrule_missing_support(self):
        refs = [reference("a1", "a", "a1", 0), reference("a2", "a", "a2", 100)]
        match, result = matcher(refs).match(face("q", "q", 0))
        self.assertIsNone(match)
        self.assertEqual(result["reason"], "insufficient_independent_support")
        # Two records from the same source photo count as one independent view.
        refs = [reference("a1", "a", "same-photo", 0), reference("a2", "a", "same-photo", 0)]
        match, result = matcher(refs).match(face("q", "q", 40))
        self.assertIsNone(match)
        self.assertEqual(result["reason"], "single_reference_requires_stronger_match")

    def test_single_reference_requires_point_eight_and_low_similarity_is_unknown(self):
        refs = [reference("a1", "a", "a1", 0)]
        self.assertIsNotNone(matcher(refs).match(face("q", "q", 20))[0])
        self.assertIsNone(matcher(refs).match(face("q", "q", 40))[0])
        self.assertEqual(matcher(refs).match(face("q", "q", 90))[1]["reason"], "below_similarity")

    def test_gallery_rejects_machine_reference_and_cross_library(self):
        value = gallery(); value["exemplars"][0]["origin"] = "automatic"
        with self.assertRaisesRegex(ValueError, "human"):
            batch.prepare_gallery(value, "library", "recipe")
        value = gallery(); value["knownFaces"] = value["knownFaces"][1:]
        with self.assertRaisesRegex(ValueError, "human"):
            batch.prepare_gallery(value, "library", "recipe")
        with self.assertRaisesRegex(ValueError, "identity"):
            batch.prepare_gallery(gallery(), "other", "recipe")

    def test_only_compatible_model_recipe_vectors_are_used(self):
        refs = [reference("a1", "a", "v1", recipe="old"), reference("b1", "b", "v2")]
        rows, known, visited, incompatible = batch.prepare_gallery(gallery(refs), "library", "recipe")
        self.assertEqual([row["personID"] for row in rows], ["b"])
        self.assertEqual(incompatible, 1)
        self.assertEqual(visited, {"v1", "v2"})
        self.assertEqual(known["v1"], {"a"})
        with self.assertRaisesRegex(ValueError, "compatible"):
            batch.prepare_gallery(gallery(refs[:1]), "library", "recipe")

    def test_invalid_vectors_rejected(self):
        value = gallery(); value["exemplars"][0]["embedding"] = [0.] * 128
        with self.assertRaisesRegex(ValueError, "normalized"):
            batch.prepare_gallery(value, "library", "recipe")
        with self.assertRaisesRegex(ValueError, "finite"):
            matcher().match({"embedding": [float("nan")] * 128})

    def test_same_photo_conflicts_are_not_assigned_twice(self):
        faces = [face("x", "photo"), face("y", "photo"), face("z", "other")]
        rows = [{"faceID": "x", "personID": "a", "similarity": .95},
                {"faceID": "y", "personID": "a", "similarity": .92},
                {"faceID": "z", "personID": "a", "similarity": .99}]
        accepted, rejects = batch.resolve_same_photo(rows, faces, {})
        self.assertEqual([row["faceID"] for row in accepted], ["z"])
        self.assertEqual(set(rejects.values()), {"ambiguous_same_photo"})
        rows[1]["similarity"] = .72
        accepted, rejects = batch.resolve_same_photo(rows, faces, {})
        self.assertEqual([row["faceID"] for row in accepted], ["x", "z"])
        accepted, rejects = batch.resolve_same_photo(rows, faces, {"photo": {"a"}})
        self.assertEqual([row["faceID"] for row in accepted], ["z"])
        self.assertEqual(rejects["x"], "known_person_already_in_photo")


class IncrementalBatchTests(unittest.TestCase):
    def fixture(self, root):
        items = []
        values = [[face("match", "v0", 5, box=[0, 0, .1, .1])],
                  [face("unknown", "v1", 80)],
                  [face("unknown-small", "v2", 80, box=[0, 0, .1, .1])],
                  [], [face("ignored", "v4", 5)], [face("poor", "v5", 5)]]
        values[-1][0]["embeddingStatus"] = "quality_rejected"
        for index, faces in enumerate(values):
            item = {"assetID": "asset" + str(index), "versionID": "v" + str(index), "kind": "image",
                    "sourceID": "source", "byteSize": 100, "modifiedAtMS": 1, "sampleDigest": "abc"}
            items.append(item)
            record = {"state": "complete", "identity": extraction.identity(item, "recipe"), "faces": faces, "decode": decode()}
            (root / (item["versionID"] + ".json")).write_text(json.dumps(record))
        return {"libraryID": "library", "items": items}

    def test_deterministic_two_thousand_new_photos_without_rescanning(self):
        items = [{"versionID": str(i), "kind": "image"} for i in range(4000)]
        visited = {str(i) for i in range(1200)}
        selected = batch.select_unvisited(items, 2000, 123, visited)
        self.assertEqual(len(selected), 2000)
        self.assertFalse(visited & {item["versionID"] for item in selected})
        self.assertEqual(selected, batch.select_unvisited(items[::-1], 2000, 123, visited))

    def test_recognizes_small_clear_faces_but_defers_small_unknowns(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory); manifest = self.fixture(root); g = gallery()
            g["excludedFaceIDs"].append("ignored")
            previous = copy.deepcopy(g)
            envelope, audit = batch.build(manifest, root, "recipe", "/previews/recipe", g, seed=42)
            self.assertEqual(g, previous)  # Machine results never become exemplars.
            self.assertEqual(envelope["recognition"]["galleryFingerprint"], "fingerprint")
            self.assertEqual([row["faceID"] for row in envelope["recognition"]["matches"]], ["match"])
            self.assertEqual({row["id"] for row in envelope["faces"]}, {"match", "unknown"})
            self.assertEqual(len(envelope["processedVersionIDs"]), 6)
            self.assertEqual(audit["imagesWithoutDetectedFaces"], 1)
            self.assertEqual(audit["matchedFaces"], 1)
            self.assertEqual(audit["reviewFaces"], 1)
            self.assertEqual(audit["deferredFaces"], 2)
            self.assertEqual(envelope["reviewBatch"]["detectedFaces"], 5)
            self.assertEqual(envelope["reviewBatch"]["deferredFaces"], 2)
            self.assertEqual(envelope["reviewBatch"]["reviewFaces"], 1)
            self.assertEqual(audit["outcomeCounts"]["human_reviewed_or_ignored"], 1)
            self.assertTrue(audit["descriptionTasksPaused"])
            self.assertEqual(audit["machineMatchesPromotedToReferences"], 0)
            second, _ = batch.build(manifest, root, "recipe", "/previews/recipe", g, seed=42)
            self.assertEqual(envelope, second)

    def test_visited_and_manual_photos_skipped_even_with_missing_explicit_visit(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory); manifest = self.fixture(root); g = gallery()
            g["visitedVersionIDs"] = ["v0", "v1"]
            g["knownFaces"].append({"faceID": "manual-without-vector", "versionID": "v2", "personID": "a"})
            envelope, audit = batch.build(manifest, root, "recipe", "/previews/recipe", g, seed=42)
            self.assertEqual(envelope["processedVersionIDs"], ["v3", "v4", "v5"])
            self.assertEqual(audit["selectedImages"], 3)

    def test_stale_or_wrong_recipe_record_fails_without_partial_success(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory); manifest = self.fixture(root)
            path = root / "v5.json"; record = json.loads(path.read_text()); record["identity"]["sampleDigest"] = "stale"
            path.write_text(json.dumps(record))
            with self.assertRaisesRegex(ValueError, "stale"):
                batch.build(manifest, root, "recipe", "/preview", gallery(), seed=42)


if __name__ == "__main__":
    unittest.main()
