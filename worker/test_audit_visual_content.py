import json
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch
import urllib.error
import urllib.request

import audit_visual_content as audit


class VisualAuditTests(unittest.TestCase):
    def test_sample_ids_cannot_escape_output_directory(self):
        for value in ['../a', '/etc/passwd', 'a/b', '.', '', 'x'*81, 'a.jpg', None]:
            with self.assertRaises(ValueError):
                audit.safe_id(value)
        self.assertEqual(audit.safe_id('abc_123-0'), 'abc_123-0')

    def test_loopback_only_without_proxy_redirect_credentials_or_query(self):
        for value in ['https://example.com', 'http://localhost', 'http://127.0.0.1@host',
                      'http://name:pass@127.0.0.1', 'http://127.0.0.1/?key=a', 'http://127.0.0.1/x']:
            with self.assertRaises(ValueError):
                audit.validate_endpoint(value)
        self.assertEqual(audit.validate_endpoint('http://127.0.0.1:8821/'), 'http://127.0.0.1:8821')
        self.assertEqual(audit.validate_endpoint('http://[::1]:8821'), 'http://[::1]:8821')
        with self.assertRaises(urllib.error.HTTPError):
            audit.NoRedirect().redirect_request(urllib.request.Request('http://127.0.0.1'), None,
                                                 302, 'redirect', {}, 'https://example.com')

    def test_full_model_identity_required_and_changes_cache_key(self):
        provenance = {'model_sha256': 'a'*64, 'mmproj_sha256': 'b'*64,
                      'runtime_binary_sha256': 'c'*64, 'runtime_version': 'llama.cpp b12359'}
        audit.validate_model_provenance(provenance)
        old = audit.sha(provenance)
        provenance['mmproj_sha256'] = 'd'*64
        self.assertNotEqual(old, audit.sha(provenance))
        for field in list(provenance):
            incomplete = {key: value for key, value in provenance.items() if key != field}
            with self.assertRaises(ValueError):
                audit.validate_model_provenance(incomplete)

    def test_preserved_pts_is_distinct_from_requested_seek(self):
        log = '[showinfo] config in time_base: 1/90000, frame_rate: 30/1\n[showinfo] n:   0 pts:  930000 pts_time:10.3333 pos: 33'
        info = audit.parse_frame_timing(log, {'index': 3, 'time_base': '1/90000', 'start_time': '2'}, {'start_time': '2'}, 8.3)
        self.assertEqual(info['source_stream_index'], 3)
        self.assertEqual(info['decoded_source_pts'], 930000)
        self.assertAlmostEqual(info['decoded_container_elapsed_seconds'], 8+1/3)
        self.assertEqual(info['requested_seek_seconds'], 8.3)

    def test_derived_cache_binds_source_seek_conversion_and_actual_bytes(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            source = root/'source.mp4'
            source.write_bytes(b'original')
            stamp = audit.fingerprint(source)
            item = {'id': 'source1', 'input_fingerprint': stamp}
            log = b'config in time_base: 1/1000, frame_rate: 30/1\nn: 0 pts: 1000 pts_time:1.0 pos: 0'
            def fake_decode(command, timeout=120):
                Path(command[-1]).write_bytes(b'jpeg-rendition')
                return SimpleNamespace(stdout=b'', stderr=log)
            with patch.object(audit, 'command', fake_decode):
                first = audit.frame_sample(source, item, {'index': 0}, {'duration': '10'}, 0, .1, root, 'ffmpeg-A')
                first_path = Path(first['frame_path'])
                first_path.write_bytes(b'corrupt')
                second = audit.frame_sample(source, item, {'index': 0}, {'duration': '10'}, 0, .1, root, 'ffmpeg-A')
                self.assertNotEqual(first['frame_path'], second['frame_path'])
                self.assertEqual(first_path.read_bytes(), b'corrupt')
                third = audit.frame_sample(source, item, {'index': 0}, {'duration': '10'}, 0, .1, root, 'ffmpeg-A')
                self.assertTrue(third['cache_reused'])
                self.assertEqual(third['frame_path'], second['frame_path'])
                changed_seek = audit.frame_sample(source, item, {'index': 0}, {'duration': '10'}, 0, .5, root, 'ffmpeg-A')
                changed_runtime = audit.frame_sample(source, item, {'index': 0}, {'duration': '10'}, 0, .1, root, 'ffmpeg-B')
                self.assertNotEqual(first['frame_cache_key'], changed_seek['frame_cache_key'])
                self.assertNotEqual(first['frame_cache_key'], changed_runtime['frame_cache_key'])
                changed_identity = {**second['cache_identity'], 'source_fingerprint': 'changed'}
                sidecar = Path(second['frame_path']).with_suffix('.frame.json')
                self.assertFalse(audit.cache_matches(sidecar, Path(second['frame_path']), changed_identity))

    def test_source_and_photo_derivative_are_authorized_and_verified(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            source = root/'source.heic'; source.write_bytes(b'original')
            image = root/'source.jpg'; image.write_bytes(b'image')
            link = root/'link.heic'; link.symlink_to(source)
            with self.assertRaises(ValueError):
                audit.contained_source(link, [root])
            item = {'id': 'photo1', 'input_fingerprint': audit.fingerprint(source), 'path': str(image)}
            old = [{'id': 'photo1', 'sha256': audit.sha_bytes(b'image')}]
            with self.assertRaises(ValueError):
                audit.photo_sample(item, source, old, root)
            current = [{'id': 'photo1', 'source_fingerprint': item['input_fingerprint'],
                        'derivative_sha256': audit.sha_bytes(b'image')}]
            result = audit.photo_sample(item, source, current, root)
            self.assertEqual(result['frame_sha256'], audit.sha_bytes(b'image'))
            image.write_bytes(b'changed')
            with self.assertRaises(ValueError):
                audit.photo_sample(item, source, current, root)


if __name__ == '__main__':
    unittest.main()
