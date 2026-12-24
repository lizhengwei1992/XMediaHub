import unittest
import tempfile
from pathlib import Path
import wave
import hashlib
import json
from types import SimpleNamespace, ModuleType
from unittest.mock import patch
from voice_full_scan import core_windows, segmentation_decision, source_candidates_for_review, valid_export, run_source
from voice_seed_batch import fingerprint, sha
from voice_full_refine import combine


class FullScanTests(unittest.TestCase):
    def test_core_windows_cover_without_gap_or_duplicate(self):
        self.assertEqual(core_windows(120001),[(0,60000),(60000,120000),(120000,120001)])
        self.assertEqual(sum(b-a for a,b in core_windows(1234567)),1234567)

    def test_silence_is_not_a_single_speaker(self):
        self.assertEqual(segmentation_decision([0]*100,[0]*100,.02)['singleSpeaker'],'unknown')

    def test_powerset_singletons_supported(self):
        for channel in [1,2,3]:
            r=segmentation_decision([0]*10+[channel]*90,[0]*100,.02)
            self.assertEqual(r['singleSpeaker'],'supported');self.assertEqual(r['overlap'],'not_detected')

    def test_every_doubleton_and_short_turn_rejected(self):
        for channel in [4,5,6]:
            r=segmentation_decision([1]*99+[channel],[0]*100,.02)
            self.assertEqual(r['overlap'],'detected');self.assertEqual(r['singleSpeaker'],'multiple')
        self.assertEqual(segmentation_decision([1]*97+[2]*3,[0]*100,.02)['singleSpeaker'],'multiple')

    def test_uncertain_overlap_not_clean(self):
        self.assertEqual(segmentation_decision([1]*100,[.3]*100,.02)['singleSpeaker'],'multiple')

    def test_dual_screen_requires_both_and_preserves_any_overlap(self):
        yes=dict(singleSpeaker='supported',overlap='not_detected')
        no=dict(singleSpeaker='multiple',overlap='detected')
        unknown=dict(singleSpeaker='unknown',overlap='unknown')
        self.assertEqual(combine(yes,yes)['singleSpeaker'],'supported')
        self.assertEqual(combine(yes,no)['overlap'],'detected')
        self.assertEqual(combine(yes,unknown)['singleSpeaker'],'unknown')

    def test_clean_unknowns_are_not_lost_to_review_queue_limit(self):
        def sample(sid, tier='good', single='supported', status='unknown', score=3.2):
            return dict(id=sid,quality=dict(tier=tier,singleSpeaker=single,metrics=dict(dnsOvr=score)),recognition=dict(status=status))
        clean=[sample(f'clean-{i}') for i in range(5)]
        reviews=[sample(f'review-{i}',tier='review',score=i/10+2) for i in range(5)]
        excluded=[sample('overlap',single='multiple'),sample('poor',tier='poor',status='matched')]
        selected=source_candidates_for_review(clean+reviews+excluded+[sample('named',tier='review',status='suggested')])
        self.assertEqual({x['id'] for x in selected},{'clean-0','clean-1','clean-2','clean-3','clean-4','review-2','review-3','review-4','named'})

    def test_interrupted_export_cannot_be_accepted_by_its_header(self):
        with tempfile.TemporaryDirectory() as d:
            p=Path(d)/'sample.wav'
            with wave.open(str(p),'wb') as f:
                f.setnchannels(2);f.setsampwidth(2);f.setframerate(48000);f.writeframes(bytes(48000*4))
            self.assertTrue(valid_export(p,1000,48000,2))
            self.assertFalse(valid_export(p,3000,48000,2))
            self.assertFalse(valid_export(p,1000,16000,1))
            p.write_bytes(p.read_bytes()[:-1000])
            self.assertFalse(valid_export(p,1000,48000,2))

    def test_interrupted_checkpoint_is_preserved_and_source_can_resume(self):
        import numpy as np
        fake_vad=ModuleType('faster_whisper.vad')
        fake_vad.VadOptions=lambda **kw: kw
        fake_vad.get_speech_timestamps=lambda *a,**kw: []
        for mismatched_pair in [False,True]:
            with self.subTest(mismatched_pair=mismatched_pair), tempfile.TemporaryDirectory() as d:
                root=Path(d);source=root/'source';source.mkdir();path=source/'test.mp4';path.write_bytes(b'original-untouched')
                output=root/'out';(output/'sources').mkdir(parents=True)
                before=fingerprint(path);sid=hashlib.sha256(('test.mp4'+before['edgeSHA256']).encode()).hexdigest()[:20]
                row=dict(relativePath='test.mp4',fileSize=before['size'],mtimeNS=before['mtimeNS'],durationMs=60000,audioStreams=[])
                script_sha=sha(Path(__file__).with_name('voice_full_scan.py'))
                checkpoint=dict(before=before,referenceSetID='test-refs',scriptSHA256=script_sha,candidates=[],
                    coverage=[dict(startMs=0,endMs=60000,decodedStartMs=0,decodedEndMs=60000)],
                    candidateErrors=[dict(startMs=1000,endMs=2000,error='injected inference failure')])
                (output/'sources'/f'{sid}.partial.json').write_text(json.dumps(checkpoint))
                np.save(output/'sources'/f'{sid}.partial.npy',np.zeros((1 if mismatched_pair else 0,192)))
                # A prior complete record with a candidate error is not reusable.
                complete=dict(checkpoint,state='complete',source={'id':sid},after=before)
                (output/'sources'/f'{sid}.json').write_text(json.dumps(complete))
                args=SimpleNamespace(source_root=source,output=output,compatible_script_sha=[],analysis_only=True,shard_index=0)
                with patch.dict('sys.modules',{'faster_whisper':ModuleType('faster_whisper'),'faster_whisper.vad':fake_vad}),patch('voice_full_scan.command',return_value=np.zeros(960000,dtype='<f4').tobytes()) as decode:
                    result=run_source(args,row,None,None,[],{},dict(referenceSetID='test-refs'))
                self.assertEqual(decode.call_count,1)
                self.assertEqual(result['candidateErrors'],[])
                self.assertEqual(result['coverage'][0]['endMs'],60000)
                self.assertEqual(fingerprint(path),before)
                self.assertEqual(len(list((output/'sources').glob('*.inconsistent-*'))),2 if mismatched_pair else 0)


if __name__=='__main__':unittest.main()
