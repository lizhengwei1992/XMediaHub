import json
import math
from pathlib import Path
import tempfile
import unittest

import face_seed_batch as batch
import face_enrichment as extraction


def face(name, version, angle=0, quality=1, box=None):
    radians = math.radians(angle)
    return {"id": name, "versionID": version, "quality": quality,
            "embedding": [math.cos(radians), math.sin(radians)] + [0.] * 126,
            "embeddingStatus": "computed", "qualityDetails": {"rejectionReasons": []},
            "bbox": box or [.1, .2, .3, .3], "preview": name + ".jpg"}


def decode(size=(1000, 2000)):
    return {"originalSize": list(reversed(size)), "orientedSize": list(size),
            "analysisSize": [800, 1600], "coordinateSpace": "exif_corrected_normalized_top_left"}


class SeedSelectionTests(unittest.TestCase):
    def test_sampling_precedes_face_filter_and_is_order_independent(self):
        items = [{"versionID": str(i), "kind": "image"} for i in range(1200)]
        items.append({"versionID": "video", "kind": "video"})
        first = batch.select_items(items, 1000, 42)
        self.assertEqual(len(first), 1000)
        self.assertEqual(first, batch.select_items(list(reversed(items)), 1000, 42))
        self.assertNotEqual(first, batch.select_items(items, 1000, 43))
        self.assertEqual(len(batch.select_items(items[:4], 1000, 42)), 4)

    def test_uses_oriented_original_dimensions_not_analysis_or_preview(self):
        value = face("a", "v", box=[.1, .1, .26, .13])
        self.assertEqual(batch.original_face_size(value, decode()), [260., 260.])
        accepted, rejected = batch.filter_record({"faces": [value], "decode": decode()})
        self.assertEqual(len(accepted), 1)
        self.assertFalse(rejected)
        # Swapping back to the raw EXIF dimensions would incorrectly accept this.
        value["bbox"] = [.1, .1, .2, .3]
        self.assertEqual(len(batch.filter_record({"faces": [value], "decode": decode()})[0]), 0)

    def test_size_is_strict_on_both_dimensions_and_clips_visible_box(self):
        for box in ([0., 0., .256, .4], [0., 0., .4, .128], [.8, .1, .4, .4]):
            accepted, rejected = batch.filter_record({"faces": [face("a", "v", box=box)], "decode": decode()})
            self.assertFalse(accepted)
            self.assertEqual(rejected["face_not_larger_than_minimum"], 1)
        with self.assertRaisesRegex(ValueError, "coordinate"):
            batch.original_face_size(face("a", "v"), {"orientedSize": [1000, 2000]})

    def test_quality_and_feature_checks_are_retained(self):
        a, b = face("a", "one"), face("b", "two")
        a["qualityDetails"]["rejectionReasons"] = ["blurred_alignment"]
        b["embedding"] = [0.] * 128
        accepted, rejected = batch.filter_record({"faces": [a, b], "decode": decode()})
        self.assertFalse(accepted)
        self.assertEqual(rejected, {"quality_rejected": 1, "invalid_embedding": 1})


class SeedClusteringTests(unittest.TestCase):
    def test_common_clear_anchor_accommodates_pose_variation(self):
        values = [face("anchor", "one", 0, 1), face("left", "two", 30, .9), face("right", "three", -30, .8)]
        old = [dict(value) for value in values]
        extraction.cluster(old, .6)
        self.assertNotIn("clusterID", old[-1])
        groups, stats = batch.cluster_faces(values)
        self.assertEqual(len(groups), 1)
        self.assertEqual(stats["groupSizes"], [3])
        self.assertAlmostEqual(groups[0]["minimumSimilarity"], .5)
        self.assertEqual(len({value["clusterID"] for value in values}), 1)

    def test_chain_cannot_drift_beyond_fixed_anchor(self):
        values = [face("a", "one", 0, 1), face("b", "two", 40, .9), face("c", "three", 80, .8)]
        groups, stats = batch.cluster_faces(values)
        self.assertEqual(len(groups), 1)
        self.assertEqual(values[0]["clusterID"], values[1]["clusterID"])
        self.assertNotIn("clusterID", values[2])
        self.assertEqual(stats["singletons"], 1)

    def test_same_photo_and_distinct_confirmed_identities_cannot_merge(self):
        values = [face("a", "one", 0, 1), face("b", "one", 60, .9), face("c", "two", 0, .8)]
        batch.cluster_faces(values)
        self.assertEqual(values[0]["clusterID"], values[2]["clusterID"])
        self.assertNotIn("clusterID", values[1])
        values = [face("a", "one"), face("b", "two")]
        groups, _ = batch.cluster_faces(values, labels={"a": "person1", "b": "person2"})
        self.assertFalse(groups)

    def test_equal_match_to_two_supported_distinguishable_groups_stays_unassigned(self):
        values = [face("a", "one", -40, 1), face("a2", "one2", -40, .99),
                  face("b", "two", 40, .9), face("b2", "two2", 40, .89),
                  face("bridge", "three", 0, .8)]
        groups, stats = batch.cluster_faces(values)
        self.assertNotIn("clusterID", values[-1])
        self.assertEqual(stats["ambiguousFaces"], 1)
        self.assertEqual(len(groups), 2)

    def test_later_similar_anchor_does_not_cause_transitive_identity_merging(self):
        values = [face("a", "one", -40, 1), face("bridge", "three", 0, .9), face("b", "two", 40, .8)]
        groups, stats = batch.cluster_faces(values)
        self.assertEqual(stats["groupSizes"], [2])
        self.assertFalse(values[0].get("clusterID") and values[0].get("clusterID") == values[-1].get("clusterID"))
        self.assertEqual(len(groups), 1)

    def test_deterministic_order_and_stale_membership_removed(self):
        values = [face("a", "one", 0), face("b", "two", 10), face("c", "three", 160)]
        values[-1]["clusterID"] = "old"
        other = [dict(value) for value in reversed(values)]
        self.assertEqual(batch.cluster_faces(values), batch.cluster_faces(other))
        self.assertNotIn("clusterID", values[-1])

    def test_multi_view_confirmed_references_only_produce_suggestions(self):
        query = face("q", "q", 35)["embedding"]
        references = {"p1": [face("a", "a", -30)["embedding"], face("b", "b", 30)["embedding"]],
                      "p2": [face("c", "c", 160)["embedding"]]}
        suggested = batch.suggest_from_confirmed(query, references)
        self.assertEqual(suggested["personID"], "p1")
        self.assertTrue(suggested["requiresConfirmation"])
        self.assertEqual(suggested["status"], "suggested")
        references["p2"] = [query]
        self.assertEqual(batch.suggest_from_confirmed(query, references)["status"], "ambiguous")
        self.assertIsNone(batch.suggest_from_confirmed(query, {})["personID"])


class SeedEnvelopeTests(unittest.TestCase):
    def fixture(self, root):
        items = []
        for index in range(3):
            item = {"assetID": "asset" + str(index), "versionID": "v" + str(index), "kind": "image",
                    "sourceID": "source", "byteSize": 123, "modifiedAtMS": 1, "sampleDigest": "test"}
            items.append(item)
            faces = [face("f" + str(index), item["versionID"])] if index < 2 else []
            record = {"state": "complete", "identity": extraction.identity(item, "existing-recipe"),
                      "faces": faces, "decode": decode()}
            (root / (item["versionID"] + ".json")).write_text(json.dumps(record))
        return {"libraryID": "library", "items": items}

    def test_reuses_ids_and_recipe_keeps_no_face_images_in_audit(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory); manifest = self.fixture(root)
            envelope, audit = batch.build(manifest, root, "existing-recipe", "/preview/existing-recipe", seed=42)
            self.assertEqual(envelope["recipe"], "existing-recipe")
            self.assertEqual({face["id"] for face in envelope["faces"]}, {"f0", "f1"})
            self.assertEqual(envelope["processedVersionIDs"], ["v0", "v1", "v2"])
            self.assertEqual(envelope["reviewBatch"]["selectedImages"], 3)
            self.assertEqual(audit["imagesWithoutDetectedFaces"], 1)
            self.assertEqual(audit["labelsPropagated"], 0)
            self.assertTrue(audit["descriptionTasksPaused"])
            before = (root / "v0.json").read_text()
            second, _ = batch.build(manifest, root, "existing-recipe", "/preview/existing-recipe", seed=42)
            self.assertEqual(envelope, second)
            self.assertEqual(before, (root / "v0.json").read_text())

    def test_stale_record_aborts_instead_of_claiming_processed(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory); manifest = self.fixture(root)
            with self.assertRaisesRegex(ValueError, "stale"):
                batch.build(manifest, root, "changed-recipe", "/preview", seed=42)


if __name__ == "__main__":
    unittest.main()
