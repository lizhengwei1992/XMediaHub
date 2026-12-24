import importlib.util
from pathlib import Path
import unittest
import hashlib
import tempfile
spec=importlib.util.spec_from_file_location("collect",Path(__file__).with_name("collect-picture-evidence.py"))
module=importlib.util.module_from_spec(spec);spec.loader.exec_module(module)

class PhotoEvidenceTests(unittest.TestCase):
 def setUp(self):
  self.item={"versionID":"v1","assetID":"a1","byteSize":12,"modifiedAtMS":7,"sampleDigest":"a"*64}
 def test_capture_offset_and_subsecond_preserved(self):
  rows=module.properties(self.item,None,{"ExifIFD:DateTimeOriginal":"2026:06:05 10:11:12.123","ExifIFD:OffsetTimeOriginal":"+08:00"},None)
  time=rows["capture.time"]["value"]
  self.assertEqual(time["offsetMinutes"],480);self.assertEqual(time["timezoneStatus"],"known_offset");self.assertEqual(time["precision"],"subsecond")
 def test_actual_exif_composite_order_and_create_date_offset(self):
  row=module.properties(self.item,None,{"ExifIFD:DateTimeOriginal":"2026:06:05 10:11:12","Composite:SubSecDateTimeOriginal":"2026:06:05 10:11:12.456+08:00"},None)["capture.time"]["value"]
  self.assertEqual(row["precision"],"subsecond");self.assertEqual(row["offsetMinutes"],480)
  row=module.properties(self.item,None,{"ExifIFD:CreateDate":"2026:06:05 10:11:12","ExifIFD:OffsetTimeOriginal":"+08:00","ExifIFD:OffsetTimeDigitized":"+09:00"},None)["capture.time"]["value"]
  self.assertEqual(row["offsetMinutes"],540)
 def test_missing_native_results_do_not_become_absence(self):
  row=module.properties(self.item,{"status":"completed"},{},None)
  for field in ["visual.ocr","person.face_detection","visual.labels"]:
   self.assertEqual(row[field]["status"],"failed");self.assertIsNone(row[field]["value"])
 def test_new_revision_can_return_to_old_value_and_missing_gpu_does_not_regress(self):
  def row(value):return {"visual.description":{"value":value,"text":value,"status":"present","evidenceKind":"inferred","sourceTags":[]}}
  a=module.envelope(self.item,"lib",row("A"),{})["evidence"][0]["property"]
  b=module.envelope(self.item,"lib",row("B"),{"visual.description":a})["evidence"][0]["property"]
  newa=module.envelope(self.item,"lib",row("A"),{"visual.description":b})["evidence"][0]["property"]
  self.assertNotEqual(a["id"],newa["id"]);self.assertEqual(newa["supersedesID"],b["id"])
  self.assertFalse(module.envelope(self.item,"lib",row("A"),{"visual.description":newa})["evidence"])
  pending={"visual.description":{"status":"not_run","text":"未运行","value":None,"evidenceKind":"inferred","sourceTags":[]}}
  self.assertFalse(module.envelope(self.item,"lib",pending,{"visual.description":newa})["evidence"])
 def test_absence_and_failure_have_no_value(self):
  value=module.properties(self.item,{"status":"completed","ocr":{"status":"failed"}},None,None)
  self.assertEqual(value["visual.ocr"]["status"],"failed");self.assertIsNone(value["visual.ocr"]["value"])
  self.assertEqual(value["audio.transcript"]["status"],"unsupported")
 def test_gpu_result_must_match_input_fingerprint(self):
  with self.assertRaisesRegex(ValueError,"input identity"):
   module.properties(self.item,None,{}, {"state":"complete","identity":{"versionID":"v1"}})
 def test_sample_hash_boundary_matches_catalog_nonoverlapping_reads(self):
  with tempfile.TemporaryDirectory() as folder:
   p=Path(folder)/"photo.bin"
   for size in [12,65536,65537,98304,131072,200000]:
    content=bytes((x%251 for x in range(size)));p.write_bytes(content)
    sampled=content[:65536]+(content[max(65536,size-65536):] if size>65536 else b"")
    self.assertEqual(module.pictures.fingerprint(p)["sampleDigest"],hashlib.sha256(sampled).hexdigest())
if __name__=="__main__":unittest.main()
