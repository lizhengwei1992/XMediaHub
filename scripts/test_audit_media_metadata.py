import hashlib
import importlib.util
import os
from pathlib import Path
import sys
import tempfile
import unittest

spec = importlib.util.spec_from_file_location('audit_media_metadata', Path(__file__).with_name('audit-media-metadata.py'))
audit = importlib.util.module_from_spec(spec)
spec.loader.exec_module(audit)


class MetadataAuditTests(unittest.TestCase):
    def test_sampler_is_reproducible_and_covers_rare_strata(self):
        records = []
        for group, count in [('.jpg', 40), ('.heic', 3), ('.mov', 1)]:
            for i in range(count):
                records.append({'id':group+str(i), 'root_index':0, 'directory_group':'test',
                                'extension':group, 'directory_year':'2024'})
        one = audit.select_samples(records, 10, 42)
        two = audit.select_samples(list(reversed(records)), 10, 42)
        self.assertEqual(one, two)
        self.assertEqual({r['extension'] for r in one}, {'.jpg','.heic','.mov'})
        self.assertEqual(len({r['id'] for r in one}), 10)

    def test_scanner_excludes_symlinks_hidden_files_and_recycle(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            for name in ['a.jpg','.private.jpg','notes.txt']:
                (root/name).write_bytes(b'fixture')
            (root/'#recycle').mkdir()
            (root/'link.jpg').symlink_to(root/'a.jpg')
            self.assertEqual(audit.scan_one(root), [{'name':'a.jpg','directory':False}])

    def test_capture_candidates_preserve_unknown_timezone_and_zero_coordinates(self):
        raw = {'ExifIFD:DateTimeOriginal':'2020:01:02 03:04:05',
               'Composite:SubSecDateTimeOriginal':'2020:01:02 03:04:05.123+08:00',
               'ExifIFD:ExposureTime':0.01,'GPS:GPSLatitude':0,'GPS:GPSLongitude':0}
        result = audit.normalize(raw,{})
        self.assertEqual(len(result['time_candidates']),2)
        self.assertEqual(result['time_candidates'][0]['timezone_status'],'unspecified')
        self.assertEqual(result['time_candidates'][1]['timezone_status'],'explicit_offset')
        self.assertEqual([x['value'] for x in result['location_candidates']],[0,0])

    def test_fingerprint_matches_app_algorithm_without_modifying_source(self):
        with tempfile.TemporaryDirectory() as folder:
            for size in [10,65536,65537,150000]:
                path = Path(folder)/str(size)
                data = bytes(x % 251 for x in range(size))
                path.write_bytes(data)
                before = path.stat()
                h = hashlib.sha256(f'{size}:{before.st_mtime_ns}'.encode())
                h.update(data[:65536])
                if size>65536:h.update(data[-65536:])
                result = audit.fingerprint_one(path)
                self.assertEqual(result['fingerprint'],h.hexdigest())
                self.assertFalse(result['is_full_content_hash'])
                self.assertEqual(path.read_bytes(),data)
                self.assertEqual(before.st_mtime_ns,path.stat().st_mtime_ns)

    def test_fingerprint_refuses_symlink(self):
        with tempfile.TemporaryDirectory() as folder:
            source=Path(folder)/'original';source.write_bytes(b'fixture')
            link=Path(folder)/'link';link.symlink_to(source)
            with self.assertRaises(OSError):audit.fingerprint_one(link)

    def test_bit_depth_and_focus_distance_are_not_depth_maps(self):
        raw={'PNG:BitDepth':8,'Apple:AFMeasuredDepth':2.4,'XMP-depthData:DepthDataVersion':'1.0'}
        result=audit.normalize(raw,{})
        self.assertEqual(result['auxiliary_candidates'],[{'tag':'XMP-depthData:DepthDataVersion','value':'1.0'}])
        self.assertIn({'tag':'PNG:BitDepth','value':8},result['color_candidates'])
        self.assertIn({'tag':'Apple:AFMeasuredDepth','value':2.4},result['capture_candidates'])

    def test_profile_and_filesystem_dates_are_not_capture_candidates(self):
        raw={'MacOS:MDItemFSCreationDate':'1970:01:01 08:00:00+08:00',
             'ICC-header:ProfileDateTime':'2022:01:01 12:00:00','QuickTime:CreateDate':'2020:01:02 00:00:00'}
        dates=audit.normalize(raw,{})['time_candidates']
        self.assertEqual([x['role'] for x in dates],['filesystem_or_index','color_profile','container_created'])
        self.assertIsNone(dates[0]['capture_candidate_priority'])
        self.assertIsNone(dates[1]['capture_candidate_priority'])
        self.assertEqual(dates[2]['capture_candidate_priority'],40)
        self.assertTrue(dates[0]['possible_placeholder_or_epoch'])

    def test_timeout_is_distinct_from_missing_tool(self):
        slow=audit.bounded([sys.executable,'-c','import time;time.sleep(2)'],0.1)
        missing=audit.bounded(['/nonexistent/audit-fixture-extractor'],1)
        self.assertEqual(slow['status'],'timeout')
        self.assertEqual(missing['status'],'tool_unavailable')


if __name__ == '__main__':unittest.main()
