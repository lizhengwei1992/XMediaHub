import json
import unittest

from creation_multitalk_graphs import build_multitalk_sample_graph, build_multitalk_decode_graph


MODELS = {
    "multitalk_base": "I2V/wan21-i2v-480p-fp8-scaled.safetensors",
    "multitalk_module": "multitalk-fp8.safetensors",
    "multitalk_wav2vec": "wav2vec2-chinese-base_fp16.safetensors",
    "multitalk_clip_vision": "clip_vision_h.safetensors",
    "wan_vae": "wan_2.1_vae.safetensors",
}
SHOT = dict(conditioning_file="speech-text.safetensors", reference_image="speaker.png",
            audio_file="speaker-padded.wav", latent_prefix="speaker", frames=81)


class MultiTalkGraphTests(unittest.TestCase):
    def test_audio_image_and_output_timing_agree(self):
        sample = build_multitalk_sample_graph(MODELS, **SHOT)
        decode = build_multitalk_decode_graph(MODELS, input_latent="speaker_00001_.latent",
                                               output_video="speaker.mp4")
        self.assertEqual(sample["6"]["inputs"]["num_frames"], sample["10"]["inputs"]["num_frames"])
        self.assertEqual(sample["6"]["inputs"]["fps"], decode["4"]["inputs"]["fps"])
        self.assertEqual(sample["14"]["inputs"]["multitalk_embeds"], ["6", 0])
        self.assertEqual(sample["6"]["inputs"]["audio_1"], ["4", 0])
        self.assertNotIn("audio_2", sample["6"]["inputs"])
        self.assertFalse(sample["6"]["inputs"]["normalize_loudness"])

    def test_base_and_module_are_both_required_but_decode_is_model_free(self):
        sample = build_multitalk_sample_graph(MODELS, **SHOT)
        self.assertEqual(sample["13"]["inputs"]["multitalk_model"], ["11", 0])
        self.assertEqual(sample["13"]["inputs"]["model"], MODELS["multitalk_base"])
        self.assertEqual(sample["11"]["inputs"]["model"], MODELS["multitalk_module"])
        classes = {n["class_type"] for n in sample.values()}
        self.assertNotIn("CLIPLoader", classes)
        self.assertNotIn("WanVideoDecode", classes)
        decode = build_multitalk_decode_graph({"wan_vae": MODELS["wan_vae"]},
            input_latent="speaker_00001_.latent", output_video="speaker.mp4")
        self.assertFalse(any("Sampler" in n["class_type"] or "ModelLoader" in n["class_type"]
                             for n in decode.values()))
        with self.assertRaises(ValueError):
            build_multitalk_sample_graph({k: v for k, v in MODELS.items() if k != "multitalk_base"}, **SHOT)

    def test_all_nodes_reach_the_output_and_graph_has_no_cycle(self):
        graph = build_multitalk_sample_graph(MODELS, **SHOT)
        self.assertEqual(json.loads(json.dumps(graph)), graph)
        visited, stack = set(), set()
        def visit(key):
            self.assertNotIn(key, stack)
            if key in visited:
                return
            stack.add(key)
            for value in graph[key]["inputs"].values():
                if isinstance(value, list):
                    self.assertIn(value[0], graph)
                    visit(value[0])
            stack.remove(key)
            visited.add(key)
        visit("15")
        self.assertEqual(visited, set(graph))

    def test_rejects_wrong_geometry_escaping_paths_and_unaccelerated_four_steps(self):
        for changes in ({"frames": 80}, {"frames": 125}, {"width": 830},
                        {"width": 1280, "height": 1280}, {"steps": 4},
                        {"blocks_to_swap": 41}, {"cfg": float("nan")},
                        {"audio_file": "../speaker.wav"}, {"reference_image": "a.png [output]"}):
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                build_multitalk_sample_graph(MODELS, **{**SHOT, **changes})


if __name__ == "__main__":
    unittest.main()
