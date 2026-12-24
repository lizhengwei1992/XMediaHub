import copy
import hashlib
from pathlib import Path
import tempfile
import unittest

from voice_clone_demo import inside, validate_spec


class CloneReferenceContractTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name).resolve()
        (self.root / 'reference.wav').write_bytes(b'unchanged-reference-fixture')
        self.ref = dict(sampleID='s1',personID='p1',sourceID='source1',startMs=1200,endMs=7200,
            audioPath='reference.wav',sha256=hashlib.sha256(b'unchanged-reference-fixture').hexdigest(),
            text='我们一起玩。',identityStatus='human-confirmed',screeningStatus='approved',
            screeningEvidence={'report':'reference-screening.json','overlap':'model-not-detected'})
        self.spec = dict(schema='xmediahub.voice-clone-demo.v1',voices=[dict(id='dad',personID='p1',
            personName='爸爸',mode='icl',references=[self.ref],lines=[dict(id='zh',language='Chinese',text='今天吃鱼。')])])

    def tearDown(self):
        self.temp.cleanup()

    def test_authorized_reference_hash_and_metadata(self):
        self.assertEqual(validate_spec(self.spec,self.root),self.spec)
        (self.root / 'reference.wav').write_bytes(b'changed')
        with self.assertRaisesRegex(ValueError,'changed'):
            validate_spec(self.spec,self.root)

    def test_machine_match_or_unreviewed_audio_cannot_be_clone_reference(self):
        for field,value in [('identityStatus','matched'),('screeningStatus','pending'),('text','')]:
            modified=copy.deepcopy(self.spec);modified['voices'][0]['references'][0][field]=value
            with self.assertRaises(ValueError):validate_spec(modified,self.root)

    def test_person_mismatch_and_cross_person_duplicate_reference_rejected(self):
        modified=copy.deepcopy(self.spec);modified['voices'][0]['references'][0]['personID']='p2'
        with self.assertRaises(ValueError):validate_spec(modified,self.root)
        second=copy.deepcopy(self.spec['voices'][0]);second.update(id='mom',personID='p2',personName='妈妈')
        second['references'][0]['personID']='p2'
        with self.assertRaises(ValueError):validate_spec(dict(self.spec,voices=self.spec['voices']+[second]),self.root)

    def test_reference_paths_cannot_escape_media_root(self):
        for path in ('../reference.wav','/tmp/outside.wav'):
            with self.assertRaises(ValueError):inside(self.root,path)
        (self.root/'escape').symlink_to(self.root.parent)
        with self.assertRaises(ValueError):inside(self.root,'escape/outside.wav')

    def test_x_vector_mode_does_not_require_fabricated_transcript(self):
        self.spec['voices'][0]['mode']='x-vector-only'
        self.spec['voices'][0]['references'][0].pop('text')
        validate_spec(self.spec,self.root)
        self.spec['voices'][0]['references'][0]['identityStatus']='matched'
        with self.assertRaises(ValueError):validate_spec(self.spec,self.root)


if __name__=='__main__':unittest.main()
