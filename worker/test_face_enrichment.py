import math
import unittest

import face_enrichment as faces


def sample(name, version, angle, quality=1, eligible=True):
    radians = math.radians(angle)
    return {"id": name, "versionID": version, "quality": quality,
            "embedding": [math.cos(radians), math.sin(radians)] + [0] * 126,
            "embeddingStatus": "computed" if eligible else "quality_rejected"}


class FaceClusteringTests(unittest.TestCase):
    def test_same_image_cannot_link_and_low_quality_remains_unassigned(self):
        data = [sample("a", "one", 0), sample("b", "one", 0), sample("c", "two", 0),
                sample("low", "three", 0, eligible=False)]
        clusters = faces.cluster(data)
        self.assertEqual(len(clusters), 1)
        self.assertNotEqual(data[0].get("clusterID"), data[1].get("clusterID"))
        self.assertNotIn("clusterID", data[3])
        self.assertEqual(clusters[0]["minimumSimilarity"], 1)

    def test_similarity_chain_does_not_merge_incompatible_endpoints(self):
        data = [sample("a", "one", 0, .8), sample("b", "two", 40, 1), sample("c", "three", 80, .7)]
        groups = faces.cluster(data, .6)
        self.assertEqual(len(groups), 1)
        self.assertEqual(data[0]["clusterID"], data[1]["clusterID"])
        self.assertNotIn("clusterID", data[2])
        self.assertGreaterEqual(groups[0]["minimumSimilarity"], .6)

    def test_deterministic_order_and_isolated_vectors(self):
        first = [sample("a", "one", 0), sample("b", "two", 10), sample("c", "three", 150)]
        second = [dict(x) for x in reversed(first)]
        self.assertEqual(faces.cluster(first), faces.cluster(second))
        self.assertNotIn("clusterID", first[-1])
        self.assertEqual(faces.cluster([]), [])

    def test_invalid_vectors_rejected(self):
        value = sample("a", "one", 0); value["embedding"] = [0] * 128
        with self.assertRaisesRegex(ValueError, "Zero"): faces.cluster([value])


if __name__ == "__main__": unittest.main()
