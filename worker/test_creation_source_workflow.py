import base64
import copy
from fractions import Fraction
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch
import wave

import creation
import creation_source_workflow as workflow


def answer(value):
    return {"choices": [{"finish_reason": "stop", "message": {"content": json.dumps(value, ensure_ascii=False)}}], "usage": {"total_tokens": 10}}


def lesson():
    return {"topic": "一起玩泡泡", "goal": "认识泡泡，并用简单英文回应。", "video_prompt": "The same child and adult hold a bubble wand by the lawn. Preserve the original people, clothing, composition and gentle motion in a soft anime style.",
            "shots": [{"title": "看看", "english": "Look!", "chinese": "看！"},
                      {"title": "泡泡", "english": "Bubbles!", "chinese": "泡泡！"},
                      {"title": "再说一次", "english": "Pop, pop!", "chinese": "啵，啵！"}]}


def verdict(accepted=True):
    return {"suitable": accepted, "child_visible": True, "simple_action": True, "clear_enough": True,
            "low_occlusion": True, "low_motion_complexity": accepted,
            "visible_people_count": 2, "stable_objects": True, "single_main_activity": True,
            "observation": "女孩和成人蹲在草坪旁，女孩手持绿色泡泡棒，人物完整。",
            "reason": "人物清楚，动作简单。" if accepted else "运动较复杂。"}


def candidate(source, fingerprint=None):
    return {"candidate_id": "candidate-a", "asset_id": "asset-a", "version_id": "version-a",
            "fingerprint": fingerprint or workflow.fingerprint(source), "relative_path": source.name,
            "start_ms": 1000, "end_ms": 7000, "source_duration_ms": 8000, "video_stream_index": 0,
            "source_start_seconds": 0, "window_id": "window-a", "description": "女孩在草坪边吹泡泡。",
            "topic": "bubbles", "score": 90, "coverage_note": "稀疏采样建议"}


class FixtureWorkflow(workflow.SourceWorkflow):
    events = None

    def prepare_candidate(self, candidate, attempt):
        self.events.append("prepare")
        d = self.directory/f"selection-{attempt:02d}"; d.mkdir()
        c = d/"source-control.mp4"; c.write_bytes(b"fixture-control")
        checks = []
        for i in range(5):
            p = d/f"check-{i}.jpg"; p.write_bytes(b"private-image-fixture"); checks.append(p)
        return workflow.clip_candidate(candidate, self.settings), c, checks


class SourceWorkflowTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(); self.root = Path(self.temp.name).resolve()
        self.source = self.root/"source"; self.source.mkdir()
        self.movie = self.source/"family.mp4"; self.movie.write_bytes(b"source-original")
        self.output = self.root/"output"/"creation"; self.output.mkdir(parents=True)
        self.key = self.root/"key"; self.key.write_text("test-private-key"); self.key.chmod(0o600)
        self.config = {"source_root": str(self.source), "source_share": "//fixture/source", "output_root": str(self.output),
                       "output_share": "//fixture/output", "state_root": str(self.root/"state"), "tmux_session": "fixture",
                       "python": sys.executable, "key_file": str(self.key), "qwen_url": "http://127.0.0.1:8081", "voice_python": sys.executable,
                       "comfy_models": {k: k+".safetensors" for k in ("qwen_unet", "qwen_clip", "qwen_vae", "ltx_clip", "ltx_connector", "ltx_unet", "ltx_video_vae", "ltx_audio_vae", "ltx_union_lora")},
                       "video_width": 256, "video_height": 256, "video_frames": 73, "video_fps": 24}
        self.config_path = self.root/"config.json"; self.config_path.write_text(json.dumps(self.config))
        self.mount = patch.object(creation, "check_mount"); self.mount.start()
        self.source_mount = patch.object(workflow, "verify_mount"); self.source_mount.start()
        self.worker = creation.Creation(self.config_path)
        with patch.object(creation.subprocess, "run"):
            self.job = self.worker.submit({"template_id": creation.SOURCE_TEMPLATE, "selection_mode": "random"})
        self.directory = self.worker.job_path().parent

    def tearDown(self):
        self.source_mount.stop(); self.mount.stop(); self.temp.cleanup()

    def test_new_submission_shares_queue_and_old_template_still_works(self):
        self.assertEqual(self.job["template_id"], creation.SOURCE_TEMPLATE)
        self.assertEqual(self.job["selection_mode"], "random")
        with patch.object(creation.subprocess, "run") as runner:
            repeat = self.worker.submit({"theme": "喝水"})
            self.assertEqual(repeat["id"], self.job["id"]); runner.assert_not_called()
        for request in ({"template_id": creation.SOURCE_TEMPLATE}, {"template_id": creation.SOURCE_TEMPLATE, "selection_mode": "manual"},
                        {"template_id": creation.SOURCE_TEMPLATE, "selection_mode": "random", "theme": "ignored"}):
            with self.assertRaises(ValueError): self.worker.submit(request)

    def test_changed_source_fingerprint_is_rejected_before_ffmpeg(self):
        c = candidate(self.movie); self.movie.write_bytes(b"changed-media")
        f = workflow.SourceWorkflow(self.worker)
        with patch.object(workflow, "read_probe") as probe, patch.object(self.worker, "command") as command:
            with self.assertRaises(workflow.SourceWorkflowError): f.prepare_candidate(c, 1)
            probe.assert_not_called(); command.assert_not_called()

    def test_source_symlink_and_traversal_are_rejected(self):
        c = candidate(self.movie); link = self.source/"link.mp4"; link.symlink_to(self.movie)
        c["relative_path"] = link.name
        with self.assertRaises(workflow.SourceWorkflowError): workflow.resolve_source(self.config, c)
        c["relative_path"] = "../other.mp4"
        with self.assertRaises(ValueError): workflow.resolve_source(self.config, c)

    def test_batch_requires_matching_real_manifest(self):
        p = self.root/"batch.json"; manifest = p.with_name("batch.manifest.json")
        raw = json.dumps({"format": "xmediahub.analysis.v2", "batch_id": "batch-a", "assets": []}).encode(); p.write_bytes(raw)
        manifest.write_text(json.dumps({"format": "xmediahub.analysis.v2", "batch_id": "batch-a", "sha256": hashlib.sha256(raw).hexdigest()}))
        config = dict(self.config, analysis_batch_path=str(p))
        self.assertEqual(workflow.load_verified_batch(config)[1], hashlib.sha256(raw).hexdigest())
        p.write_bytes(raw+b" ")
        with patch.object(workflow.time, "sleep"), self.assertRaises(workflow.SourceWorkflowError): workflow.load_verified_batch(config)

    def test_source_mount_must_match_expected_cifs_and_be_readonly(self):
        self.source_mount.stop()
        try:
            good = {"filesystems": [{"fstype": "cifs", "source": "//fixture/source", "options": "ro,nodev"}]}
            with patch.object(workflow.subprocess, "check_output", return_value=json.dumps(good)):
                workflow.verify_mount(self.source, ["//fixture/source"], readonly=True)
            for field, value in (("options", "rw,nodev"), ("source", "//other/source"), ("fstype", "ext4")):
                record = copy.deepcopy(good); record["filesystems"][0][field] = value
                with patch.object(workflow.subprocess, "check_output", return_value=json.dumps(record)), self.assertRaises(workflow.SourceWorkflowError):
                    workflow.verify_mount(self.source, ["//fixture/source"], readonly=True)
        finally:
            self.source_mount.start()

    def test_clip_duration_is_fixed_frames_and_never_escapes_candidate(self):
        c = candidate(self.movie); settings = workflow.video_settings(self.config)
        clipped = workflow.clip_candidate(c, settings)
        self.assertEqual(clipped["end_ms"]-clipped["start_ms"], 3042)
        self.assertGreaterEqual(clipped["start_ms"], c["start_ms"]); self.assertLessEqual(clipped["end_ms"], c["end_ms"])
        self.assertEqual((c["start_ms"], c["end_ms"]), (1000, 7000))
        with self.assertRaises(workflow.SourceWorkflowError): workflow.clip_candidate(dict(c, end_ms=4000), settings)
        with self.assertRaises(workflow.SourceWorkflowError): workflow.video_settings(dict(self.config, video_frames=49))

    def test_media_failure_is_recoverable_but_cancellation_still_propagates(self):
        f = workflow.SourceWorkflow(self.worker)
        for error in (self.worker.ProcessFailure("fixture ffmpeg exit"), subprocess.TimeoutExpired(["ffmpeg"], 1)):
            with patch.object(self.worker, "command", side_effect=error), self.assertRaises(workflow.SourceWorkflowError):
                f.media_command(["ffmpeg"], 1)
        with patch.object(self.worker, "command", side_effect=RuntimeError("Creation task was interrupted")), self.assertRaisesRegex(RuntimeError, "interrupted"):
            f.media_command(["ffmpeg"], 1)

    def test_cloud_plan_contains_text_only_and_limits_each_line_to_four_words(self):
        f = workflow.SourceWorkflow(self.worker); c = candidate(self.movie)
        with patch.object(workflow, "request_json", return_value=answer(lesson())) as request:
            f.plan(c, verdict())
            args, kwargs = request.call_args
            self.assertEqual(args[0], "https://api.deepseek.com/chat/completions")
            payload = json.dumps(args[1], ensure_ascii=False)
            self.assertNotIn("image_url", payload); self.assertNotIn("base64", payload)
            self.assertNotIn(self.movie.name, payload); self.assertNotIn(str(self.source), payload); self.assertNotIn("test-private-key", payload)
            self.assertTrue(all(isinstance(x["content"], str) for x in args[1]["messages"]))
            self.assertEqual(kwargs["headers"]["Authorization"], "Bearer test-private-key")
        self.assertFalse(self.worker.state["deepseek"]["media_uploaded"])
        bad = lesson(); bad["shots"][0]["english"] = "Would you like some water?"
        with patch.object(workflow, "request_json", return_value=answer(bad)), self.assertRaises(workflow.SourceWorkflowError): f.plan(c, verdict())

    def test_stale_candidate_topic_cannot_override_fresh_observation_or_ui_topic(self):
        f = workflow.SourceWorkflow(self.worker)
        c = candidate(self.movie); c["topic"] = "water"
        review = verdict(); review["observation"] = "成人用勺子喂幼童吃饭，桌上有碗和食物。"
        plan = lesson(); plan["topic"] = "用勺子吃饭"
        plan["goal"] = "认识勺子并练习吃饭相关表达。"
        plan["shots"][0]["english"] = "A spoon."
        with patch.object(workflow, "request_json", return_value=answer(plan)) as request:
            f.plan(c, review)
        payload = json.loads(request.call_args.args[1]["messages"][1]["content"])
        self.assertEqual(payload, {"sampled_observation": review["observation"], "age": 3})
        self.assertNotIn("topic", payload)
        self.assertEqual(self.worker.state["learning"]["topic"], "用勺子吃饭")
        self.assertEqual(self.worker.state["plan_basis"], "local_sampled_observation")
        for bad_topic in (None, "", "x"*41):
            bad = lesson(); bad["topic"] = bad_topic
            with patch.object(workflow, "request_json", return_value=answer(bad)), self.assertRaises(workflow.SourceWorkflowError):
                f.plan(c, review)

    def test_local_review_sends_five_samples_only_to_loopback_and_disallows_redirect(self):
        checks=[]
        for i in range(5):
            p=self.directory/f"check-{i}.jpg";p.write_bytes(b"private-frame");checks.append(p)
        f = workflow.SourceWorkflow(self.worker)
        with patch.object(workflow, "request_json", return_value=answer(verdict())) as request:
            result = f.review(candidate(self.movie), checks)
            self.assertTrue(result["accepted"])
            args, kwargs = request.call_args
            self.assertTrue(args[0].startswith("http://127.0.0.1:")); self.assertTrue(kwargs["local_only"])
            self.assertEqual(sum(x["type"] == "image_url" for x in args[1]["messages"][1]["content"]), 5)
            self.assertIs(args[1]["stream"], False)
            self.assertEqual(args[1]["chat_template_kwargs"], {"enable_thinking": False})
            self.assertIn("孤立的手或手臂不能单独算成新增人物",args[1]["messages"][0]["content"])
            self.assertEqual(result["sample_frame_indices"],[0,18,36,54,72])
            self.assertIn("五个采样点",result["coverage_note"])
        with patch.object(workflow,"request_json") as request:
            with self.assertRaisesRegex(workflow.SourceWorkflowError,"五个时间点"):f.review(candidate(self.movie),checks[:3])
            request.assert_not_called()
        with self.assertRaises(workflow.SourceWorkflowError): workflow.NoRedirect().redirect_request(None, None, 302, "", {}, "https://example.invalid/media")
        with self.assertRaises(ValueError): workflow.request_json("https://example.invalid/", {}, local_only=True)

    def test_review_rejects_many_people_new_props_parallel_actions_and_unknown_count(self):
        checks=[]
        for i in range(5):
            path=self.directory/f"check-{i}.jpg";path.write_bytes(b"private-frame");checks.append(path)
        f=workflow.SourceWorkflow(self.worker)
        for changed in ({"visible_people_count":4}, {"visible_people_count":0}, {"visible_people_count":None},
                        {"stable_objects":False}, {"single_main_activity":False}):
            with self.subTest(changed=changed), patch.object(workflow,"request_json",return_value=answer({**verdict(),**changed})):
                self.assertFalse(f.review(candidate(self.movie),checks)["accepted"])
        for changed in ({"visible_people_count":True}, {"visible_people_count":"2"}, {"visible_people_count":2.0},
                        {"stable_objects":"true"}, {"single_main_activity":1}):
            with self.subTest(changed=changed), patch.object(workflow,"request_json",return_value=answer({**verdict(),**changed})):
                with self.assertRaises(workflow.SourceWorkflowError):f.review(candidate(self.movie),checks)

    def test_local_rejection_moves_to_next_candidate_and_stops_after_four(self):
        f=FixtureWorkflow(self.worker);f.events=[]
        candidates=[]
        for i in range(5):
            c=candidate(self.movie);c.update(candidate_id=f"candidate-{i}",window_id=f"window-{i}");candidates.append(c)
        with patch.object(workflow, "load_verified_batch", return_value=({"batch_id":"batch"},"digest")), patch.object(workflow, "build_candidates", return_value=candidates), patch.object(f, "review", return_value={**verdict(False),"accepted":False}) as review:
            with self.assertRaises(workflow.SourceWorkflowError):f.select()
            self.assertEqual(review.call_count,4)
            self.assertEqual(len(self.worker.state["selection_attempts"]),4)

    def test_four_attempts_cover_untried_assets_before_reusing_one(self):
        f=FixtureWorkflow(self.worker);f.events=[]
        candidates=[]
        for asset in range(4):
            for window in range(2):
                c=candidate(self.movie)
                c.update(candidate_id=f"candidate-{asset}-{window}",asset_id=f"asset-{asset}",
                         window_id=f"window-{window}",score=99 if asset==0 else 1)
                candidates.append(c)
        with patch.object(workflow,"load_verified_batch",return_value=({"batch_id":"batch"},"digest")), \
                patch.object(workflow,"build_candidates",return_value=candidates), \
                patch.object(f,"review",return_value={**verdict(False),"accepted":False}) as review:
            with self.assertRaises(workflow.SourceWorkflowError):f.select()
        attempted=[call.args[0]["asset_id"] for call in review.call_args_list]
        self.assertEqual(len(attempted),4);self.assertEqual(len(set(attempted)),4)
        self.assertEqual([x["asset_id"] for x in self.worker.state["selection_attempts"]],attempted)

    def run_fixture(self, *, fail_stage=None, fail_restore=False):
        events=[];FixtureWorkflow.events=events;c=candidate(self.movie)
        lease=Mock(spec=creation.GPULease, suspended=False)
        lease.assert_idle.side_effect=lambda:events.append("idle")
        def acquire():events.append("acquire");lease.suspended=True
        def restore():
            events.append("restore")
            if fail_restore:raise RuntimeError("fixture restoration failed")
            lease.suspended=False
        lease.acquire.side_effect=acquire;lease.restore.side_effect=restore
        def graph(config, graph, directory, stage, timeout):
            events.append(stage)
            if stage==fail_stage:raise KeyboardInterrupt()
            if stage=="stylizing":
                self.style_prompt=next(n["inputs"]["prompt"] for n in graph.values() if n["class_type"]=="TextEncodeQwenImage21")
                (directory/"anime-reference_00001_.png").write_bytes(b"\x89PNG\r\n\x1a\nfixture")
                return {"prompt_id":"image-id","outputs":{"9":{"images":[{"filename":"anime-reference_00001_.png","subfolder":"","type":"output"}]}}}
            if stage=="text-encoding":(directory/"conditioning.safetensors").write_bytes(b"conditioning")
            if stage=="animating":(directory/"animated.mp4").write_bytes(b"animated")
            return {"prompt_id":stage+"-id","outputs":{}}
        def command(args, **kwargs):
            if "--job" in args:
                events.append("voice");path=Path(args[args.index("--job")+1]);j=json.loads(path.read_text())
                for i,shot in enumerate(j["shots"]):
                    audio=self.directory/f"voice-{i}.wav";audio.write_bytes(b"voice")
                    shot["audio_relative_path"]=str(audio.relative_to(self.output))
                path.write_text(json.dumps(j))
            else:Path(args[-1]).write_bytes(b"\x89PNG\r\n\x1a\nfixture")
        def compose():events.append("compose");self.worker.save(final_video_relative_path="jobs/"+self.job["id"]+"/english-cartoon.mp4")
        def request(url,body,**kwargs):
            if "127.0.0.1" in url:events.append("review");return answer(verdict())
            events.append("plan");return answer(lesson())
        with patch.object(workflow,"SourceWorkflow",FixtureWorkflow), patch.object(workflow,"load_verified_batch",return_value=({"batch_id":"batch"},"digest")), patch.object(workflow,"build_candidates",return_value=[c]), patch.object(workflow,"request_json",side_effect=request), patch.object(workflow,"run_graph",side_effect=graph), patch.object(workflow,"read_probe",return_value={"streams":[{"codec_type":"video","width":256,"height":256,"nb_read_frames":"73"}]}), patch.object(self.worker,"command",side_effect=command), patch.object(self.worker,"compose",side_effect=compose), patch.object(creation,"GPULease",return_value=lease):
            code=self.worker.run(self.job["id"])
        return code,events,lease

    def test_serial_stage_order_restoration_and_same_source_for_three_practice_lines(self):
        code,events,lease=self.run_fixture()
        self.assertEqual(code,0)
        self.assertEqual(events,["idle","prepare","review","plan","acquire","stylizing","text-encoding","animating","voice","compose","restore"])
        self.assertEqual(self.worker.state["state"],"succeeded")
        self.assertEqual(self.worker.state["learning"]["age"],3)
        self.assertEqual(len({s["video_relative_path"] for s in self.worker.state["shots"]}),1)
        self.assertTrue(all(s["same_source_replay"] for s in self.worker.state["shots"]))
        self.assertIn("source-control.mp4",self.worker.state["source"]["preview_relative_path"])
        self.assertIn("成人保持成人面部特征和身体比例",self.style_prompt)
        self.assertIn("不补绘画外的脸或身体",self.style_prompt)
        self.assertIn("不把孤立手臂补成完整人物",self.style_prompt)
        lease.restore.assert_called_once()

    def test_interrupt_during_gpu_stage_still_restores_and_preserves_source(self):
        code,events,lease=self.run_fixture(fail_stage="text-encoding")
        self.assertEqual(code,1);self.assertEqual(events[-1],"restore")
        self.assertNotIn("animating",events);self.assertNotIn("voice",events)
        self.assertEqual(self.worker.state["state"],"failed")
        self.assertTrue((self.directory/"source-control.mp4").exists())
        lease.restore.assert_called_once()

    def test_restoration_failure_cannot_report_generation_success(self):
        code,events,lease=self.run_fixture(fail_restore=True)
        self.assertEqual(code,1);self.assertIn("compose",events)
        self.assertEqual(self.worker.state["state"],"failed")
        self.assertIn("尚未恢复",self.worker.state["message"])

    def run_terminal_fixture(self, fault=None):
        final=self.directory/"english-cartoon.mp4";final.write_bytes(b"completed-render-preserved")
        relative=str(final.relative_to(self.output))
        nas=self.worker.job_path().resolve()
        history=(self.worker.state_root/(self.job["id"]+".json")).resolve()
        latest=self.worker.latest.resolve()
        attempted=[]
        original_atomic=creation.atomic_json
        def persist(path,state):
            path=Path(path).resolve();record=copy.deepcopy(state)
            attempted.append((path,record))
            if fault and fault(path,record,nas,history,latest):raise OSError("fixture persistence failure")
            original_atomic(path,state)
        def execute(lease):
            self.worker.save(state="running",stage="composing",final_video_relative_path=relative,
                             source={"asset_id":"asset-a","frames":73,"fps":24},
                             shots=[{"english":"Look!","video_relative_path":relative} for _ in range(3)])
        lease=Mock(suspended=False)
        with patch.object(workflow,"SourceWorkflow") as source, \
                patch.object(workflow,"check_mount"), \
                patch.object(creation,"atomic_json",side_effect=persist), \
                patch.object(workflow,"atomic_json",side_effect=persist):
            source.return_value.execute.side_effect=execute
            code=workflow.run_source_job(self.worker,lambda config:lease)
        lease.restore.assert_called_once()
        self.assertEqual(final.read_bytes(),b"completed-render-preserved")
        self.assertEqual(self.worker.state["final_video_relative_path"],relative)
        self.assertEqual(self.worker.state["source"]["asset_id"],"asset-a")
        self.assertEqual(len(self.worker.state["shots"]),3)
        return code,attempted,nas,history,latest

    def test_terminal_success_is_persisted_to_nas_before_local_publication(self):
        code,attempted,nas,history,latest=self.run_terminal_fixture()
        self.assertEqual(code,0)
        succeeded=[path for path,state in attempted if state["state"]=="succeeded"]
        self.assertEqual(succeeded,[nas,history,latest])
        records=[creation.read_json(path) for path in (nas,history,latest)]
        self.assertTrue(all(record["state"]=="succeeded" for record in records))
        self.assertEqual(len({record["finished_at"] for record in records}),1)

    def test_final_nas_write_failure_never_publishes_local_success(self):
        code,attempted,nas,history,latest=self.run_terminal_fixture(
            lambda path,state,nas,history,latest:path==nas and state["state"] in creation.TERMINAL)
        self.assertEqual(code,1)
        self.assertFalse(any(path in (history,latest) and state["state"]=="succeeded" for path,state in attempted))
        self.assertEqual(creation.read_json(nas)["state"],"running")
        for path in (history,latest):
            record=creation.read_json(path)
            self.assertEqual(record["state"],"failed");self.assertTrue(record["persistence_error"])
            self.assertIn("持久化失败",record["message"])

    def test_local_latest_failure_rolls_back_nas_and_local_success_records(self):
        code,attempted,nas,history,latest=self.run_terminal_fixture(
            lambda path,state,nas,history,latest:path==latest and state["state"]=="succeeded")
        self.assertEqual(code,1)
        records=[creation.read_json(path) for path in (nas,history,latest)]
        self.assertTrue(all(record["state"]=="failed" and record["persistence_error"] for record in records))
        attempted_finish=next(state["finished_at"] for path,state in attempted if state["state"]=="succeeded")
        self.assertTrue(all(record["finished_at"]==attempted_finish for record in records))

    def test_persistent_local_history_failure_still_updates_latest_and_nas(self):
        code,attempted,nas,history,latest=self.run_terminal_fixture(
            lambda path,state,nas,history,latest:path==history and state["state"] in creation.TERMINAL)
        self.assertEqual(code,1)
        self.assertEqual(creation.read_json(history)["state"],"running")
        for path in (nas,latest):
            record=creation.read_json(path)
            self.assertEqual(record["state"],"failed");self.assertTrue(record["persistence_error"])

    def test_history_cannot_reference_other_job_or_non_generated_image(self):
        safe=self.directory/"anime-reference_00001_.png";safe.write_bytes(b"\x89PNG\r\n\x1a\nfixture")
        result={"outputs":{"9":{"images":[{"filename":safe.name,"subfolder":"","type":"output"}]}}}
        self.assertEqual(workflow.history_image(result,self.directory,"anime-reference"),safe)
        result["outputs"]["9"]["images"][0]["filename"]="../another-job/anime-reference.png"
        with self.assertRaises(ValueError):workflow.history_image(result,self.directory,"anime-reference")

    @unittest.skipUnless(shutil.which("ffmpeg") and shutil.which("ffprobe"),"FFmpeg required for actual crop verification")
    def test_real_source_crop_has_73_frames_letterboxing_and_unchanged_original(self):
        # Replace only the test-owned placeholder with a synthetic original.
        self.movie.unlink()
        subprocess.run(["ffmpeg","-nostdin","-v","error","-n","-f","lavfi","-i","testsrc2=size=160x90:rate=24:duration=8","-c:v","libx264","-pix_fmt","yuv420p",str(self.movie)],check=True)
        self.worker.config.update(video_width=1024,video_height=640)
        stamp=workflow.fingerprint(self.movie);c=candidate(self.movie);f=workflow.SourceWorkflow(self.worker)
        with patch.object(self.worker,"command",wraps=self.worker.command) as command:
            clip,control,checks=f.prepare_candidate(c,1)
        self.assertEqual(workflow.fingerprint(self.movie),stamp)
        self.assertEqual(len(checks),5);self.assertTrue(all(x.stat().st_size for x in checks))
        jpg_commands=[call.args[0] for call in command.call_args_list if str(call.args[0][-1]).endswith(".jpg")]
        self.assertEqual([float(args[args.index("-ss")+1]) for args in jpg_commands],[0,.75,1.5,2.25,3])
        for path in checks:
            preview=workflow.read_probe(self.config,path)["streams"][0]
            self.assertEqual((preview["width"],preview["height"]),(640,400))
        raw=subprocess.check_output(["ffmpeg","-nostdin","-v","error","-i",str(control),"-frames:v","1","-f","rawvideo","-pix_fmt","rgb24","-"])
        self.assertEqual(len(raw),1024*640*3)
        self.assertLess(max(raw[:1024*30*3]),5)  # Preserved 16:9 field of view with letterboxing.
        self.assertGreater(max(raw[1024*100*3:1024*500*3]),50)
        self.assertEqual(clip["end_ms"]-clip["start_ms"],3042)

    @unittest.skipUnless(shutil.which("ffmpeg") and shutil.which("ffprobe"),"FFmpeg required for actual replay verification")
    def test_source_replay_preserves_all_121_frames_three_times_with_short_audio(self):
        self.assert_real_replay(frames=121)

    @unittest.skipUnless(shutil.which("ffmpeg") and shutil.which("ffprobe"),"FFmpeg required for native replay verification")
    def test_native_source_replay_keeps_1024_by_576_and_all_121_frames(self):
        self.assert_real_replay(frames=121, dimensions={"width":1024,"height":576})

    @unittest.skipUnless(shutil.which("ffmpeg") and shutil.which("ffprobe"),"FFmpeg required for frame timing verification")
    def test_source_replay_has_constant_pts_for_all_219_frames(self):
        self.assert_real_replay(frames=73, dimensions={"width":512,"height":320})

    @unittest.skipUnless(shutil.which("ffmpeg") and shutil.which("ffprobe"),"FFmpeg required for audio timing verification")
    def test_source_replay_rounds_up_for_spoken_audio_and_its_full_headroom(self):
        # 65,000 samples / 22,050 Hz + .2 s exceeds 75 frames, requiring 76.
        self.assert_real_replay(frames=73, dimensions={"width":256,"height":256},
                                audio_samples=65000, replay_frames=76)

    def test_source_replay_rejects_invalid_dimensions_before_media_processing(self):
        for dimensions in ({"width":0,"height":576}, {"width":1024,"height":-64},
                           {"width":True,"height":576}, {"width":"1024","height":576},
                           {"width":1024,"height":576.0}, {"width":None},
                           {"width":2112,"height":576}, {"width":1023,"height":576},
                           {"width":1024,"height":192}):
            with self.subTest(dimensions=dimensions):
                self.worker.state["source"]={"frames":73,"fps":24,**dimensions}
                with patch.object(self.worker,"command") as command:
                    with self.assertRaisesRegex(ValueError,"Source replay dimensions are invalid"):
                        self.worker.compose()
                    command.assert_not_called()

    def assert_real_replay(self, *, frames, dimensions=None, audio_samples=22050, replay_frames=None):
        replay_frames = frames if replay_frames is None else replay_frames
        video=self.directory/"animated.mp4"
        source_size=f'{dimensions["width"]}x{dimensions["height"]}' if dimensions else "160x90"
        subprocess.run(["ffmpeg","-nostdin","-v","error","-n","-f","lavfi","-i",f"testsrc2=size={source_size}:rate=24",
                        "-frames:v",str(frames),"-c:v","libx264","-pix_fmt","yuv420p",str(video)],check=True)
        spoken=self.directory/"short.wav"
        with wave.open(str(spoken),"wb") as wav:
            wav.setnchannels(1);wav.setsampwidth(2);wav.setframerate(22050);wav.writeframes(b"\0\0"*audio_samples)
        self.worker.state["source"]={"frames":frames,"fps":24,**(dimensions or {})}
        self.worker.state["shots"]=[{"title":"看看","english":"Look!","chinese":"看！","prompt":"Observed scene",
                                     "video_relative_path":str(video.relative_to(self.output)),
                                     "audio_relative_path":str(spoken.relative_to(self.output))} for _ in range(3)]
        self.worker.compose()
        result=workflow.read_probe(self.config,self.directory/"english-cartoon.mp4",count_frames=True)
        visual=next(x for x in result["streams"] if x["codec_type"]=="video")
        expected_dimensions=(dimensions["width"],dimensions["height"]) if dimensions else (768,512)
        self.assertEqual((visual["width"],visual["height"]),expected_dimensions)
        self.assertEqual(int(visual["nb_read_frames"]),replay_frames*3)
        self.assertEqual(int(visual["duration_ts"])*Fraction(visual["time_base"]),Fraction(replay_frames*3,24))
        timestamps=json.loads(subprocess.check_output(["ffprobe","-v","error","-select_streams","v:0",
            "-show_frames","-show_entries","frame=pts","-of","json",str(self.directory/"english-cartoon.mp4")]))
        pts=[frame["pts"] for frame in timestamps["frames"]]
        self.assertEqual(len(pts),replay_frames*3)
        self.assertEqual({(b-a)*Fraction(visual["time_base"]) for a,b in zip(pts,pts[1:])},{Fraction(1,24)})
        intermediate=workflow.read_probe(self.config,self.directory/"captioned-0.mov")
        audio=next(x for x in intermediate["streams"] if x["codec_type"]=="audio")
        self.assertGreaterEqual(Fraction(audio["duration"])+Fraction(1,48000),Fraction(audio_samples,22050)+Fraction(1,5))


if __name__=="__main__":unittest.main()
