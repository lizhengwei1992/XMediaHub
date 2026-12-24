import importlib.util
import math
from pathlib import Path
import unittest

spec = importlib.util.spec_from_file_location('face_audit', Path(__file__).with_name('audit-face-clusters.py'))
audit = importlib.util.module_from_spec(spec)
spec.loader.exec_module(audit)


class FaceAuditTests(unittest.TestCase):
    def face(self, name, angle, sample=None):
        return {'id': name, 'sample_id': sample or name,
                'embedding': [math.cos(math.radians(angle)), math.sin(math.radians(angle))]}

    def test_complete_link_does_not_merge_similarity_chain(self):
        faces = [self.face('a', 0), self.face('b', 35), self.face('c', 70)]
        groups = audit.cluster_candidates(faces, .8)
        self.assertEqual(sorted(len(group['members']) for group in groups), [1, 2])
        self.assertTrue(all(not group['verified_identity'] for group in groups))

    def test_same_image_faces_cannot_merge_even_via_third_image(self):
        faces = [self.face('a', 0, 'same'), self.face('b', 1, 'same'), self.face('c', 2)]
        for group in audit.cluster_candidates(faces, .8):
            self.assertFalse({'a', 'b'}.issubset(group['members']))

    def test_input_order_does_not_change_candidates(self):
        faces = [self.face('a', 0), self.face('b', 1), self.face('c', 100)]
        self.assertEqual(audit.cluster_candidates(faces, .8), audit.cluster_candidates(list(reversed(faces)), .8))

    def test_invalid_vectors_fail_closed(self):
        for first, second in [([1], [1, 2]), ([0], [0]), ([float('nan')], [1])]:
            with self.assertRaises(ValueError):
                audit.cosine(first, second)

    def test_sampling_preserves_rare_formats_and_seed(self):
        samples = [{'id': str(i), 'root_index': 1, 'extension': '.jpg', 'directory_year': str(2000+i)} for i in range(40)]
        samples += [{'id': 'heic', 'root_index': 1, 'extension': '.heic'}]
        chosen = audit.select_samples(samples, 4, 5, 1)
        self.assertIn('heic', [sample['id'] for sample in chosen])
        self.assertEqual(chosen, audit.select_samples(list(reversed(samples)), 4, 5, 1))


if __name__ == '__main__':
    unittest.main()
