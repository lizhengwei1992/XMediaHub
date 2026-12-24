import copy
import json
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import Mock,patch
from enrichment_toolchain import BuiltinExtractors,prepare_plan,validate_settings

def settings():
    return {'format':'xmediahub.enrichment-settings.v1','sources':[{'id':'a','name':'Photos','macRoot':'/offline/photos','workerRoot':'/offline-worker/photos','enabled':True},{'id':'b','name':'Videos','macRoot':'/offline/videos','enabled':True}],'profiles':[],'routes':{},'tools':{},'runtime':{'executionEnabled':False,'derivedRoot':'/private/derived','gpuConcurrency':1},'clustering':{}}

class PreparationTests(unittest.TestCase):
    def test_plan_never_opens_sources_or_starts_processes(self):
        with patch('pathlib.Path.stat',side_effect=AssertionError('filesystem probe')),patch('subprocess.run',side_effect=AssertionError('process')):
            p=prepare_plan(settings(),{'assets':[{'id':'v','sourceID':'b','relativePath':'movie.mov','kind':'video','versionFingerprint':'known'}]},'worker')
        self.assertEqual(len(p['sources']),2);self.assertTrue(p['assets'][0]['blocked'])
        self.assertFalse(p['executionEnabled']);self.assertFalse(p['mediaOpened']);self.assertEqual(p['networkRequests'],0)

    def test_exact_nested_paths_and_output_overlap_are_rejected(self):
        for bad in ['/offline/photos','/offline/photos/child','/offline']:
            s=settings();s['sources'][1]['macRoot']=bad
            with self.assertRaises(ValueError):prepare_plan(s)
        s=settings();s['runtime']['derivedRoot']='/offline/photos/out'
        with self.assertRaises(ValueError):prepare_plan(s)

    def test_cloud_opt_in_and_route_capabilities(self):
        s=settings();s['profiles']=[{'id':'c','name':'cloud','adapter':'openai_compatible','locality':'cloud','model':'configured','endpoint':'https://example.invalid/v1','capabilities':['vision'],'credentialEnv':'VISION_KEY','allowMediaUpload':False}];s['routes']={'vision':'c'}
        p=prepare_plan(s)
        self.assertIn('cloud_media_upload_disabled',next(x for x in p['stages'] if x['id']=='description')['blockers'])
        s['routes']['text']='c'
        with self.assertRaises(ValueError):prepare_plan(s)
        del s['routes']['text'];s['profiles'][0]['apiKey']='must-not-save'
        with self.assertRaises(ValueError):prepare_plan(s)

    def test_traversal_missing_versions_and_disabled_sources(self):
        for update in [{'relativePath':'../a.mov'},{'versionFingerprint':''},{'sourceID':'unknown'}]:
            a={'id':'a','sourceID':'a','relativePath':'a.mov','versionFingerprint':'known','kind':'video',**update}
            with self.assertRaises(ValueError):prepare_plan(settings(),{'assets':[a]})

    def test_adapter_is_double_gated_before_any_media_access(self):
        runner=Mock()
        s=settings();e=BuiltinExtractors(s,runner=runner)
        with self.assertRaises(PermissionError):e.extract('metadata','a','x',invocation_granted=True)
        s['runtime']['executionEnabled']=True
        with self.assertRaises(PermissionError):BuiltinExtractors(s,runner=runner).extract('metadata','a','x')
        runner.assert_not_called()

    def test_read_only_metadata_argv_and_source_changed_rejection(self):
        with tempfile.TemporaryDirectory() as folder:
            root=Path(folder).resolve();p=root/'sample.jpg';p.write_bytes(b'synthetic, not media')
            s=settings();s['sources']=[{'id':'a','name':'fixture','macRoot':str(root),'enabled':True}];s['runtime']['executionEnabled']=True
            runner=Mock(return_value=SimpleNamespace(returncode=0,stdout='[{"EXIF:Orientation":1}]'))
            result=BuiltinExtractors(s,runner=runner).extract('metadata','a','sample.jpg',invocation_granted=True)
            self.assertTrue(result['inputStatUnchanged']);self.assertEqual(p.read_bytes(),b'synthetic, not media')
            command=runner.call_args[0][0]
            self.assertNotIn('-overwrite_original',command);self.assertEqual(command[-1],str(p))
            def mutate(*args,**kwargs):
                p.write_bytes(b'changed synthetic bytes')
                return SimpleNamespace(returncode=0,stdout='{}')
            with self.assertRaises(ValueError):BuiltinExtractors(s,runner=mutate).extract('streams','a','sample.jpg',invocation_granted=True)

    def test_symlinks_refused_even_inside_registered_root(self):
        with tempfile.TemporaryDirectory() as folder:
            root=Path(folder).resolve();(root/'a').write_bytes(b'synthetic');(root/'b').symlink_to(root/'a')
            s=settings();s['sources']=[{'id':'a','name':'fixture','macRoot':str(root),'enabled':True}];s['runtime']['executionEnabled']=True
            with self.assertRaises(ValueError):BuiltinExtractors(s).extract('metadata','a','b',invocation_granted=True)

if __name__=='__main__':unittest.main()
