import json
import unittest

from creation_comfy_graphs import (
    build_ltx_text_encode_graph,
    build_ltx_video_graph,
    build_qwen_image_edit_graph,
)


MODELS = {
    "qwen_unet": "qwen/qwen_image_2.1_int8_convrot.safetensors",
    "qwen_clip": "qwen/qwen3vl_8b_int8_convrot.safetensors",
    "qwen_vae": "qwen/qwen_image_2.1_vae_bf16.safetensors",
    "ltx_unet": "ltx/ltx-2.3-22b-distilled-Q5_K_M.gguf",
    "ltx_clip": "ltx/gemma-3-12b-it-qat-UD-Q4_K_XL.gguf",
    "ltx_connector": "ltx/ltx-2.3-22b-distilled_embeddings_connectors.safetensors",
    "ltx_video_vae": "ltx/ltx-2.3-22b-distilled_video_vae.safetensors",
    "ltx_audio_vae": "ltx/ltx-2.3-22b-distilled_audio_vae.safetensors",
    "ltx_union_lora": "ltx/ltx-2.3-22b-ic-lora-union-control-ref0.5.safetensors",
}


def video_graph(**changes):
    args = dict(conditioning_file="conditioning.pt", reference_image="cartoon.png",
                source_video="source.mp4", output_video="animation.mp4",
                width=512, height=320, frames=49, fps=24, seed=13)
    args.update(changes)
    return build_ltx_video_graph(MODELS, **args)


def node_of(graph, class_type):
    matches = [(key, value) for key, value in graph.items() if value["class_type"] == class_type]
    if len(matches) != 1:
        raise AssertionError(f"expected exactly one {class_type}, got {len(matches)}")
    return matches[0]


def source(graph, node, input_name):
    node_id, slot = node["inputs"][input_name]
    return graph[node_id], slot


class CreationComfyGraphsTests(unittest.TestCase):
    def test_edit_encodes_real_frame_and_samples_at_its_own_size(self):
        graph = build_qwen_image_edit_graph(
            MODELS, image="original.png", prompt="Make <image1> a gentle cartoon.",
            output_prefix="reference/cartoon", seed=17)
        _, encode = node_of(graph, "TextEncodeQwenImage21")
        original, slot = source(graph, encode, "images.image_1")
        self.assertEqual(original["inputs"]["image"], "original.png")
        self.assertEqual(slot, 0)
        self.assertEqual(encode["inputs"]["resolution"], 0)
        _, sampler = node_of(graph, "KSampler")
        for name, slot in (("positive", 0), ("negative", 1), ("latent_image", 2)):
            sampled_source, sampled_slot = source(graph, sampler, name)
            self.assertIs(sampled_source, encode)
            self.assertEqual(sampled_slot, slot)
        self.assertEqual(sampler["inputs"]["seed"], 17)
        self.assertNotIn("EmptyLatentImage", {n["class_type"] for n in graph.values()})

    def test_text_stage_needs_only_encoder_and_preserves_both_conditionings(self):
        models = {k: v for k, v in MODELS.items() if k in ("ltx_clip", "ltx_connector")}
        graph = build_ltx_text_encode_graph(models, prompt="The child plays with a ball.",
                                           negative_prompt="flicker", conditioning_file="text.pt")
        self.assertEqual({n["class_type"] for n in graph.values()},
                         {"DualCLIPLoaderGGUF", "CLIPTextEncode", "XMHSaveConditioning"})
        _, output = node_of(graph, "XMHSaveConditioning")
        positive, _ = source(graph, output, "positive")
        negative, _ = source(graph, output, "negative")
        self.assertEqual(positive["inputs"]["text"], "The child plays with a ball.")
        self.assertEqual(negative["inputs"]["text"], "flicker")
        self.assertEqual(output["inputs"]["filename"], "text.pt")

    def test_video_uses_every_source_frame_edges_and_cartoon_reference(self):
        graph = video_graph()
        _, guide = node_of(graph, "LTXAddVideoICLoRAGuide")
        edges, _ = source(graph, guide, "image")
        self.assertEqual(edges["class_type"], "Canny")
        clip, _ = source(graph, edges, "image")
        self.assertEqual(clip["class_type"], "XMHLoadVideoFrames")
        self.assertEqual(clip["inputs"]["filename"], "source.mp4")
        reference, _ = source(graph, guide, "latent")
        self.assertEqual(reference["class_type"], "LTXVImgToVideoConditionOnly")
        self.assertIs(reference["inputs"]["bypass"], False)
        image, _ = source(graph, reference, "image")
        self.assertEqual(image["inputs"]["image"], "cartoon.png")
        lora, slot = source(graph, guide, "latent_downscale_factor")
        self.assertEqual(lora["class_type"], "LTXICLoRALoaderModelOnly")
        self.assertEqual(slot, 1)  # metadata-derived ref0.5 factor, not the model output
        _, guider = node_of(graph, "CFGGuider")
        self.assertIs(source(graph, guider, "positive")[0], guide)
        self.assertIs(source(graph, guider, "negative")[0], guide)

    def test_video_stage_excludes_text_models_and_crops_guide_latents_before_decode(self):
        models = {k: v for k, v in MODELS.items()
                  if k in ("ltx_unet", "ltx_video_vae", "ltx_audio_vae", "ltx_union_lora")}
        graph = build_ltx_video_graph(models, conditioning_file="text.pt", reference_image="cartoon.png",
                                      source_video="source.mp4", output_video="out.mp4",
                                      width=768, height=512, frames=73)
        self.assertFalse(any("CLIP" in node["class_type"] for node in graph.values()))
        _, conditioning = node_of(graph, "XMHLoadConditioning")
        self.assertEqual(conditioning["inputs"]["filename"], "text.pt")
        _, audio = node_of(graph, "LTXVEmptyLatentAudio")
        self.assertEqual(audio["inputs"]["frames_number"], 73)
        _, sampler = node_of(graph, "SamplerCustomAdvanced")
        self.assertEqual(source(graph, sampler, "latent_image")[0]["class_type"], "LTXVConcatAVLatent")
        _, decode = node_of(graph, "LTXVTiledVAEDecode")
        crop, slot = source(graph, decode, "latents")
        self.assertEqual(crop["class_type"], "LTXVCropGuides")
        self.assertEqual(slot, 2)
        self.assertEqual(source(graph, crop, "latent")[0]["class_type"], "LTXVSeparateAVLatent")
        self.assertEqual(decode["inputs"]["working_device"], "cpu")

    def test_graphs_are_serializable_complete_acyclic_and_local(self):
        graphs = [video_graph(), build_ltx_text_encode_graph(
            MODELS, prompt="The same scene as a cartoon.", negative_prompt="", conditioning_file="c.pt"),
            build_qwen_image_edit_graph(MODELS, image="first.png", prompt="Cartoon.", output_prefix="edit")]
        for graph in graphs:
            self.assertEqual(json.loads(json.dumps(graph)), graph)
            visiting, visited = set(), set()

            def visit(key):
                self.assertNotIn(key, visiting, "graph contains a dependency cycle")
                if key in visited:
                    return
                visiting.add(key)
                for value in graph[key]["inputs"].values():
                    if isinstance(value, list):
                        self.assertEqual(len(value), 2)
                        self.assertIn(value[0], graph, "unresolved node connection")
                        self.assertIsInstance(value[1], int)
                        self.assertGreaterEqual(value[1], 0)
                        visit(value[0])
                visiting.remove(key)
                visited.add(key)

            # Each graph has a single output; everything must feed that output.
            visit(next(reversed(graph)))
            self.assertEqual(visited, set(graph), "orphan model/node would load for no purpose")
            for node in graph.values():
                self.assertNotIn("API", node["class_type"])
                self.assertNotIn("Cloud", node["class_type"])
                self.assertNotIn("http", json.dumps(node))

    def test_rejects_incompatible_control_geometry(self):
        for changes in ({"frames": 48}, {"frames": True}, {"width": 520}, {"height": 288},
                        {"fps": 0}, {"fps": float("nan")}, {"canny_low": 0.5, "canny_high": 0.4}):
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                video_graph(**changes)

    def test_rejects_escaping_media_and_model_paths(self):
        for path in ("../original.mp4", "/original.mp4", "a/../original.mp4", "a\\file.mp4",
                     "https://example.com/file.mp4", "./file.mp4", "foo//file.mp4", "%date%.mp4"):
            with self.subTest(path=path), self.assertRaises(ValueError):
                video_graph(source_video=path)
        models = {**MODELS, "ltx_clip": "/private/model.gguf"}
        with self.assertRaises(ValueError):
            build_ltx_text_encode_graph(models, prompt="test", negative_prompt="", conditioning_file="c.pt")


if __name__ == "__main__":
    unittest.main()
