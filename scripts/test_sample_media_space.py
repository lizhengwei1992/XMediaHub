import importlib.util
from pathlib import Path
import tempfile
import unittest

spec = importlib.util.spec_from_file_location('media_space', Path(__file__).with_name('sample-media-space.py'))
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class MediaSpaceSamplingTests(unittest.TestCase):
    def test_sample_is_repeatable_unique_and_keeps_rare_strata(self):
        items = []
        for source, kind, fmt, count in [('a','video','MP4',100),('b','image','HEIC',2),('b','image','JPG',100)]:
            for i in range(count):
                items.append(dict(id=f'{source}-{fmt}-{i}',sourceID=source,kind=kind,format=fmt,directoryGroup='group',directoryYearStratum='unknown'))
        a=module.select(items,50,'seed')
        self.assertEqual(a,module.select(list(reversed(items)),50,'seed'))
        self.assertEqual(len({x['id'] for x in a}),50)
        self.assertEqual(sum(x['format']=='HEIC' for x in a),2)
        self.assertNotEqual(a,module.select(items,50,'different'))

    def test_inventory_excludes_outputs_symlinks_and_lrf(self):
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp)
            for name in ['original.HEIC','video.MP4','video.LRF','.hidden.jpg','notes.txt']:(root/name).touch()
            for name in ['xmediahub','videocut','proxy','family']:(root/name).mkdir()
            (root/'alias.jpg').symlink_to(root/'original.HEIC')
            result=module.scan_one(root)
            self.assertEqual({x['name'] for x in result['entries']},{'original.HEIC','video.MP4','family'})
            self.assertEqual(result['skipped']['lrf_proxy'],1)
            self.assertEqual(result['skipped']['symlink'],1)

    def test_clock_never_invents_zone_or_file_date(self):
        unknown=module.parse_time('2024:03:01 11:12:13','ExifIFD:DateTimeOriginal')
        self.assertEqual(unknown['timezoneStatus'],'unknown')
        self.assertNotIn('offsetMinutes',unknown)
        known=module.parse_time('2024:03:01 11:12:13-05:30','Keys:CreationDate')
        self.assertEqual(known['offsetMinutes'],-330)
        for value in ['2024:02:30 00:00:00','2024:03:01 11:12:13+14:30','1970:01:01 00:00:00']:
            self.assertIsNone(module.parse_time(value,'x'))
        record={'raw_exiftool':{'System:FileModifyDate':'2024:03:01 11:12:13'},'normalized':{'time_candidates':[module.audit.time_candidate('System:FileModifyDate','2024:03:01 11:12:13')]}}
        self.assertIsNone(module.project_metadata(record)['captureTime'])

    def test_signed_composite_coordinates_and_unknown_datum(self):
        result=module.project_metadata({'raw_exiftool':{'Composite:GPSLatitude':-12.5,'Composite:GPSLongitude':-77.0}})
        self.assertEqual(result['location']['longitude'],-77)
        self.assertNotIn('datum',result['location'])
        self.assertIsNone(module.project_metadata({'raw_exiftool':{'GPS:GPSLatitude':12.5,'GPS:GPSLongitude':77.0}})['location'])
        self.assertIsNone(module.project_metadata({'raw_exiftool':{'Composite:GPSLatitude':float('nan'),'Composite:GPSLongitude':77}})['location'])

    def test_png_native_dimensions(self):
        result=module.project_metadata({'raw_exiftool':{'PNG:ImageWidth':1080,'PNG:ImageHeight':1277}})
        self.assertEqual((result['width'],result['height']),(1080,1277))


if __name__=='__main__': unittest.main()
