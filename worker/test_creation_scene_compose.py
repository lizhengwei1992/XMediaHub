"""Scene-demo timing checks use synthetic local media, never NAS or GPU."""
from fractions import Fraction
import json
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import Mock, patch
import wave

import creation


class SceneComposeTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.output = self.root / "output"
        self.directory = self.output / "jobs" / ("c" * 32)
        self.directory.mkdir(parents=True)
        self.config = self.root / "config.json"
        self.config.write_text(json.dumps({"output_root": str(self.output), "output_share": "//fixture/output",
                                          "state_root": str(self.root / "state")}))
        self.worker = creation.Creation(self.config)
        self.worker.state = {"id": "c" * 32, "state": "running", "template_id": "scene-dialogue-demo-v1"}
        self.mount = patch.object(creation, "check_mount")
        self.mount.start()

    def tearDown(self):
        self.mount.stop()
        self.temp.cleanup()

    def fixtures(self, durations):
        shots = []
        for i, seconds in enumerate(durations):
            video = self.directory / f"shot-{i}.mp4"
            video.write_bytes(b"placeholder")
            shots.append({"shot_id": str(i), "title": "Fixture", "english": "Look!",
                          "duration_seconds": seconds, "video_relative_path": str(video.relative_to(self.output))})
        self.worker.state["shots"] = shots
        return shots

    def audio(self, index, seconds):
        path = self.directory / f"voice-{index}.wav"
        with wave.open(str(path), "wb") as wav:
            wav.setnchannels(1)
            wav.setsampwidth(2)
            wav.setframerate(22050)
            wav.writeframes(b"\0\0" * round(seconds * 22050))
        self.worker.state["shots"][index]["audio_relative_path"] = str(path.relative_to(self.output))

    def test_rejects_bad_counts_and_timing_before_media_processing(self):
        for durations in ([5, 5], [2] * 6, [3, 3, 3], [6, 6, 6], [True, 4, 4],
                          [None, 4, 4], ["3", 4, 4], [float("nan"), 4, 4],
                          [float("inf"), 4, 4], [-1, 6, 6], [5.001, 5, 5]):
            with self.subTest(durations=durations):
                self.fixtures(durations)
                with patch.object(self.worker, "command") as command:
                    with self.assertRaises(ValueError):
                        self.worker.compose()
                    command.assert_not_called()
        self.assertFalse((self.directory / "caption-0.txt").exists())

    def test_last_shot_audio_is_checked_before_any_intermediate_is_written(self):
        self.fixtures([3, 3, 3, 3])
        self.audio(3, 2.9)  # Needs 3.1 seconds with the normal speech tail.
        with patch.object(self.worker, "command") as command:
            with self.assertRaisesRegex(ValueError, "audio exceeds"):
                self.worker.compose()
            command.assert_not_called()
        self.assertFalse((self.directory / "caption-0.txt").exists())

    def test_timeline_validation_does_not_accept_cross_job_artifacts(self):
        shots = self.fixtures([4, 4, 4])
        shots[2]["video_relative_path"] = "jobs/other/file.mp4"
        with patch.object(self.worker, "command") as command:
            with self.assertRaisesRegex(ValueError, "another job"):
                self.worker.compose()
            command.assert_not_called()

    def test_three_and_four_shot_timelines_keep_all_shots_and_explicit_notes(self):
        for durations in ([4, 4, 4], [2.5, 3, 3, 3.5]):
            with self.subTest(durations=durations):
                self.fixtures(durations)
                self.audio(0, .5)
                self.worker.state["audio_note"] = "Two voices; mouth movement not yet reviewed."
                commands = []
                def command(args, timeout, cwd):
                    commands.append(args)
                    (Path(cwd) / args[-1]).write_bytes(b"fixture")
                with patch.object(self.worker, "command", side_effect=command):
                    self.worker.compose()
                self.assertEqual(len(commands), len(durations) + 1)
                concat = (self.directory / "concat.txt").read_text()
                self.assertEqual(concat.count("file 'captioned-"), len(durations))
                self.assertEqual(concat.count("duration "), len(durations))
                self.assertIn("anullsrc=r=48000:cl=mono", commands[1])
                self.assertEqual(self.worker.state["audio_note"], "Two voices; mouth movement not yet reviewed.")

    @unittest.skipUnless(shutil.which("ffmpeg") and shutil.which("ffprobe"), "FFmpeg required")
    def test_v2_uses_25fps_and_rejects_extending_short_video(self):
        fonts = [Path("/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf"),
                 Path("/System/Library/Fonts/Supplemental/Arial.ttf")]
        font = next((p for p in fonts if p.is_file()), None)
        filters = subprocess.check_output(["ffmpeg", "-hide_banner", "-filters"], text=True, stderr=subprocess.DEVNULL)
        if font is None or "drawtext" not in filters:
            self.skipTest("FFmpeg drawtext and a font are required")
        self.worker.state["template_id"] = "scene-dialogue-v2"
        self.worker.config.update(font_file=str(font), scene_canvas_width=320, scene_canvas_height=192)
        shots = self.fixtures([4.04, 5.08, 6, 4, 5])
        for i, shot in enumerate(shots):
            video = self.output / shot["video_relative_path"]
            subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-y", "-f", "lavfi", "-i",
                f"color=c=blue:size=160x96:rate=25:duration={shot['duration_seconds']}",
                "-c:v", "libx264", "-threads", "2", "-pix_fmt", "yuv420p", str(video)], check=True)
            self.audio(i, shot["duration_seconds"])
            shot["audio_timeline"] = True
        self.worker.state["shots"][4]["duration_seconds"] = 5.2
        with self.assertRaisesRegex(ValueError, "video is too short"):
            self.worker.compose()
        self.assertFalse((self.directory / "caption-0.txt").exists())
        self.worker.state["shots"][4]["duration_seconds"] = 5
        self.worker.compose()
        final = self.directory / "english-cartoon.mp4"
        probe = json.loads(subprocess.check_output(["ffprobe", "-v", "error", "-count_frames",
            "-show_streams", "-of", "json", str(final)]))
        video = next(s for s in probe["streams"] if s["codec_type"] == "video")
        self.assertEqual(video["avg_frame_rate"], "25/1")
        self.assertEqual(int(video["nb_read_frames"]), 603)
        self.assertEqual(self.worker.state["composition"]["shot_frames"], [101, 127, 150, 100, 125])
        timeline = json.loads(subprocess.check_output(["ffprobe", "-v", "error", "-select_streams", "v:0",
            "-show_frames", "-show_entries", "frame=pts", "-of", "json", str(final)]))["frames"]
        pts = [x["pts"] for x in timeline]
        self.assertEqual({(b-a)*Fraction(video["time_base"]) for a,b in zip(pts,pts[1:])}, {Fraction(1,25)})

    @unittest.skipUnless(shutil.which("ffmpeg") and shutil.which("ffprobe"), "FFmpeg required")
    def test_five_shot_output_has_exact_cfr_timing_and_the_fifth_picture(self):
        fonts = [Path("/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf"),
                 Path("/System/Library/Fonts/Supplemental/Arial.ttf")]
        font = next((p for p in fonts if p.is_file()), None)
        filters = subprocess.check_output(["ffmpeg", "-hide_banner", "-filters"], text=True, stderr=subprocess.DEVNULL)
        if font is None or "drawtext" not in filters:
            self.skipTest("FFmpeg drawtext and a font are required")
        self.worker.config.update(font_file=str(font), scene_canvas_width=320, scene_canvas_height=192)
        shots = self.fixtures([2.2, 2.6, 2.7, 2.5, 3])
        for i, (shot, color) in enumerate(zip(shots, ("red", "green", "blue", "yellow", "magenta"))):
            video = creation.within(self.output, shot["video_relative_path"], self.worker.state["id"])
            # Fixture placeholders are ours; replace only these local test files.
            subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-y", "-f", "lavfi", "-i",
                            f"color=c={color}:size=160x96:rate=16:duration=0.25", "-c:v", "libx264",
                            "-threads", "2", "-pix_fmt", "yuv420p", str(video)], check=True)
            if i in (0, 4):
                self.audio(i, 1)
        self.worker.compose()
        final = self.directory / "english-cartoon.mp4"
        probe = json.loads(subprocess.check_output(["ffprobe", "-v", "error", "-count_frames", "-show_streams",
                                                   "-of", "json", str(final)]))
        visual = next(s for s in probe["streams"] if s["codec_type"] == "video")
        frames = [53, 63, 65, 60, 72]
        self.assertEqual(self.worker.state["composition"]["shot_frames"], frames)
        self.assertEqual(int(visual["nb_read_frames"]), sum(frames))
        self.assertEqual((visual["width"], visual["height"]), (320, 192))
        self.assertEqual(int(visual["duration_ts"]) * Fraction(visual["time_base"]), Fraction(sum(frames), 24))
        timeline = json.loads(subprocess.check_output(["ffprobe", "-v", "error", "-select_streams", "v:0",
            "-show_frames", "-show_entries", "frame=pts", "-of", "json", str(final)]))["frames"]
        pts = [p["pts"] for p in timeline]
        self.assertEqual({(b-a) * Fraction(visual["time_base"]) for a, b in zip(pts, pts[1:])}, {Fraction(1, 24)})
        self.assertEqual(next(s for s in probe["streams"] if s["codec_type"] == "audio")["codec_name"], "aac")
        offset = 0
        channel_checks = [(True, False, False), (False, True, False), (False, False, True),
                          (True, True, False), (True, False, True)]
        for length, channels in zip(frames, channel_checks):
            rgb = subprocess.check_output(["ffmpeg", "-nostdin", "-v", "error", "-ss", str((offset + length / 2) / 24),
                "-i", str(final), "-vf", "crop=16:16:(iw-16)/2:(ih-16)/2,scale=1:1", "-frames:v", "1",
                "-f", "rawvideo", "-pix_fmt", "rgb24", "-"])
            self.assertEqual(len(rgb), 3)
            for value, high in zip(rgb, channels):
                self.assertGreater(value, 90) if high else self.assertLess(value, 35)
            offset += length
        subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-i", str(final), "-f", "null", "-"], check=True)


if __name__ == "__main__":
    unittest.main()
