import importlib.util
import json
from pathlib import Path
import tempfile
import unittest

spec=importlib.util.spec_from_file_location('fixture',Path(__file__).with_name('build-enrichment-fixture.py'))
f=importlib.util.module_from_spec(spec);spec.loader.exec_module(f)


class EnrichmentConversionTests(unittest.TestCase):
    def record(self):
        return {'sample':{'id':'a','relative_path':'nonexistent.heic','extension':'.heic'},'source_path':'/not-mounted/nonexistent.heic','input_fingerprint':'digest','fingerprint_method':'quick-fixture','fingerprint_stat':{'size':42,'mtime_ns':100},'input_metadata_unchanged':True,'fingerprint_check':{'matches_metadata_stat':True},'tools':{'exiftool':{'status':'ok'}},'raw_exiftool':{},'normalized':{}}

    def test_time_precision_and_unknown_zone_remain_explicit(self):
        self.assertEqual(f.timestamp('2026:11:19 12:19:03.03Z')['utc'],'2026-11-19T12:19:03.030000Z')
        value=f.timestamp('2026:11:19 12:19:03')
        self.assertEqual(value['timezoneStatus'],'unknown');self.assertNotIn('utc',value)
        self.assertIsNone(f.timestamp('0000:00:00 00:00:00'))
        self.assertIsNone(f.timestamp('12:30:00'))
        self.assertIsNone(f.timestamp('2026-01-01T12:00:00+00:99'))

    def test_fixture_never_opens_original_and_keeps_missing_distinct(self):
        with tempfile.TemporaryDirectory() as root:
            r=self.record();b=f.Builder(root,[r]);b.metadata(r);fixture=b.finish()
            self.assertFalse(b.report['source_media_opened'])
            self.assertFalse(fixture['snapshot']['locations'][0]['available'])
            self.assertEqual(next(p['status'] for p in b.enrichment['properties'] if p['field']=='technical.streams'),'not_run')
            self.assertEqual(next(p['status'] for p in b.enrichment['properties'] if p['field']=='capture.location'),'not_present')
            r['tools']['exiftool']['status']='timeout';b=f.Builder(root,[r]);b.metadata(r)
            self.assertEqual(next(p['status'] for p in b.enrichment['properties'] if p['field']=='capture.location'),'failed')

    def test_stale_metadata_and_unverified_vision_are_not_trusted(self):
        with tempfile.TemporaryDirectory() as root:
            r=self.record();r['fingerprint_check']['matches_metadata_stat']=False
            with self.assertRaises(ValueError): f.Builder(root,[r])
            r=self.record();b=f.Builder(root,[r]);path=Path(root)/'vision.json'
            path.write_text(json.dumps({'source_path':r['source_path'],'status':'completed','ocr':{'status':'completed','value':[{'text':'abc','box':{'x':0,'y':0,'width':.2,'height':.2}}]}}))
            b.vision(path)
            self.assertEqual(next(p['status'] for p in b.enrichment['properties'] if p['field']=='visual.ocr'),'uncertain')

    def test_outside_frame_boxes_are_preserved_but_not_indexed(self):
        self.assertIsNone(f.clean_box([-.01,0,.5,.5]))
        self.assertIsNone(f.clean_box([.8,.8,.5,.5]))
        self.assertEqual(f.clean_box([0,0,1,1]),{'x':0,'y':0,'width':1,'height':1})

    def test_signed_gps_does_not_invent_a_geodetic_datum(self):
        with tempfile.TemporaryDirectory() as root:
            r=self.record();r['raw_exiftool']={'Composite:GPSLatitude':-12.5,'Composite:GPSLongitude':34.2}
            b=f.Builder(root,[r]);b.metadata(r)
            value=next(p['value'] for p in b.enrichment['properties'] if p['field']=='capture.location')
            self.assertIsNone(value['declaredDatum']);self.assertEqual(value['coordinateSystem'],'unspecified')
            self.assertEqual(value['latitude'],-12.5)
            r['raw_exiftool']['GPS:GPSMapDatum']='TOKYO';b=f.Builder(root,[r]);b.metadata(r)
            self.assertEqual(next(p['value']['coordinateSystem'] for p in b.enrichment['properties'] if p['field']=='capture.location'),'TOKYO')


if __name__=='__main__':unittest.main()
