import copy
import math
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
import importlib.util

import face_identity as identity


def emb(degrees):
    return [math.cos(math.radians(degrees)),math.sin(math.radians(degrees))]+[0.]*510


def face(name, photo, degrees, box=None):
    return {'id':name,'versionID':photo,'bbox':box or [.1,.1,.3,.3], 'quality':.9,
            'preview':name+'.jpg','embedding':emb(degrees),'originalFacePixels':[140,160]}


def ref(row,person,ignored=False):
    return {'faceID':row['id'],'versionID':row['versionID'],'bbox':row['bbox'],
            'quality':row['quality'],'personID':person,'ignored':ignored}


class FaceIdentityTests(unittest.TestCase):
    def setUp(self):
        self.faces=[face('a','photo-a',0),face('a2','photo-a2',10),face('b','photo-b',95),face('query','photo-q',6)]
        self.gallery={'format':'xmediahub.people-foundation-gallery.v2','libraryID':'library','galleryFingerprint':'fingerprint',
             'references':[ref(self.faces[0],'person-a'),ref(self.faces[1],'person-a'),ref(self.faces[2],'person-b')],
             'people':[{'id':'person-a','name':'甲','ignored':False},{'id':'person-b','name':'乙','ignored':False}],
             'rejections':[],'excludedFaceIDs':[]}
        self.model={'id':'test-model','dimension':512,'weightsSHA256':'f'*64,'preprocessing':'test'}
        self.manifest={'libraryID':'library','items':[]}

    def build(self,faces=None,gallery=None,policy=None):
        faces=copy.deepcopy(faces or self.faces)
        return identity.build_envelope(self.manifest,gallery or self.gallery,self.model,faces,
                  sorted({f['versionID'] for f in faces}),'/nas/previews',policy or {})

    def test_deep_dimensions_are_separate_from_legacy_128(self):
        self.assertEqual(len(identity.vector(emb(15))),512)
        with self.assertRaises(ValueError):identity.vector([1.]+[0.]*127)
        with self.assertRaises(ValueError):identity.vector([float('nan')]+[0.]*511)

    def test_anchor_mapping_is_one_to_one_and_rejects_ambiguity(self):
        anchors=[{'faceID':'a','bbox':[.1,.1,.2,.2]}]
        self.assertEqual(identity.anchor_mapping([[.1,.1,.2,.2]],anchors)[0]['faceID'],'a')
        self.assertEqual(identity.anchor_mapping([[.1,.1,.2,.2],[.101,.1,.2,.2]],anchors),{})
        self.assertEqual(identity.anchor_mapping([[.1,.1,.2,.2]],anchors+[{'faceID':'b','bbox':[.11,.1,.2,.2]}]),{})

    def test_known_recognition_preserves_manual_references_and_ignores_batch_history(self):
        self.gallery['visitedVersionIDs']=['photo-q']
        env,report=self.build()
        self.assertEqual(env['matches'][0]['personID'],'person-a')
        self.assertEqual(env['matches'][0]['faceID'],'query')
        self.assertTrue(set(env['matches'][0]['referenceFaceIDs']).issubset({'a','a2'}))
        self.assertEqual(len(self.gallery['references']),3)
        self.assertEqual(report['state'],'awaiting_labels')
        self.assertEqual(env['reviewFaceIDs'],[])

    def test_same_photo_does_not_block_mirror_or_other_unlabeled_faces(self):
        self.faces[-1]['versionID']='photo-a'
        env,_=self.build()
        self.assertEqual(env['matches'][0]['faceID'],'query')

    def test_rejection_of_a_can_match_b(self):
        self.faces[-1]['embedding']=emb(88)
        self.gallery['rejections']=[{'faceID':'query','personID':'person-a'}]
        env,_=self.build()
        self.assertEqual(env['matches'][0]['personID'],'person-b')

    def test_ignored_identity_matches_but_is_not_asked_again(self):
        self.gallery['people'][0]['ignored']=True
        for r in self.gallery['references']:
            if r['personID']=='person-a':r['ignored']=True
        env,report=self.build()
        self.assertEqual(len(env['matches']),1)
        self.assertEqual(report['outcomes']['ignored_match'],1)
        self.assertEqual(env['reviewFaceIDs'],[])

    def test_ambiguous_known_face_gets_named_suggestion(self):
        self.faces[-1]['embedding']=emb(52)
        env,_=self.build()
        self.assertFalse(env['matches'])
        self.assertEqual(len(env['suggestions']),1)
        self.assertIn('query',env['reviewFaceIDs'])
        self.assertEqual(len(env['clusters']),1)

    def test_unmatched_old_anchor_keeps_human_identity_and_reports_missing_feature(self):
        self.faces[0].pop('embedding')
        env,report=self.build()
        self.assertIn('a',report['missingReferenceIDs'])
        self.assertNotIn('a',env['reviewFaceIDs'])
        self.assertTrue(any(f['id']=='a' for f in env['faces']))

    def test_grouping_is_deterministic_and_does_not_chain_distant_faces(self):
        faces=[face('one','p1',0),face('two','p2',50),face('three','p3',100)]
        other=copy.deepcopy(list(reversed(faces)))
        clusters=identity.group_unknown(faces)
        self.assertGreaterEqual(len(clusters),2)
        self.assertNotEqual(faces[0]['clusterID'],faces[2]['clusterID'])
        self.assertEqual({f['id']:f['clusterID'] for f in faces},self.grouped(other))

    def test_named_suggestions_share_review_inbox_without_becoming_confirmed_identity(self):
        faces=[face('uncertain-one','p1',0),face('uncertain-two','p2',100)]
        groups=identity.group_unknown(faces,{'uncertain-one':'person-a','uncertain-two':'person-a'})
        self.assertEqual(len(groups),1)
        self.assertIsNone(groups[0]['minimumSimilarity'])
        self.assertEqual(faces[0]['clusterID'],faces[1]['clusterID'])
        self.assertFalse(any('personID' in f for f in faces))

    @staticmethod
    def grouped(faces):
        identity.group_unknown(faces)
        return {f['id']:f['clusterID'] for f in faces}

    def test_held_photo_out_and_near_duplicates_are_excluded(self):
        refs,_=identity.reference_rows(self.gallery,self.faces,512)
        matcher=identity.Matcher(refs)
        ranked=matcher.rank(self.faces[0],exclude_photo=True,duplicate_cutoff=.95)
        self.assertEqual(ranked[0]['personID'],'person-b')

    def test_bad_policy_and_cross_library_are_rejected(self):
        with self.assertRaises(ValueError):self.build(policy={'acceptSimilarity':.3,'suggestionSimilarity':.7})
        gallery=copy.deepcopy(self.gallery);gallery['libraryID']='wrong'
        with self.assertRaises(ValueError):self.build(gallery=gallery)

    def test_file_keys_cannot_escape_private_cache(self):
        for value in ['../other','/tmp/file','bad\\name','..','bad\0name']:
            with self.assertRaises(ValueError):identity.file_key(value)
        self.assertEqual(identity.file_key('face-valid-123'),'face-valid-123')

    def test_few_reference_calibration_is_photo_disjoint_and_bounded(self):
        import numpy as np
        rows=[];references=[]
        rng=np.random.RandomState(42)
        for person in range(4):
            for index in range(20):
                row=face(f'face-{person}-{index}',f'photo-{person}-{index}',0)
                values=rng.normal(0,.025,512);values[person]=1
                row['embedding']=(values/np.linalg.norm(values)).tolist()
                rows.append(row);references.append(ref(row,'person-'+str(person)))
        gallery={**self.gallery,'references':references}
        report=identity.evaluate_gallery(gallery,rows,self.model)
        protocol=report['fewReferenceProtocol']
        enrollment=set(protocol['enrollmentPhotoIDs'])
        cal={r['versionID'] for r in protocol['cases']['calibration']}
        test={r['versionID'] for r in protocol['cases']['test']}
        self.assertTrue(cal and test)
        self.assertFalse(enrollment&cal or enrollment&test or cal&test)
        self.assertTrue(all(1<=n<=3 for n in protocol['enrollmentCounts'].values()))
        self.assertEqual(protocol['heldOutTest']['queries'],len(test))

    @unittest.skipUnless(importlib.util.find_spec('cv2') and importlib.util.find_spec('pillow_heif'),
                         'Real image decoder dependencies are installed on the worker')
    def test_recognizer_receives_original_resolution_and_preserves_manual_anchor(self):
        import numpy as np
        from PIL import Image
        class FakeEngines:
            def detect(self,full):
                return [{'bbox':[.1,.1,.3,.3],'score':.99,
                         'landmarks':np.asarray([[600,300],[900,300],[750,400],[650,500],[850,500]],dtype=np.float32)}]
            def feature(self,full,landmarks):
                if full.shape[:2]!=(2000,4000):raise AssertionError('Recognition used downsampled full image')
                return emb(0),100.
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp);photo=root/'original.jpg';Image.new('RGB',(4000,2000),'white').save(photo)
            previews=root/'previews';previews.mkdir()
            anchor={'faceID':'manual-anchor','versionID':'version','bbox':[.105,.1,.29,.3],'personID':'person-a','quality':.9}
            with patch.object(identity.pictures,'source_path',return_value=photo):
                result=identity.extract_image({'versionID':'version'}, {},FakeEngines(),self.model,[anchor],previews)
            self.assertEqual(result['faces'][0]['id'],'manual-anchor')
            self.assertEqual(result['faces'][0]['bbox'],anchor['bbox'])
            self.assertEqual(result['orientedSize'],[4000,2000])
            self.assertTrue((previews/'manual-anchor.jpg').exists())


if __name__=='__main__':unittest.main()
