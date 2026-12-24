import unittest
from voice_seed_batch import source_windows, quality_tier, complete_link_groups


class Vector:
    def __init__(self, index, similarities):
        self.index, self.similarities = index, similarities

    def __matmul__(self, other):
        return self.similarities[self.index][other.index]


class VoiceSeeds(unittest.TestCase):
    def test_short_and_long_windows_never_overlap_or_escape(self):
        for duration in (5, 20, 40, 100, 600, 2200):
            windows = source_windows(duration, 20)
            self.assertTrue(windows)
            for a, b in windows:
                self.assertGreaterEqual(a, 0)
                self.assertLessEqual(b, duration)
                self.assertLessEqual(b-a, 20)
            for (_, b), (c, _) in zip(windows, windows[1:]):
                self.assertLessEqual(b, c)

    def test_similarity_chain_does_not_merge_distinct_endpoints(self):
        similarities = [[1,.8,.3],[.8,1,.8],[.3,.8,1]]
        self.assertEqual(complete_link_groups([Vector(i,similarities) for i in range(3)]), [[0,1],[2]])

    def test_quality_does_not_treat_noisy_or_unstable_as_good(self):
        metrics = dict(durationSeconds=4,clipFraction=0,rmsDBFS=-20,dnsSig=3.7,dnsBak=4,dnsOvr=3.6,halfSimilarity=.8)
        self.assertEqual(quality_tier(metrics)[0], 'good')
        self.assertEqual(quality_tier(dict(metrics,halfSimilarity=.2))[0], 'review')
        self.assertEqual(quality_tier(dict(metrics,clipFraction=.02))[0], 'poor')
        self.assertEqual(quality_tier(dict(metrics,dnsOvr=1.5))[0], 'poor')


if __name__ == '__main__':
    unittest.main()
