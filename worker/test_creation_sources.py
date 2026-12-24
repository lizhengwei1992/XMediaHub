import copy
import unittest

import creation_sources as sources


def fixture():
    return {"format": sources.FORMAT, "assets": [{
        "id": "asset-a", "version_id": "version-a", "fingerprint": "a" * 64,
        "kind": "video", "status": "completed", "relative_path": "家庭/day one.mp4",
        "duration_ms": 20000, "video_stream_index": 0, "source_start_seconds": 0,
        "summary": "摘要不是选段依据", "transcript": [{"text": "我要喝水", "start_ms": 1000, "end_ms": 2000}],
        "windows": [{"id": "window-a", "status": "succeeded", "start_ms": 0, "end_ms": 20000,
                     "description": "户外草坪边，一名女孩手持绿色泡泡棒吹泡泡，成人在旁观看。",
                     "actions": ["女孩吹泡泡", "成人观看"], "quality_notes": ["光线充足"],
                     "uncertainty": "只有稀疏采样，无法确认连续动作。", "sample_ms": [2500, 7500, 12500, 17500],
                     "frame_inputs": [{"source_ms": t, "sha256": "b" * 64} for t in [2500, 7500, 12500, 17500]]}]
    }]}


def probe(duration="20", start="0", format_start="0"):
    return {"format": {"duration": "30", "start_time": format_start},
            "streams": [{"index": 0, "codec_type": "video", "width": 1920, "height": 1080,
                         "duration": duration, "start_time": start, "disposition": {"attached_pic": 0}},
                        {"index": 1, "codec_type": "audio", "duration": "30"}]}


class CreationSourcesTests(unittest.TestCase):
    def test_only_successful_visual_evidence_can_support_a_topic(self):
        batch = fixture()
        first = sources.build_candidates(batch)
        self.assertTrue(first)
        self.assertEqual({x["topic"] for x in first}, {"bubbles"})
        self.assertTrue(all("稀疏采样" in x["coverage_note"] for x in first))
        window = batch["assets"][0]["windows"][0]
        window["description"] = "成人独自在桌旁观看水杯，背景有儿童椅和绘本。"
        window["actions"] = ["观看"]
        self.assertEqual(sources.build_candidates(batch), [])
        window["description"] = "一名儿童坐在椅子上，背景有书架。"
        window["actions"] = ["坐着"]
        self.assertEqual(sources.build_candidates(batch), [])  # ASR's water cannot create a drinking scene.
        window.update(description="女孩手持泡泡棒吹泡泡。", actions=["吹泡泡"], status="failed")
        self.assertEqual(sources.build_candidates(batch), [])

    def test_bad_quality_and_complex_motion_are_rejected_but_negation_is_not(self):
        for note in ("光线昏暗", "人物被遮挡", "画面模糊", "镜头剧烈晃动", "画面中儿童快速奔跑", "blurry", "camera shake"):
            batch = fixture(); batch["assets"][0]["windows"][0]["quality_notes"] = [note]
            with self.subTest(note=note):
                self.assertEqual(sources.build_candidates(batch), [])
        batch = fixture(); batch["assets"][0]["windows"][0]["quality_notes"] = ["没有明显遮挡，画面不模糊", "无显著遮挡"]
        self.assertTrue(sources.build_candidates(batch))
        batch["assets"][0]["windows"][0]["description"] += "画面随后快速移动，儿童奔跑。"
        self.assertEqual(sources.build_candidates(batch), [])

    def test_child_objects_and_negated_child_are_not_person_evidence(self):
        for description in ("没有儿童，只有儿童玩具车，成人在玩玩具车。", "桌上有儿童绘本和水杯，成人在喝水。",
                            "图案中的女孩手持泡泡棒，成人观看。", "A children's book shows bubbles and a wand."):
            batch = fixture(); batch["assets"][0]["windows"][0]["description"] = description
            with self.subTest(description=description):
                self.assertEqual(sources.build_candidates(batch), [])

    def test_snack_does_not_become_water_due_to_a_background_cup(self):
        batch = fixture(); w = batch["assets"][0]["windows"][0]
        w.update(description="一名幼童坐在桌前手持饼干进食，桌上另有水杯和绘本。", actions=["幼童进食", "手持饼干"])
        self.assertEqual({x["topic"] for x in sources.build_candidates(batch)}, {"snack"})

    def test_ranges_anchor_real_samples_and_stay_in_window_and_short_asset(self):
        batch = fixture(); a = batch["assets"][0]; w = a["windows"][0]
        a["duration_ms"] = 9500
        w.update(start_ms=6000, end_ms=20000, sample_ms=[6250, 9000, 9999])
        w["frame_inputs"] = [{"source_ms": t, "sha256": "b"*64} for t in [6250, 9000, 9999]]
        items = sources.build_candidates(batch)
        self.assertEqual(len(items), 1)  # Clamping near both edges produces the same identity.
        self.assertEqual((items[0]["start_ms"], items[0]["end_ms"]), (6000, 9500))
        self.assertEqual(items[0]["sample_ms"], [6250, 9000])
        w["frame_inputs"] = []
        self.assertEqual(sources.build_candidates(batch), [])
        w["frame_inputs"] = [{"source_ms": 9000, "sha256": "b"*64}]; w["start_ms"] = 7000
        self.assertEqual(sources.build_candidates(batch), [])  # Less than three seconds.

    def test_ids_preserve_version_and_windows_and_do_not_mutate_input(self):
        batch = fixture(); original = copy.deepcopy(batch)
        first = sources.build_candidates(batch)
        self.assertEqual(batch, original)
        self.assertEqual(first, sources.build_candidates(batch))
        self.assertEqual(len(first), len({x["candidate_id"] for x in first}))
        batch["assets"][0]["version_id"] = "new-version"
        second = sources.build_candidates(batch)
        self.assertFalse({x["candidate_id"] for x in first} & {x["candidate_id"] for x in second})

    def test_recorded_stream_timing_excludes_audio_tail_and_late_video_start(self):
        batch = fixture(); a = batch["assets"][0]
        a["source_start_seconds"] = 10
        a["streams"] = [{"index": 0, "codec_type": "video", "start_time": "10.5", "duration": "19.48"}]
        items = sources.build_candidates(batch)
        self.assertTrue(items)
        self.assertGreaterEqual(min(x["start_ms"] for x in items), 500)
        self.assertLessEqual(max(x["end_ms"] for x in items), 19980)
        a["streams"][0]["disposition"] = {"attached_pic": 1}
        self.assertEqual(sources.build_candidates(batch), [])

    def test_path_validation_rejects_traversal_without_silent_normalization(self):
        self.assertEqual(sources.safe_relative_path("家庭/day one.mp4"), "家庭/day one.mp4")
        for value in ("../x.mp4", "/x.mp4", "a/../x.mp4", "a/./x.mp4", "a//x.mp4", "a/", "C:/x.mp4",
                      "a\\x.mp4", "~/.secret", "a\x00.mp4", "a\n.mp4", "a/%2e%2e/x.mp4", "a%2fx.mp4", ""):
            with self.subTest(path=value), self.assertRaises(ValueError):
                sources.safe_relative_path(value)
        batch = fixture(); batch["assets"][0]["relative_path"] = "../x.mp4"
        self.assertEqual(sources.build_candidates(batch), [])

    def test_malformed_records_are_skipped_without_inventing_sampling(self):
        for field, value in (("frame_inputs", None), ("quality_notes", "fine"), ("actions", [42]),
                             ("sample_ms", [True, 1.2, -1]), ("start_ms", True)):
            batch = fixture(); batch["assets"][0]["windows"][0][field] = value
            with self.subTest(field=field):
                self.assertEqual(sources.build_candidates(batch), [])
        with self.assertRaises(ValueError):
            sources.build_candidates({"format": "unknown", "assets": []})

    def test_random_selection_reproducible_and_avoids_recent_window(self):
        batch = fixture(); second = copy.deepcopy(batch["assets"][0]); second["id"] = "asset-b"; second["windows"][0]["id"] = "window-b"
        batch["assets"].append(second)
        items = sources.build_candidates(batch)
        chosen = sources.choose_candidate(items, [], 12)
        self.assertEqual(chosen, sources.choose_candidate(list(reversed(items)), [], 12))
        other = sources.choose_candidate(items, [chosen["candidate_id"]], 12)
        self.assertNotEqual(chosen["asset_id"], other["asset_id"])
        other["description"] = "mutated result"
        self.assertFalse(any(x["description"] == "mutated result" for x in items))
        self.assertGreater(len({sources.choose_candidate(items, [], seed)["candidate_id"] for seed in range(20)}), 1)

    def test_selection_exhaustion_reuses_least_recent_and_handles_singleton(self):
        items = sources.build_candidates(fixture()); recent = [x["candidate_id"] for x in items]
        self.assertEqual(sources.choose_candidate(items, recent, 0)["candidate_id"], recent[0])
        self.assertEqual(sources.choose_candidate(items[:1], recent, 0), items[0])
        with self.assertRaises(ValueError):
            sources.choose_candidate([], [], 0)
        with self.assertRaises(ValueError):
            sources.choose_candidate(items, [], True)
        bad = copy.deepcopy(items[0]); bad["score"] = float("nan")
        with self.assertRaises(ValueError):
            sources.choose_candidate([bad], [], 0)

    def test_current_attempts_prioritize_untried_assets_even_over_recent_history(self):
        items=sources.build_candidates(fixture())
        other=copy.deepcopy(items[0]);other.update(asset_id="asset-b",candidate_id="candidate-b",score=1)
        candidates=items+[other]
        chosen=sources.choose_candidate(candidates,[other["candidate_id"]],0,attempted_asset_ids=[items[0]["asset_id"]])
        self.assertEqual(chosen["asset_id"],"asset-b")
        reused=sources.choose_candidate(candidates,[],0,attempted_asset_ids=[items[0]["asset_id"],"asset-b"])
        self.assertIn(reused["candidate_id"],{item["candidate_id"] for item in candidates})
        with self.assertRaises(ValueError):sources.choose_candidate(candidates,[],0,attempted_asset_ids="asset-a")

    def test_probe_uses_main_video_duration_not_audio_or_attached_thumbnail(self):
        candidate = sources.build_candidates(fixture())[0]
        value = sources.validate_probed_range(candidate, probe())
        self.assertEqual(value["video_stream_index"], 0)
        with self.assertRaises(ValueError):
            sources.validate_probed_range(candidate, probe(duration="2"))
        value = probe(); value["streams"][0]["disposition"]["attached_pic"] = 1
        with self.assertRaises(ValueError):
            sources.validate_probed_range(candidate, value)
        value = probe(); del value["streams"][0]["duration"]
        with self.assertRaises(ValueError):
            sources.validate_probed_range(candidate, value)
        value["streams"][0].update(duration_ts=600000, time_base="1/30000")
        self.assertEqual(sources.validate_probed_range(candidate, value)["video_duration_ms"], 20000)

    def test_probe_nonzero_stream_start_and_malformed_ranges_fail_closed(self):
        c = sources.build_candidates(fixture())[0]
        c.update(start_ms=1000, end_ms=6000, source_start_seconds=10)
        p = probe(duration="20", start="10.5", format_start="10")
        self.assertEqual(sources.validate_probed_range(c, p)["video_start_offset_ms"], 500)
        c.update(start_ms=0, end_ms=5000)
        with self.assertRaises(ValueError):
            sources.validate_probed_range(c, p)
        c.update(start_ms=1000, end_ms=6000, source_start_seconds=0)
        with self.assertRaises(ValueError):
            sources.validate_probed_range(c, p)
        for bad in ("NaN", "Infinity", "-1", "0"):
            with self.subTest(duration=bad), self.assertRaises(ValueError):
                sources.validate_probed_range(c, probe(duration=bad))
        c["end_ms"] = 9000
        with self.assertRaises(ValueError):
            sources.validate_probed_range(c, probe())


if __name__ == "__main__":
    unittest.main()
