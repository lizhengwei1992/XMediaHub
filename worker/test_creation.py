import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch, Mock
import wave

import creation


def storyboard():
    return [{"title": "喝水", "english": line, "chinese": "一起喝水。", "prompt": "An orange cartoon fox in a teal shirt shares water with a pale cream fox in a sunny park."}
            for line in ("Would you like some water?", "Yes, please!", "Here you are.")]


class WorkerTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.output = self.root / "nas" / "creation"
        self.output.mkdir(parents=True)
        self.config = {"output_root": str(self.output), "output_share": "//fixture/output",
                       "state_root": str(self.root / "state"), "tmux_session": "fixture",
                       "python": "/usr/bin/python3", "inference_script": "/fixture/inference.py",
                       "key_file": str(self.root / "key")}
        self.config_path = self.root / "config.json"
        self.config_path.write_text(json.dumps(self.config))
        self.mount = patch.object(creation, "check_mount")
        self.mount.start()

    def tearDown(self):
        self.mount.stop()
        self.temp.cleanup()

    def worker(self):
        return creation.Creation(self.config_path)

    def queued(self, worker):
        with patch.object(creation.subprocess, "run") as run:
            result = worker.submit({"theme": "喝水", "template_id": creation.TEMPLATE})
            self.assertEqual(run.call_args.args[0][:2], ["tmux", "new-window"])
        return result

    def test_no_nas_creates_no_job_or_output_fallback(self):
        worker = self.worker()
        with patch.object(creation, "check_mount", side_effect=RuntimeError("not mounted")):
            with self.assertRaises(RuntimeError):
                worker.submit({"theme": "water"})
        self.assertFalse((self.output / "jobs").exists())
        self.assertFalse(worker.latest.exists())

    def test_submission_is_serial_and_idempotent_while_active(self):
        first = self.queued(self.worker())
        with patch.object(creation.subprocess, "run") as run:
            second = self.worker().submit({"theme": "different"})
            run.assert_not_called()
        self.assertEqual(first["id"], second["id"])
        self.assertEqual(second["theme"], "喝水")

    def test_run_lock_prevents_second_submission(self):
        worker = self.worker()
        with creation.exclusive(worker.state_root / "run.lock"):
            with self.assertRaises(creation.Busy):
                worker.submit({"theme": "water"})

    def test_idle_status_never_requires_nas(self):
        worker = self.worker()
        with patch.object(creation, "check_mount", side_effect=RuntimeError("offline")):
            self.assertEqual(worker.status()["state"], "idle")

    def test_intermediate_state_remains_local_if_nas_disappears(self):
        worker=self.worker();self.queued(worker)
        with patch.object(creation,"check_mount",side_effect=RuntimeError("offline")):
            with self.assertRaises(RuntimeError):worker.save(state="running",stage="animating",progress=.5)
        self.assertEqual(worker.status()["stage"],"animating")
        self.assertEqual(creation.read_json(worker.job_path())["state"],"queued")

    def test_caption_validation_limits_language_and_length(self):
        value = {"shots": storyboard()}
        self.assertEqual(len(creation.validate_story(value)), 3)
        value["shots"][0]["english"] = "one two three four five six seven eight"
        with self.assertRaises(ValueError):
            creation.validate_story(value)
        value["shots"][0]["english"] = "Hello\nworld"
        with self.assertRaises(ValueError):
            creation.validate_story(value)

    def test_artifacts_cannot_escape_output_or_reference_other_jobs(self):
        for relative in ("../private", "/tmp/private", "jobs/other/x.png", "jobs/one/../../private", "jobs\\one\\x.png"):
            with self.assertRaises(ValueError):
                creation.within(self.output, relative, "one")
        (self.output / "jobs/one").mkdir(parents=True)
        (self.output / "jobs/one/link").symlink_to(self.root, target_is_directory=True)
        with self.assertRaises(ValueError):
            creation.within(self.output, "jobs/one/link/config.json", "one")

    def test_failure_restores_model_and_preserves_existing_shots(self):
        worker = self.worker()
        job = self.queued(worker)
        lease = Mock(suspended=True)
        worker.storyboard = Mock(return_value=storyboard())
        worker.inference = Mock(side_effect=RuntimeError("inference failed"))
        with patch.object(creation, "GPULease", return_value=lease):
            self.assertEqual(worker.run(job["id"]), 1)
        lease.acquire.assert_called_once()
        lease.restore.assert_called_once()
        state = worker.status()
        self.assertEqual(state["state"], "failed")
        self.assertEqual(len(state["shots"]), 3)
        self.assertTrue(worker.job_path().is_file())

    def test_gpu_acquisition_failure_still_restores_stopped_model(self):
        worker = self.worker()
        job = self.queued(worker)
        lease = Mock(suspended=True)
        lease.acquire.side_effect = RuntimeError("other GPU process consumes memory")
        worker.storyboard = Mock(return_value=storyboard())
        worker.inference = Mock()
        with patch.object(creation, "GPULease", return_value=lease):
            self.assertEqual(worker.run(job["id"]), 1)
        lease.restore.assert_called_once()
        worker.inference.assert_not_called()

    def test_restoration_error_does_not_report_success(self):
        worker = self.worker()
        job = self.queued(worker)
        lease = Mock(suspended=True)
        lease.restore.side_effect = RuntimeError("restoration unavailable")
        worker.storyboard = Mock(return_value=storyboard())
        worker.inference = Mock()
        worker.compose = Mock()
        with patch.object(creation, "GPULease", return_value=lease):
            self.assertEqual(worker.run(job["id"]), 1)
        self.assertEqual(worker.status()["state"], "failed")

    def test_inference_cannot_change_story_or_cross_job_paths(self):
        worker = self.worker()
        job = self.queued(worker)
        worker.state["shots"] = storyboard()
        worker.save()
        def malicious_stage(*args, **kwargs):
            data = creation.read_json(worker.job_path())
            data["shots"][0]["english"] = "Changed"
            creation.atomic_json(worker.job_path(), data)
        worker.command = malicious_stage
        with self.assertRaisesRegex(ValueError, "changed approved"):
            worker.inference("images")

    def test_subtitles_are_text_files_with_expansion_disabled(self):
        worker = self.worker()
        self.queued(worker)
        worker.state["shots"] = storyboard()
        worker.state["shots"][0]["english"] = "Let's drink %{water}!"
        for i, shot in enumerate(worker.state["shots"]):
            relative = "jobs/" + worker.state["id"] + "/shot-" + str(i) + ".mp4"
            creation.within(worker.output, relative, worker.state["id"]).write_bytes(b"video fixture")
            shot["video_relative_path"] = relative
        calls = []
        def fake_command(args, timeout=0, cwd=None):
            calls.append(args)
            (Path(cwd) / args[-1]).write_bytes(b"output fixture")
        worker.command = fake_command
        worker.compose()
        vf = calls[0][calls[0].index("-vf") + 1]
        self.assertIn("textfile=caption-0.txt", vf)
        self.assertIn("expansion=none", vf)
        self.assertIn("scale=768:512:", vf)
        self.assertIn("fontsize=32:", vf)
        self.assertIn("y=h-th-24,", vf)
        self.assertNotIn("%{water}", vf)
        self.assertIn("Let's drink", (worker.job_path().parent / "caption-0.txt").read_text())
        self.assertTrue(worker.state["final_video_relative_path"].endswith("english-cartoon.mp4"))
        self.assertNotIn("duration ", (worker.job_path().parent / "concat.txt").read_text())

    @unittest.skipUnless(shutil.which("ffmpeg") and shutil.which("ffprobe"), "FFmpeg required")
    def test_real_compose_encodes_audio_once_and_preserves_long_spoken_line(self):
        fonts = [Path("/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf"), Path("/System/Library/Fonts/Supplemental/Arial.ttf")]
        font = next((f for f in fonts if f.is_file()), None)
        if font is None:
            self.skipTest("No test font available")
        filters = subprocess.run(["ffmpeg", "-hide_banner", "-filters"], capture_output=True, text=True, check=True).stdout
        if "drawtext" not in filters:
            self.skipTest("FFmpeg drawtext required")
        worker = self.worker()
        self.queued(worker)
        worker.config.update(font_file=str(font), shot_seconds=1)
        worker.state["shots"] = storyboard()
        worker.state["shots"][0]["english"] = "Let's drink %{water}!"
        directory = worker.job_path().parent
        subprocess.run(["ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i",
                        "testsrc2=size=128x96:rate=24:duration=0.25", "-c:v", "libx264", "-threads", "2",
                        "-pix_fmt", "yuv420p", str(directory / "source.mp4")], check=True)
        for i, shot in enumerate(worker.state["shots"]):
            shot["video_relative_path"] = "jobs/" + worker.state["id"] + "/source.mp4"
            shot["audio_relative_path"] = "jobs/" + worker.state["id"] + "/audio-" + str(i) + ".wav"
            with wave.open(str(creation.within(worker.output, shot["audio_relative_path"], worker.state["id"])), "wb") as audio:
                audio.setnchannels(1)
                audio.setsampwidth(2)
                audio.setframerate(22050)
                audio.writeframes(b"\0\0" * round(22050 * (1.2 if i == 0 else .1)))
        worker.compose()
        final = creation.within(worker.output, worker.state["final_video_relative_path"], worker.state["id"])
        probe = json.loads(subprocess.check_output(["ffprobe", "-v", "error", "-show_format", "-show_streams", "-of", "json", str(final)]))
        self.assertEqual([s["codec_name"] for s in probe["streams"]], ["h264", "aac"])
        self.assertEqual((probe["streams"][0]["width"], probe["streams"][0]["height"]), (768,512))
        self.assertAlmostEqual(float(probe["format"]["duration"]), 3.4, delta=.12)
        subprocess.run(["ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error", "-i", str(final), "-f", "null", "-"], check=True)
        intermediate = json.loads(subprocess.check_output(["ffprobe", "-v", "error", "-show_streams", "-of", "json", str(directory / "captioned-0.mov")]))
        self.assertEqual(next(s for s in intermediate["streams"] if s["codec_type"] == "audio")["codec_name"], "pcm_s16le")


class GPUChecks(unittest.TestCase):
    def setUp(self):
        self.proc_temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.proc_temp.cleanup)
        self.proc = Path(self.proc_temp.name)
        self.config = {"qwen_binary": "/fixture/llama-server", "qwen_model": "/fixture/model.gguf",
                       "qwen_url": "http://127.0.0.1:8081", "tmux_session": "fixture",
                       "qwen_restore_command": "trusted-config-command"}

    def process(self, pid, *extra):
        path = self.proc / str(pid)
        path.mkdir()
        args = ["/fixture/ld-linux", "--library-path", "/fixture/lib",
                self.config["qwen_binary"], "-m", self.config["qwen_model"], *extra]
        (path / "cmdline").write_bytes(("\0".join(args) + "\0").encode())

    def proc_entries(self):
        return patch.object(creation.Path, "iterdir", return_value=list(self.proc.iterdir()))

    def test_same_binary_and_model_on_another_port_is_not_owned(self):
        self.process(123, "--port", "8821")
        with self.proc_entries():
            self.assertEqual(creation.GPULease(self.config).model_pids(), [])

    def test_server_without_explicit_port_is_not_owned(self):
        self.process(123)
        with self.proc_entries():
            self.assertEqual(creation.GPULease(self.config).model_pids(), [])

    def test_configured_port_matches_with_private_loader_prefix(self):
        self.process(123, "--port", "8081")
        self.process(124, "--port", "8821")
        with self.proc_entries():
            self.assertEqual(creation.GPULease(self.config).model_pids(), [123])

    def test_inline_port_matches_but_ambiguous_or_incomplete_ports_do_not(self):
        self.process(123, "--port=8081")
        self.process(124, "--port", "8081", "--port=8821")
        self.process(125, "--port")
        with self.proc_entries():
            self.assertEqual(creation.GPULease(self.config).model_pids(), [123])

    def test_missing_or_invalid_config_port_is_not_inferred(self):
        self.process(123, "--port", "8081")
        for url in (None, "http://127.0.0.1", "http://127.0.0.1:invalid", "http://127.0.0.1:65536"):
            with self.subTest(url=url), self.proc_entries():
                self.assertEqual(creation.GPULease({**self.config, "qwen_url": url}).model_pids(), [])

    def test_other_port_does_not_suppress_restoring_configured_service(self):
        self.process(123, "--port", "8821")
        lease = creation.GPULease(self.config)
        lease.suspended = True
        with self.proc_entries(), patch.object(creation.subprocess, "run") as run, \
                patch.object(creation, "http_json", return_value={"status": "ok"}) as http, \
                patch.object(creation.os, "kill") as kill:
            lease.restore()
        run.assert_called_once_with(["tmux", "new-window", "-d", "-t", "fixture",
            "-n", "creation-model-restore", "trusted-config-command"], check=True, timeout=10)
        http.assert_called_once_with("http://127.0.0.1:8081/health", timeout=4)
        kill.assert_not_called()
        self.assertFalse(lease.suspended)

    def test_busy_model_is_not_signalled(self):
        lease = creation.GPULease({"qwen_restore_command": "trusted-config-command"})
        lease.model_pids = Mock(return_value=[123])
        lease.assert_idle = Mock(side_effect=RuntimeError("busy"))
        with patch.object(creation.os, "kill") as kill:
            with self.assertRaises(RuntimeError):
                lease.acquire()
            kill.assert_not_called()
        self.assertFalse(lease.suspended)

    def test_multiple_matching_servers_are_not_signalled(self):
        lease = creation.GPULease({})
        lease.model_pids = Mock(return_value=[123, 124])
        with patch.object(creation.os, "kill") as kill:
            with self.assertRaises(RuntimeError):
                lease.acquire()
            kill.assert_not_called()

    def test_remote_urls_are_rejected_before_private_auth_is_sent(self):
        with self.assertRaises(ValueError):
            creation.local_url("http://example.invalid:8080")
        self.assertEqual(creation.local_url("http://127.0.0.1:8080/"), "http://127.0.0.1:8080")


if __name__ == "__main__":
    unittest.main()
