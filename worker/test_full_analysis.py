import fcntl
import hashlib
import json
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import full_analysis as pipeline


class FakeWhisper:
    def __init__(self):
        self.calls = 0

    def transcribe(self, path, **kwargs):
        self.calls += 1
        return iter([SimpleNamespace(start=.25, end=1.25, text=' 向前走 ', avg_logprob=-.4, no_speech_prob=.08)]), SimpleNamespace(duration=40.5, language='zh', language_probability=.97)


class FixturePipeline(pipeline.FullAnalysis):
    def __init__(self, config, audio=True, fail_visual=False, fail_summary=False):
        super().__init__(config)
        self.audio = audio
        self.fail_visual = fail_visual
        self.fail_summary = fail_summary
        self.visual_calls = 0
        self.summary_inputs = []
        self.asr_model = FakeWhisper()
        self.commands = []

    def command(self, args, timeout=180):
        self.commands.append(args)
        if args[0] == 'ffprobe':
            streams = [{'index': 0, 'codec_type': 'video', 'width': 1920, 'height': 1080, 'duration': '41'}]
            if self.audio:
                streams.append({'index': 1, 'codec_type': 'audio', 'start_time': '10.5'})
            return json.dumps({'format': {'duration': '41', 'start_time': '10'}, 'streams': streams}).encode()
        Path(args[-1]).write_bytes(b'fixture derivative')
        return b''

    def model(self, content, validator, max_tokens=800, response_format=None):
        if validator is pipeline.validate_visual:
            self.visual_calls += 1
            if self.fail_visual:
                raise RuntimeError('visual deliberately failed')
            return validator({'description': '道路上有人向前行走，远处可见树木。', 'scenes': ['道路'], 'actions': ['行走'], 'visible_text': [], 'quality_notes': [], 'uncertainty': '仅稀疏采样，无法确认完整动作。'})
        self.summary_inputs.append(content)
        self.last_response_format = response_format
        if self.fail_summary:
            raise RuntimeError('summary deliberately failed')
        return validator({'summary': '道路与行人的抽样观察。', 'detailed_summary': '各窗口包含道路、行人和树木，仅代表抽样画面。转录待核对。'})


class FullAnalysisTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.root = Path(self.temporary.name)
        self.source = self.root / 'source'
        self.source.mkdir()
        self.output = self.root / 'output'
        self.source_file = self.source / 'one.mp4'
        self.source_file.write_bytes(b'original media unchanged')
        (self.source / 'one.lrf').write_bytes(b'proxy ignored')
        self.config = {'source_root': str(self.source), 'output_root': str(self.output), 'source_share': '//nas/source', 'output_share': '//nas/output', 'model_name': 'vision', 'model_url': 'http://127.0.0.1:8081', 'speech_model_dir': '/not-used'}
        self.mount = patch.object(pipeline, 'mounted')
        self.mount.start()

    def tearDown(self):
        self.mount.stop()
        self.temporary.cleanup()

    def test_windows_cover_whole_duration_without_outside_samples(self):
        for duration in [1, 19999, 20000, 20001, 41000, 3956123]:
            windows = pipeline.intervals(duration)
            self.assertEqual(windows[0]['start_ms'], 0)
            self.assertEqual(windows[-1]['end_ms'], duration)
            self.assertEqual(sum(w['end_ms'] - w['start_ms'] for w in windows), duration)
            for left, right in zip(windows, windows[1:]):
                self.assertEqual(left['end_ms'], right['start_ms'])
            for window in windows:
                self.assertTrue(window['sample_ms'])
                self.assertTrue(all(window['start_ms'] <= t < window['end_ms'] for t in window['sample_ms']))
        with self.assertRaises(ValueError):
            pipeline.intervals(0)

    def test_checkpoint_detects_tampering_and_recipe_mismatch(self):
        path = self.root / 'checkpoint.json'
        pipeline.checked_write(path, 'one', {'description': 'original'})
        self.assertEqual(pipeline.checked_read(path, 'one'), {'description': 'original'})
        with self.assertRaises(ValueError):
            pipeline.checked_read(path, 'different-recipe')
        payload = json.loads(path.read_text())
        payload['payload']['description'] = 'tampered'
        path.write_text(json.dumps(payload))
        with self.assertRaises(ValueError):
            pipeline.checked_read(path, 'one')

    def test_full_run_and_resume_preserve_source_ids_and_observations(self):
        original_stamp = pipeline.fingerprint(self.source_file)
        worker = FixturePipeline(self.config)
        self.assertEqual(worker.run(), 'completed')
        asset = worker.state['assets'][0]
        self.assertEqual(worker.state['ignored_proxy_count'], 1)
        self.assertEqual(len(asset['windows']), 3)
        self.assertEqual(asset['visual_window_count'], 3)
        self.assertEqual(len({w['id'] for w in asset['windows']}), 3)
        self.assertEqual(asset['speech_status'], 'complete')
        self.assertEqual(asset['transcript'][0]['start_ms'], 750)
        self.assertEqual(asset['transcript'][0]['end_ms'], 1750)
        self.assertTrue(asset['transcript'][0]['requires_review'])
        self.assertEqual(asset['speech_coverage'][0]['start_ms'], 500)
        self.assertEqual(asset['speech_coverage'][0]['end_ms'], 41000)
        self.assertEqual(asset['summary_source_record_count'], 4)
        self.assertTrue(asset['unchanged'])
        self.assertEqual(pipeline.fingerprint(self.source_file), original_stamp)
        self.assertEqual(json.loads((self.output / 'batch.manifest.json').read_text())['sha256'], pipeline.file_sha256(self.output / 'batch.json'))
        raw_result = self.output / 'assets' / asset['id'] / 'result.json'
        self.assertEqual(json.loads(raw_result.read_text())['run_id'], asset['run_id'])
        self.assertEqual(json.loads(raw_result.with_name('complete.json').read_text())['sha256'], pipeline.file_sha256(raw_result))
        resumed = FixturePipeline(self.config)
        with patch.object(pipeline, 'now', return_value='2099-01-01T00:00:00+00:00'):
            self.assertEqual(resumed.run(), 'completed')
        other = resumed.state['assets'][0]
        self.assertEqual((other['id'], other['version_id'], other['run_id'], other['created_at']), (asset['id'], asset['version_id'], asset['run_id'], asset['created_at']))
        self.assertEqual(other['windows'], asset['windows'])
        self.assertEqual(other, asset)
        self.assertEqual(resumed.visual_calls, 0)
        self.assertEqual(resumed.asr_model.calls, 0)
        self.assertEqual(resumed.summary_inputs, [])
        self.assertEqual(pipeline.fingerprint(self.source_file), original_stamp)

    def test_visual_failure_cannot_report_success(self):
        worker = FixturePipeline(self.config, fail_visual=True)
        self.assertEqual(worker.run(), 'partial')
        asset = worker.state['assets'][0]
        self.assertEqual(asset['status'], 'partial')
        self.assertEqual(asset['windows'], [])
        self.assertEqual(asset['speech_status'], 'complete')
        self.assertEqual(len(asset['errors']), 3)

    def test_retry_can_summarize_newly_recovered_visual_evidence(self):
        failed = FixturePipeline(self.config, fail_visual=True)
        self.assertEqual(failed.run(), 'partial')
        recovered = FixturePipeline(self.config)
        self.assertEqual(recovered.run(), 'completed')
        self.assertEqual(len(recovered.state['assets'][0]['windows']), 3)
        self.assertEqual(recovered.state['assets'][0]['summary_source_record_count'], 4)
        self.assertEqual(recovered.asr_model.calls, 0)

    def test_failed_summary_is_explicit_and_retains_all_descriptions(self):
        worker = FixturePipeline(self.config, fail_summary=True)
        self.assertEqual(worker.run(), 'partial')
        asset = worker.state['assets'][0]
        self.assertEqual(asset['summary_mode'], 'observation_concatenation_after_summary_failure')
        self.assertIn('[40.000–41.000s]', asset['detailed_summary'])
        self.assertEqual(asset['errors'][0]['stage'], 'summary')

    def test_summary_repair_reuses_observations_and_records_actual_format(self):
        original = FixturePipeline(self.config, fail_summary=True)
        self.assertEqual(original.run(), 'partial')
        base = original.state['assets'][0]
        repaired = FixturePipeline(self.config)
        repaired.repair_summary = True
        with patch.object(pipeline, 'now', return_value='2099-01-01T00:00:00+00:00'):
            self.assertEqual(repaired.run(), 'completed')
        asset = repaired.state['assets'][0]
        self.assertEqual(repaired.recipe_key, original.recipe_key)
        self.assertEqual(asset['run_id'], base['run_id'])
        self.assertEqual(asset['windows'], base['windows'])
        self.assertEqual(asset['transcript'], base['transcript'])
        self.assertEqual(repaired.visual_calls, 0)
        self.assertEqual(repaired.asr_model.calls, 0)
        self.assertEqual(asset['summary_repair']['response_format'], pipeline.SUMMARY_REPAIR_FORMAT)
        self.assertEqual(repaired.last_response_format, pipeline.SUMMARY_REPAIR_FORMAT)
        self.assertTrue(all(x.endswith(pipeline.SUMMARY_REPAIR_SUFFIX) for x in repaired.summary_inputs))
        self.assertEqual(asset['summary_repair']['previous_errors'], base['errors'])
        reused = FixturePipeline(self.config, fail_visual=True, fail_summary=True)
        reused.repair_summary = True
        self.assertEqual(reused.run(), 'completed')
        self.assertEqual(reused.state['assets'][0], asset)
        self.assertEqual(reused.visual_calls, 0)
        self.assertEqual(reused.summary_inputs, [])

    def test_summary_repair_refuses_incomplete_visual_observations(self):
        original = FixturePipeline(self.config, fail_visual=True)
        self.assertEqual(original.run(), 'partial')
        repaired = FixturePipeline(self.config)
        repaired.repair_summary = True
        self.assertEqual(repaired.run(), 'partial')
        self.assertEqual(repaired.visual_calls, 0)
        self.assertEqual(repaired.summary_inputs, [])
        self.assertIn('only summary failures', repaired.state['assets'][0]['errors'][0]['error'])

    def test_source_changed_after_inventory_rejects_old_results(self):
        worker = FixturePipeline(self.config)
        asset = worker.inventory()[0]
        self.source_file.write_bytes(b'changed source')
        with self.assertRaises(ValueError):
            worker.source_check(asset)
        with self.assertRaises(ValueError):
            worker.visual_window(asset, self.output, pipeline.intervals(41000)[0])

    def test_no_audio_is_explicit(self):
        worker = FixturePipeline(self.config, audio=False)
        self.assertEqual(worker.run(), 'completed')
        self.assertEqual(worker.state['assets'][0]['speech_status'], 'no_audio')
        self.assertEqual(worker.state['assets'][0]['transcript'], [])
        self.assertEqual(worker.asr_model.calls, 0)

    def test_transcript_is_bounded_by_actual_audio_coverage(self):
        worker = FixturePipeline(self.config)
        asset = worker.inventory()[0]
        segments = [SimpleNamespace(start=-1, end=5, text='覆盖边界', avg_logprob=-.2, no_speech_prob=.01)]
        info = SimpleNamespace(duration=1, language='zh', language_probability=.9)
        worker.asr_model.transcribe = lambda *a, **k: (iter(segments), info)
        speech = worker.speech(asset, self.output)
        self.assertEqual(speech['transcript'][0]['start_ms'], 500)
        self.assertEqual(speech['transcript'][0]['end_ms'], 1500)
        self.assertEqual(speech['speech_coverage'][0]['end_ms'], 1500)

    def test_weight_identity_changes_reuse_key(self):
        baseline = FixturePipeline(self.config)
        for key in ['model_revision', 'model_sha256', 'mmproj_sha256', 'speech_revision', 'speech_sha256', 'inference_runtime']:
            configured = FixturePipeline({**self.config, key: 'verified-new-identity'})
            self.assertNotEqual(baseline.recipe_key, configured.recipe_key)
            self.assertEqual(configured.recipe[key], 'verified-new-identity')

    def test_summary_hierarchy_reads_later_evidence(self):
        worker = FixturePipeline(self.config)
        asset = worker.inventory()[0]
        asset['windows'] = []
        asset['transcript'] = [{'start_ms': index, 'end_ms': index + 1, 'text': ('甲' * 1000) + f'RECORD-{index}'} for index in range(20)]
        result = worker.summarize(asset, self.output)
        self.assertEqual(result['summary_source_record_count'], 20)
        self.assertGreater(result['summary_levels'], 1)
        all_inputs = '\n'.join(worker.summary_inputs)
        for index in range(20):
            self.assertIn(f'RECORD-{index}', all_inputs)
        self.assertTrue(all(len(x) < 5000 for x in worker.summary_inputs))

    def test_changed_derived_frame_is_rejected_before_model(self):
        worker = FixturePipeline(self.config, fail_visual=True)
        asset = worker.inventory()[0]
        window = pipeline.intervals(41000)[0]
        with self.assertRaises(RuntimeError):
            worker.visual_window(asset, self.output, window)
        (self.output / 'frame-0-0.jpg').write_bytes(b'changed derived file')
        worker.fail_visual = False
        with self.assertRaises(ValueError):
            worker.visual_window(asset, self.output, window)
        self.assertEqual(worker.visual_calls, 1)

    def test_owned_paths_and_competing_process_are_rejected(self):
        worker = FixturePipeline(self.config)
        worker.ensure_owned()
        (self.output / 'link').symlink_to(self.source)
        with self.assertRaises(ValueError):
            worker.owned_directory('link/forbidden')
        self.assertFalse((self.source / 'forbidden').exists())
        with (self.output / '.pipeline.lock').open('w') as handle:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
            with self.assertRaises(RuntimeError):
                worker.run()
        (self.output / 'owner.json').write_text('{}')
        with self.assertRaises(ValueError):
            worker.inventory()


if __name__ == '__main__':
    unittest.main()
