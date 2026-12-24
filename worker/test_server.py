import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
import server


class WorkerTests(unittest.TestCase):
    def setUp(self):
        self.tmp=tempfile.TemporaryDirectory()
        self.root=Path(self.tmp.name)
        self.source=self.root/'source'; self.source.mkdir()
        self.output=self.root/'output'; self.output.mkdir()
        self.media=self.source/'one.mp4'; self.media.write_bytes(b'fixture-data')
        self.config={'source_root':str(self.source),'output_root':str(self.output),'state_dir':str(self.root/'state'),'source_share':'source','output_share':'output','model_name':'vision'}
        self.worker=server.Worker(self.config,start=False)
        self.asset={'id':'asset','relative_path':'one.mp4','name':'one.mp4','kind':'video','duration':20,'version':server.fingerprint(self.media)}
        self.worker.state['assets']=[self.asset]
        self.mount=patch.object(server,'mounted'); self.mount.start()

    def tearDown(self):
        self.mount.stop(); self.tmp.cleanup()

    def submit(self):
        return self.worker.submit({'asset_id':'asset','version':self.asset['version'],'limit_seconds':12})

    def test_paths(self):
        for path in ['../outside','/tmp/outside']:
            with self.assertRaises(ValueError): server.contained(self.source,path)
        (self.source/'link').symlink_to(self.media)
        with self.assertRaises(ValueError): server.contained(self.source,'link')

    def test_output_symlink_rejected(self):
        (self.output/'jobs').symlink_to(self.source)
        with self.assertRaises(ValueError): self.worker.output_directory('jobs/new')
        self.assertFalse((self.source/'new').exists())

    def test_queue_dedup_and_cancel(self):
        first=self.submit(); second=self.submit()
        self.assertEqual(first['id'],second['id'])
        self.assertTrue(second['reused'])
        cancelled=self.worker.cancel(first['id'])
        self.assertEqual(cancelled['state'],'cancel_requested')
        with self.assertRaises(server.Cancelled): self.worker.check_cancel(cancelled)

    def test_source_change_rejected(self):
        self.media.write_bytes(b'changed')
        with self.assertRaises(ValueError): self.submit()

    def test_queued_old_version_rejected_after_catalog_refresh(self):
        job=self.submit()
        self.media.write_bytes(b'changed')
        self.worker.state['assets'][0]={**self.asset,'version':server.fingerprint(self.media)}
        with self.assertRaises(ValueError): self.worker.job_asset(job)

    def test_limits(self):
        for seconds in [0,61,float('nan'),float('inf')]:
            with self.assertRaises(ValueError): self.worker.submit({'asset_id':'asset','version':self.asset['version'],'limit_seconds':seconds})

    def test_search_resolves_short_references_and_rejects_unknown_ids(self):
        item={'id':'long-stable-evidence-id','text':'骑自行车','tags':[],'channel':'visual'}
        with patch.object(self.worker,'evidence',return_value={'items':[item]}), patch.object(self.worker,'model',return_value={'matches':[{'evidence_id':'r1','reason':'骑行'},{'evidence_id':'invented','reason':'无依据'}]}):
            result=self.worker.search({'query':'骑车'})
        self.assertEqual(result['matches'],[{'evidence_id':item['id'],'reason':'骑行'}])

    def test_restart_marks_interrupted(self):
        job=self.submit()
        restarted=server.Worker(self.config,start=False)
        self.assertEqual(restarted.state['jobs'][0]['state'],'failed')

    def test_tampered_result_not_reused(self):
        job=self.submit()
        folder=self.output/'jobs'/job['id']; folder.mkdir(parents=True)
        data={'items':[]}; server.atomic_json(folder/'result.json',data)
        server.atomic_json(folder/'complete.json',{'sha256':'invalid','asset_version':self.asset['version']})
        self.worker.state['jobs'][0].update(state='succeeded',result_path=f'jobs/{job["id"]}/result.json')
        with self.assertRaises(ValueError): self.submit()
        self.assertEqual(self.worker.evidence()['items'],[])
        self.assertEqual(len(self.worker.evidence()['issues']),1)

    def test_source_mount_failure_no_output_created(self):
        self.output.rmdir()
        self.mount.stop()
        with patch.object(server,'mounted',side_effect=ValueError('offline')):
            with self.assertRaises(ValueError): self.worker.mounts()
        self.assertFalse(self.output.exists())
        self.mount.start()


if __name__=='__main__': unittest.main()
