import argparse
import contextlib
import io
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import picture_enrichment as pictures


class PictureInferenceTests(unittest.TestCase):
    def setUp(self):
        opener = patch.object(pictures.urllib.request, "build_opener")
        self.addCleanup(opener.stop)
        self.open = opener.start().return_value.open
        self.args = (b"image", "http://127.0.0.1:1", "fixture")
        self.description = {"description": "一片绿叶。"}

    def respond(self, obj, reason="stop"):
        choice = {"message": {"content": json.dumps(obj)}, "finish_reason": reason}
        self.open.return_value.__enter__.return_value.read.return_value = json.dumps({"choices": [choice]}).encode()

    def test_manual_description_uses_only_one_field_with_confirmed_context(self):
        self.respond(self.description)
        context = {"people": [{"name": "已确认", "personID": "p", "bbox": [0, 0, .1, .1]}]}
        self.assertEqual(pictures.infer_description(*self.args, context)[0], self.description)
        self.assertEqual(self.open.call_args.kwargs["timeout"], 240)
        body = json.loads(self.open.call_args.args[0].data)
        self.assertEqual(body["chat_template_kwargs"], {"enable_thinking": False})
        self.assertNotIn("structured_outputs", body)
        self.assertNotIn("reasoning_effort", body)
        self.assertLess(body["max_tokens"], 1350)
        prompt = body["messages"][0]["content"][0]["text"]
        self.assertIn("唯一字段 description", prompt)
        self.assertIn("用户人工确认", prompt)
        self.assertIn("其他人物保持未命名", prompt)
        self.assertIn(json.dumps(context, ensure_ascii=False, sort_keys=True), prompt)
        self.assertNotIn("scene_tags", prompt)

    def test_vllm_qwen4_local_multimodal_schema_and_non_thinking_effort(self):
        self.respond(self.description)
        self.assertEqual(pictures.infer_description(*self.args, backend="vllm")[0], self.description)
        self.assertEqual(self.open.call_args.kwargs["timeout"], 600)
        req = self.open.call_args.args[0]
        self.assertEqual(req.full_url, self.args[1] + "/v1/chat/completions")
        body = json.loads(req.data)
        self.assertEqual(body["model"], self.args[2])
        self.assertEqual(body["reasoning_effort"], "none")
        self.assertNotIn("chat_template_kwargs", body)
        self.assertEqual(body["structured_outputs"], {"json": {
            "type": "object", "properties": {"description": {"type": "string"}},
            "required": ["description"], "additionalProperties": False,
        }})
        text, image = body["messages"][0]["content"]
        self.assertIn("唯一字段 description", text["text"])
        self.assertEqual(image, {"type": "image_url", "image_url": {"url": "data:image/jpeg;base64,aW1hZ2U="}})
        self.respond(dict(self.description, extra="unexpected"))
        with self.assertRaises(ValueError):
            pictures.infer_description(*self.args, backend="vllm")

    def test_vllm_refuses_external_or_ambiguous_url(self):
        for url in ["https://example.com", "http://user@127.0.0.1", "file:///tmp",
                    "http://127.0.0.1/v1", "http://127.0.0.1?proxy=example.com"]:
            with self.subTest(url=url), self.assertRaises(ValueError):
                pictures.infer_description(b"test", url, "model", backend="vllm")
        self.open.assert_not_called()

    def test_manual_description_rejects_wrong_shape_or_truncation(self):
        for obj in ([], {}, {"description": 7}, {"description": " "}, dict(self.description, objects=[])):
            self.respond(obj)
            with self.assertRaises(ValueError):
                pictures.infer_description(*self.args)
        self.respond(self.description, reason="length")
        with self.assertRaisesRegex(ValueError, "truncated"):
            pictures.infer_description(*self.args)

    def test_original_recipe_still_requires_all_enrichment_fields(self):
        self.assertEqual(pictures.RECIPE, "image-understanding-v1")
        self.assertNotEqual(pictures.RECIPE, pictures.DESCRIPTION_RECIPE)
        self.respond(self.description)
        with self.assertRaises(ValueError):
            pictures.infer(*self.args)
        full = dict(self.description, **{key: [] for key in pictures.FIELDS})
        self.respond(full)
        self.assertEqual(pictures.infer(*self.args)[0], full)
        body = json.loads(self.open.call_args.args[0].data)
        self.assertEqual(body["max_tokens"], 1350)
        self.assertEqual(body["messages"][0]["content"][0]["text"], pictures.PROMPT)


class PictureRetryTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.item = {"assetID": "a1", "versionID": "v1", "kind": "image",
                     "byteSize": 12, "modifiedAtMS": 7, "sampleDigest": "a" * 64,
                     "relativePath": "photo.heic", "sourceID": "s1"}
        self.manifest = self.root / "manifest.json"
        self.manifest.write_text(json.dumps({"libraryID": "lib", "roots": {"s1": "/unused"},
                                              "items": [self.item], "disabledFields": []}))
        self.args = argparse.Namespace(manifest=str(self.manifest), state=str(self.root / "results"),
                                       lease=str(self.root / "test-only.lock"), endpoint="http://127.0.0.1:1",
                                       model="test-model", limit=0)

    def run_batch(self):
        with contextlib.redirect_stdout(io.StringIO()):
            pictures.run(self.args)
        return json.loads((self.root / "results/progress.json").read_text())

    def test_retryable_failures_do_not_publish_terminal_partial(self):
        with patch.object(pictures, "source_path", return_value=self.root / "unused.heic"), \
             patch.object(pictures, "describe", return_value=(b"fake-image", {})), \
             patch.object(pictures, "infer", side_effect=RuntimeError("transient NAS or model failure")) as infer, \
             patch.object(pictures.time, "sleep"):
            first = self.run_batch()
            self.assertEqual((first["state"], first["failed"], first["retryable"]), ("retrying", 1, 1))
            self.assertEqual(infer.call_count, 3)
            self.assertEqual(json.loads((self.root / "results/v1.json").read_text())["attempts"], 3)

            exhausted = self.run_batch()
            self.assertEqual((exhausted["state"], exhausted["failed"], exhausted["retryable"]), ("partial", 1, 0))
            self.assertEqual(infer.call_count, 6)
            self.assertEqual(json.loads((self.root / "results/v1.json").read_text())["attempts"], 6)

            self.assertEqual(self.run_batch()["state"], "partial")
            self.assertEqual(infer.call_count, 6)

    def test_successful_checkpoint_never_repeats_inference(self):
        content = {"description": "A visible object", **{name: [] for name in pictures.FIELDS}}
        with patch.object(pictures, "source_path", return_value=self.root / "unused.heic"), \
             patch.object(pictures, "describe", return_value=(b"fake-image", {})), \
             patch.object(pictures, "infer", side_effect=[RuntimeError("temporary"), (content, {})]) as infer, \
             patch.object(pictures.time, "sleep"):
            done = self.run_batch()
            self.assertEqual((done["state"], done["complete"], done["failed"]), ("complete", 1, 0))
            self.assertEqual(infer.call_count, 2)
            self.assertEqual(self.run_batch()["complete"], 1)
            self.assertEqual(infer.call_count, 2)

    def test_user_confirmed_name_change_invalidates_description_cache(self):
        content = {"description": "A visible object", **{name: [] for name in pictures.FIELDS}}
        with patch.object(pictures, "source_path", return_value=self.root / "unused.heic"), \
             patch.object(pictures, "describe", return_value=(b"fake-image", {})), \
             patch.object(pictures, "infer", return_value=(content, {})) as infer:
            self.run_batch()
            manifest = json.loads(self.manifest.read_text())
            context = {"people": [{"personID": "p1", "name": "家人甲", "bbox": [.1, .2, .3, .4]}],
                       "place": {"displayName": "中国 · 广东", "precision": "regional_approximate_grid_0.02deg"}}
            manifest["items"][0]["context"] = context
            self.manifest.write_text(json.dumps(manifest))
            self.run_batch(); self.run_batch()
            self.assertEqual(infer.call_count, 2)
            self.assertEqual(infer.call_args.args[-1], context)
            prior = json.loads((self.root / "results/v1.json").read_text())["identity"]
            context["people"][0]["name"] = "家人乙"
            self.manifest.write_text(json.dumps(manifest))
            self.run_batch()
            changed = json.loads((self.root / "results/v1.json").read_text())["identity"]
            self.assertEqual(infer.call_count, 3)
            self.assertNotEqual(prior["prompt"], changed["prompt"])
            prompt = pictures.prompt_for(context)
            self.assertIn("用户人工确认", prompt)
            self.assertIn("其他人物保持未命名", prompt)
            self.assertIn("不得据附近城市推断", prompt)


if __name__ == "__main__":
    unittest.main()
