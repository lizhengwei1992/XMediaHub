import json
import unittest

from creation_wan_graphs import (
    build_wan_text_encode_graph, build_wan_high_noise_graph,
    build_wan_low_noise_graph, build_wan_decode_graph,
)

MODELS = {"wan_clip": "umt5.safetensors", "wan_vae": "wan_2.1_vae.safetensors",
          "wan_high_unet": "HighNoise/high-Q5_K_M.gguf",
          "wan_low_unet": "LowNoise/low-Q5_K_M.gguf"}
SHOT = dict(conditioning_file="shot-text.safetensors", reference_image="shot-start.png",
            end_image="shot-end.png", width=832, height=480, frames=49, seed=23)


def classes(graph):
    return [n["class_type"] for n in graph.values()]


class WanGraphTests(unittest.TestCase):
    def test_processes_never_load_two_experts_or_encoder_with_an_expert(self):
        text = build_wan_text_encode_graph({"wan_clip": MODELS["wan_clip"]},
            prompt="The child gently blows bubbles.", negative_prompt="flicker",
            conditioning_file="shot-text.safetensors")
        high = build_wan_high_noise_graph(
            {k: MODELS[k] for k in ("wan_high_unet", "wan_vae")}, latent_prefix="high", **SHOT)
        low = build_wan_low_noise_graph(
            {k: MODELS[k] for k in ("wan_low_unet", "wan_vae")},
            input_latent="high_00001_.latent", latent_prefix="low", **SHOT)
        decode = build_wan_decode_graph({"wan_vae": MODELS["wan_vae"]},
            input_latent="low_00001_.latent", output_video="shot.mp4")
        self.assertNotIn("UnetLoaderGGUF", classes(text))
        for graph in (high, low):
            self.assertEqual(classes(graph).count("UnetLoaderGGUF"), 1)
            self.assertNotIn("CLIPLoader", classes(graph))
            self.assertFalse(any("Decode" in c for c in classes(graph)))
        self.assertNotIn("UnetLoaderGGUF", classes(decode))
        self.assertNotIn("CLIPLoader", classes(decode))
        self.assertEqual(decode["4"]["inputs"]["fps"], 16)

    def test_expert_transition_preserves_noise_schedule_and_image_conditions(self):
        high = build_wan_high_noise_graph(MODELS, latent_prefix="high", **SHOT)
        low = build_wan_low_noise_graph(MODELS, input_latent="high_00001_.latent",
                                        latent_prefix="low", **SHOT)
        a, b = high["9"]["inputs"], low["9"]["inputs"]
        for key in ("steps", "cfg", "noise_seed", "sampler_name", "scheduler"):
            self.assertEqual(a[key], b[key])
        self.assertEqual((a["start_at_step"], a["end_at_step"], b["start_at_step"], b["end_at_step"]),
                         (0, 10, 10, 20))
        self.assertEqual((a["add_noise"], a["return_with_leftover_noise"]), ("enable", "enable"))
        self.assertEqual((b["add_noise"], b["return_with_leftover_noise"]), ("disable", "disable"))
        self.assertEqual(b["latent_image"], ["8", 0])
        self.assertEqual(low["8"]["inputs"]["latent"], "high_00001_.latent")
        for key in ("1", "2", "3", "4", "5"):
            self.assertEqual(high[key], low[key])
        self.assertEqual(high["6"]["inputs"]["unet_name"], MODELS["wan_high_unet"])
        self.assertEqual(low["6"]["inputs"]["unet_name"], MODELS["wan_low_unet"])
        self.assertNotIn("LoraLoaderModelOnly", classes(high))

    def test_optional_end_frame_and_fp8_loader(self):
        graph = build_wan_high_noise_graph({**MODELS, "wan_high_unet": "high-fp8.safetensors"},
            **{**SHOT, "end_image": None}, latent_prefix="high")
        self.assertNotIn("4", graph)
        self.assertNotIn("end_image", graph["5"]["inputs"])
        self.assertEqual(graph["6"]["class_type"], "UNETLoader")

    def test_graphs_have_no_orphan_nodes_and_are_serializable(self):
        graphs = [build_wan_high_noise_graph(MODELS, latent_prefix="high", **SHOT),
            build_wan_low_noise_graph(MODELS, input_latent="high_00001_.latent", latent_prefix="low", **SHOT),
            build_wan_text_encode_graph(MODELS, prompt="test", negative_prompt="", conditioning_file="c.safetensors"),
            build_wan_decode_graph(MODELS, input_latent="low_00001_.latent", output_video="out.mp4")]
        for graph in graphs:
            self.assertEqual(json.loads(json.dumps(graph)), graph)
            visited, stack = set(), set()
            def visit(key):
                self.assertNotIn(key, stack)
                if key in visited: return
                stack.add(key)
                for value in graph[key]["inputs"].values():
                    if isinstance(value, list):
                        self.assertIn(value[0], graph)
                        visit(value[0])
                stack.remove(key)
                visited.add(key)
            visit(next(reversed(graph)))
            self.assertEqual(visited, set(graph))

    def test_rejects_incompatible_or_excessive_geometry_and_invalid_split(self):
        for changes in ({"width": 830}, {"frames": 48}, {"frames": 261},
                        {"width": 1536, "height": 1536, "frames": 81},
                        {"steps": 10, "split_step": 10}, {"split_step": 0},
                        {"seed": True}, {"cfg": float("nan")}):
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                build_wan_high_noise_graph(MODELS, latent_prefix="high", **{**SHOT, **changes})

    def test_rejects_paths_outside_job_or_comfy_annotations(self):
        for path in ("../out.png", "/out.png", "https://example.com/out.png", "folder/out.png",
                     "out.png [output]", "out.png [input]", "foo\\bar.png"):
            with self.subTest(path=path), self.assertRaises(ValueError):
                build_wan_high_noise_graph(MODELS, latent_prefix="high", **{**SHOT, "reference_image": path})
        with self.assertRaises(ValueError):
            build_wan_low_noise_graph(MODELS, input_latent="model.safetensors", latent_prefix="low", **SHOT)
        with self.assertRaises(ValueError):
            build_wan_decode_graph(MODELS, input_latent="x.latent", output_video="x.mp4", fps=float("nan"))


if __name__ == "__main__":
    unittest.main()
