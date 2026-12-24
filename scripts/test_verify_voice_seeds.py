import importlib.util
import array
import json
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

spec = importlib.util.spec_from_file_location("verify_voice_seeds", Path(__file__).with_name("verify-voice-seeds.py"))
verifier = importlib.util.module_from_spec(spec)
spec.loader.exec_module(verifier)


def manifest():
    return {"format": "xmediahub.voice-seeds.v1", "batchID": "synthetic-batch", "createdAt": "2026-12-04T00:00:00Z",
            "title": "Synthetic voice acceptance fixture", "sourceLabel": "fixture", "method": "synthetic",
            "coverage": {"videoCount": 1, "analyzedSeconds": 4.0, "description": "Synthetic four-second source only"},
            "sources": [{"id": "source", "relativePath": "source.wav", "fileSize": 1, "durationMs": 4000}],
            "groups": [{"id": "group-1", "sampleIDs": ["clip-1"]}],
            "samples": [{"id": "clip-1", "sourceID": "source", "startMs": 200, "endMs": 1200,
                         "audioRelativePath": "clip.wav", "transcript": None,
                         "quality": {"tier": "review", "reasons": ["Synthetic; no identity claim"],
                                     "metrics": {"rms": 0.1}, "overlap": "unknown", "method": "fixture"}}]}


class VoiceSeedContractTests(unittest.TestCase):
    def test_unknown_overlap_stays_explicit_and_can_pass_schema(self):
        value = manifest()
        verifier.validate_manifest(value)
        self.assertEqual(value["samples"][0]["quality"]["overlap"], "unknown")

    def test_duplicate_membership_or_uncovered_sample_is_rejected(self):
        for alteration in (lambda x: x["groups"].append({"id": "other", "sampleIDs": ["clip-1"]}),
                           lambda x: x["groups"][0].update(sampleIDs=["missing"])):
            value = manifest()
            alteration(value)
            with self.assertRaises(verifier.VerificationError):
                verifier.validate_manifest(value)

    def test_interval_bounds_and_boolean_times_are_rejected(self):
        for start, end in ((-1, 2000), (200, 4001), (500, 500), (True, 2000)):
            value = manifest()
            value["samples"][0].update(startMs=start, endMs=end)
            with self.assertRaises(verifier.VerificationError):
                verifier.validate_manifest(value)

    def test_missing_overlap_method_and_nonfinite_metrics_are_rejected(self):
        for patch in ({"overlap": None}, {"method": ""}, {"metrics": {"score": float("nan")}}):
            value = manifest()
            value["samples"][0]["quality"].update(patch)
            with self.assertRaises(verifier.VerificationError):
                verifier.validate_manifest(value)

    def test_path_traversal_and_symlink_escape_are_rejected(self):
        with tempfile.TemporaryDirectory() as temporary:
            base = Path(temporary)
            root = base / "batch"
            root.mkdir()
            outside = base / "outside.wav"
            outside.write_bytes(b"fixture")
            (root / "link.wav").symlink_to(outside)
            for name in ("../outside.wav", str(outside), "link.wav"):
                with self.assertRaises(verifier.VerificationError):
                    verifier.relative_file(root, name)

    def test_duplicate_json_keys_are_rejected(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "manifest.json"
            path.write_text('{"format":"xmediahub.voice-seeds.v1","format":"other"}')
            with self.assertRaises(verifier.VerificationError):
                verifier.load_manifest(path)

    def test_pcm_rounding_tolerance_is_explicit_and_does_not_realign(self):
        actual = array.array("h", [100, 2000, -3000]).tobytes()
        rounded = array.array("h", [101, 2001, -3001]).tobytes()
        result = verifier.compare_pcm(actual, rounded)
        self.assertFalse(result["sourcePCMExact"])
        self.assertEqual(result["sourcePCMMaxDeltaLSB"], 1)
        self.assertTrue(result["sourcePCMFrameCountExact"])
        with self.assertRaises(verifier.VerificationError):
            verifier.compare_pcm(actual, array.array("h", [2000, -3000, 100]).tobytes())

    @unittest.skipUnless(shutil.which("ffmpeg") and shutil.which("ffprobe"), "requires CPU FFmpeg")
    def test_full_decode_and_source_pcm_comparison_detect_wrong_audio(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            batch = root / "batch"
            batch.mkdir()
            source = root / "source.wav"
            clip = batch / "clip.wav"
            subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-f", "lavfi", "-i",
                            "sine=frequency=440:sample_rate=48000:duration=4", "-ac", "2", "-c:a", "pcm_s16le", str(source)], check=True)
            subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-ss", "0.2", "-i", str(source), "-t", "1", "-map", "0:a:0",
                            "-vn", "-c:a", "pcm_s16le", str(clip)], check=True)
            value = manifest()
            value["sources"][0]["fileSize"] = source.stat().st_size
            path = batch / "manifest.json"
            path.write_text(json.dumps(value))
            result = verifier.verify(path, root)
            self.assertEqual(result["fullyDecodedSamples"], 1)
            self.assertEqual(result["sourcePCMCheckedSamples"], 1)
            self.assertTrue(result["samples"][0]["sourcePCMExact"])
            self.assertFalse(result["identityVerified"])
            self.assertFalse(result["humanListeningCompleted"])
            bad_digest = dict(value)
            bad_digest["samples"] = [dict(value["samples"][0], audioSHA256="0" * 64)]
            path.write_text(json.dumps(bad_digest))
            with self.assertRaisesRegex(verifier.VerificationError, "SHA256"):
                verifier.verify(path, root)
            path.write_text(json.dumps(value))
            subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-y", "-f", "lavfi", "-i",
                            "sine=frequency=990:sample_rate=48000:duration=1", "-ac", "2", "-c:a", "pcm_s16le", str(clip)], check=True)
            with self.assertRaisesRegex(verifier.VerificationError, "does not match"):
                verifier.verify(path, root)


if __name__ == "__main__":
    unittest.main()
