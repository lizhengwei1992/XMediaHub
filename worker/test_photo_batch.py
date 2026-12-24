import contextlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch
import uuid

import photo_batch as batch


class PhotoBatchTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.config = self.root / "config.json"
        self.lease = self.root / "run.lock"
        self.lease.touch()
        self.source = self.root / "photo share"
        self.cfg = dict(libraryID="library", stateRoot=str(self.root / "jobs"), lease=str(self.lease),
                        holdPath=str(self.root / "hold-bulk"), pausePath=str(self.root / "pause"),
                        endpoint="http://127.0.0.1:8081", model="local-test",
                        roots={"phone": str(self.source)}, mounts={"phone": "//verified/Photos Shared"})
        self.config.write_text(json.dumps(self.cfg))
        self.lookup = dict(libraryID="library", jobID=str(uuid.uuid4()))
        self.folder = Path(self.cfg["stateRoot"]) / self.lookup["jobID"]
        self.check = dict(self.lookup, items=[{"sourceID": "phone"}])
        self.item = dict(assetID="asset", versionID="version", sourceID="phone", relativePath="folder/image.heic",
                         kind="image", byteSize=100, modifiedAtMS=123, sampleDigest="a" * 64)
        self.req = dict(self.lookup, items=[self.item])
        self.mount = "//verified/Photos\\040Shared " + str(self.source).replace(" ", "\\040") + " cifs ro,x 0 0"
        self.mounts = self.mock(Path, "read_text", return_value=self.mount)
        self.mock(batch.shutil, "which", return_value="tmux")
        self.launch = self.mock(batch.subprocess, "run")
        self.model = self.mock(batch.urllib.request, "build_opener")
        self.model.return_value.open.return_value.__enter__.return_value.read.return_value = (
            b'{"data":[{"id":"local-test"}]}')

    def mock(self, obj, name, **kwargs):
        mocker = patch.object(obj, name, **kwargs)
        self.addCleanup(mocker.stop)
        return mocker.start()

    def call(self, action, req=None):
        if req is None:
            req = {"check": self.check, "start": self.req}.get(action, self.lookup)
        return batch.dispatch(self.cfg, req, action, self.config)

    def mock_photos(self):
        source = self.mock(batch.pictures, "source_path", return_value=self.source / self.item["relativePath"])
        self.mock(batch.pictures, "describe", return_value=(b"test", {}))
        infer = self.mock(batch.pictures, "infer_description", return_value=({"description": "一片绿叶。"}, {}))
        return source, infer

    def add_second(self):
        self.req["items"].append(dict(self.item, versionID="second", assetID="next"))

    def test_check_only_sends_scope_and_never_opens_original(self):
        with patch.object(batch.pictures, "source_path") as source:
            result = self.call("check")
        source.assert_not_called()
        self.launch.assert_not_called()
        self.assertEqual(result["state"], "ready")
        self.assertEqual(result["recipeVersion"], "photo-description-v3")
        self.assertFalse(self.folder.exists())
        with self.assertRaises(batch.RequestError):
            self.call("check", self.req)
        self.assertEqual(self.model.return_value.open.call_args.args[0], self.cfg["endpoint"] + "/v1/models")
        proxy, redirect = self.model.call_args.args
        self.assertEqual(proxy.proxies, {})
        self.assertIsNone(redirect.redirect_request())

    def test_all_independent_block_reasons_and_no_old_share_access(self):
        Path(self.cfg["holdPath"]).touch()
        Path(self.cfg["pausePath"]).touch()
        self.mounts.return_value = self.mount.replace("//verified", "//stale")
        self.model.return_value.open.side_effect = TimeoutError("secret")
        with batch.locked(self.lease), patch.object(batch.pictures, "source_path") as source:
            result = self.call("check")
            self.assertEqual(result["state"], "blocked")
            self.assertEqual(len(result["issues"]), 5)
            self.assertIn("挂载地址", "".join(result["issues"]))
            self.assertNotIn("secret", str(result))
            self.assertEqual(self.call("start"), result)
            self.assertFalse(self.folder.exists())
            source.assert_not_called()
            self.launch.assert_not_called()

    def test_vllm_check_start_and_checkpoint_use_distinct_recipe(self):
        self.cfg.update(backend="vllm", model="qwen4-local", endpoint="http://127.0.0.1:8085")
        self.assertEqual(self.call("check")["state"], "blocked")
        self.model.return_value.open.return_value.__enter__.return_value.read.return_value = (
            b'{"data":[{"id":"qwen4-local"}]}')
        source, infer = self.mock_photos()
        for action in ("check", "start"):
            result = self.call(action)
            self.assertEqual(result["recipeVersion"], "photo-description-v3-vllm")
            self.assertEqual(result["model"], "qwen4-local")
        self.assertEqual(self.model.return_value.open.call_args.args[0], self.cfg["endpoint"] + "/v1/models")
        source.assert_not_called()
        batch.process(self.cfg, self.folder)
        infer.assert_called_once_with(b"test", self.cfg["endpoint"], "qwen4-local", None, backend="vllm")
        self.assertEqual(source.call_count, 2)
        result = self.call("status")
        self.assertEqual(result["recipeVersion"], "photo-description-v3-vllm")
        self.assertEqual(result["state"], "complete")

    def test_backend_cannot_be_selected_by_request_or_changed_mid_batch(self):
        source, infer = self.mock_photos()
        with self.assertRaises(batch.RequestError):
            self.call("start", dict(self.req, backend="vllm"))
        self.cfg["backend"] = "unknown"
        with self.assertRaises(batch.RequestError):
            self.call("check")
        self.cfg["backend"] = "llama.cpp"
        self.assertEqual(self.call("start")["recipeVersion"], batch.pictures.DESCRIPTION_RECIPE)
        self.cfg["backend"] = "vllm"
        batch.process(self.cfg, self.folder)
        self.assertEqual(self.call("status")["state"], "blocked")
        source.assert_not_called()
        infer.assert_not_called()

    def test_wrong_filesystem_writable_and_missing_sources_are_blocked(self):
        for line in ("", self.mount.replace("cifs", "autofs"), self.mount.replace(" ro,", " rw,"),
                     self.mount.replace("cifs", "ext4"), self.mount + "\n" + self.mount):
            self.mounts.return_value = line
            self.assertEqual(self.call("check")["state"], "blocked")
        self.cfg["mounts"]["phone"] = "//192.0.2.1/Photos Shared"
        self.mounts.return_value = self.mount.replace("verified", "192.0.2.1").replace("ro,x", "ro,addr=192.0.2.2")
        self.assertEqual(self.call("check")["state"], "blocked")

    def test_model_allowlist_and_existing_lease(self):
        self.lease.unlink()
        self.assertEqual(self.call("check")["state"], "blocked")
        self.assertFalse(self.lease.exists())
        self.lease.touch()
        self.model.reset_mock()
        for url in ("https://example.com", "http://127.0.0.1@localhost", "file:///tmp", "http://127.0.0.1/api"):
            self.cfg["endpoint"] = url
            self.assertEqual(self.call("check")["state"], "blocked")
        self.model.assert_not_called()

    def test_rejects_invalid_manifests_and_injected_controls(self):
        bad = [dict(self.req, jobID="../job"), dict(self.req, libraryID="other"), dict(self.req, items=[]),
               dict(self.req, items=[self.item] * 21), dict(self.req, items=[self.item] * 2),
               dict(self.req, lease="/tmp/other.lock")]
        for change in ({"sourceID": "unknown"}, {"kind": "video"}, {"relativePath": "../x"},
                       {"relativePath": "/root/x"}, {"sampleDigest": "x"}, {"image": "data:"}):
            bad.append(dict(self.req, items=[dict(self.item, **change)]))
        for req in bad:
            with self.assertRaises(batch.RequestError):
                self.call("start", req)
        self.assertFalse(self.folder.exists())
        self.launch.assert_not_called()
        with self.assertRaises(batch.RequestError):
            batch.load_json(io.BytesIO(b" " * 262145))

    def test_only_bounded_text_and_normalized_manual_face_context_reach_model(self):
        person = dict(personID="p", name="已确认", bbox=[.1, .2, .3, .4])
        place = dict(displayName="区域名", precision="approximate")
        for context in ({"people": [person]}, {"place": place}, {}):
            batch.validate_context(context)
        for context in ({"people": [dict(person, image="bytes")]}, {"place": dict(place, gps="secret")},
                        {"people": [dict(person, bbox=[.8, .8, .3, .3])]}):
            with self.assertRaises(batch.RequestError):
                batch.validate_context(context)
        self.item["context"] = {"people": [person], "place": place}
        _, infer = self.mock_photos()
        self.call("start")
        batch.process(self.cfg, self.folder)
        self.assertEqual(infer.call_args.args[-1], self.item["context"])
        self.assertNotIn("bbox", str(self.call("status")))

    def test_cannot_resume_with_different_recipe(self):
        source, infer = self.mock_photos()
        old = dict(self.call("start"), recipeVersion=batch.pictures.RECIPE)
        batch.pictures.write(self.folder / "status.json", old)
        batch.process(self.cfg, self.folder)
        self.assertEqual(self.call("status")["state"], "blocked")
        source.assert_not_called()
        infer.assert_not_called()

    def test_oversized_or_placeholder_descriptions_do_not_become_evidence(self):
        _, infer = self.mock_photos()
        for description in ("", "尚未运行该提取器", "尚未生成内容摘要", "图" * 683, "a\x00b"):
            infer.return_value = (dict(description=description), {})
            self.assertIn("error", batch.describe(self.cfg, self.item))

    def test_batch_blocked_midway_preserves_completed_items(self):
        self.add_second()
        _, infer = self.mock_photos()
        self.call("start")
        self.assertEqual(self.call("check")["state"], "blocked")

        def hold(*args, **kwargs):
            Path(self.cfg["holdPath"]).touch()
            return {"description": "完成第一张"}, {}

        infer.side_effect = hold
        batch.process(self.cfg, self.folder)
        result = self.call("status")
        self.assertEqual(result["state"], "blocked")
        self.assertEqual(len(result["results"]), 1)
        self.assertEqual(result["results"][0]["description"], "完成第一张")
        infer.assert_called_once()

    def test_tmux_start_idempotent_and_checkpointed(self):
        source, infer = self.mock_photos()
        self.add_second()
        self.assertEqual(self.call("start")["state"], "running")
        self.call("start")
        self.launch.assert_called_once()
        argv = self.launch.call_args.args[0]
        self.assertEqual(argv[:2], ["tmux", "new-session"])
        self.assertNotIn(self.item["relativePath"], str(argv))
        other = dict(self.req, jobID=str(uuid.uuid4()))
        self.assertEqual(self.call("start", other)["state"], "blocked")

        def check_checkpoint(*args, **kwargs):
            with self.assertRaises(BlockingIOError):
                with batch.locked(self.lease):
                    pass
            self.assertEqual(len(self.call("status")["results"]), infer.call_count - 1)
            return {"description": "一片绿叶。"}, {}

        infer.side_effect = check_checkpoint
        batch.process(self.cfg, self.folder)
        done = self.call("status")
        self.assertEqual(done["state"], "complete")
        self.assertEqual(len(done["results"]), 2)
        self.assertEqual(done["results"][0], dict(assetID="asset", versionID="version", description="一片绿叶。"))
        self.assertEqual(source.call_count, 4)
        self.assertEqual(self.call("start"), done)
        batch.process(self.cfg, self.folder)
        self.assertEqual(infer.call_count, 2)

    def test_stop_finishes_only_in_flight_item_even_if_model_delayed(self):
        self.add_second()
        _, infer = self.mock_photos()
        self.call("start")

        def stop(*args, **kwargs):
            self.call("stop")
            return {"description": "已完成"}, {}

        infer.side_effect = stop
        batch.process(self.cfg, self.folder)
        result = self.call("status")
        self.assertEqual(result["state"], "stopped")
        self.assertEqual(len(result["results"]), 1)
        infer.assert_called_once()

    def test_changed_source_does_not_publish_and_continues_next(self):
        source, _ = self.mock_photos()
        self.add_second()
        source.side_effect = ["image", ValueError("do not leak"), "other", "other"]
        self.call("start")
        batch.process(self.cfg, self.folder)
        first, second = self.call("status")["results"]
        self.assertIn("error", first)
        self.assertNotIn("description", first)
        self.assertNotIn("do not leak", str(first))
        self.assertIn("description", second)

    def test_hold_or_mount_change_after_check_or_start(self):
        source, infer = self.mock_photos()
        self.assertEqual(self.call("check")["state"], "ready")
        hold = Path(self.cfg["holdPath"])
        hold.touch()
        self.assertEqual(self.call("start")["state"], "blocked")
        hold.unlink()
        self.call("start")
        self.mounts.return_value = self.mount.replace("//verified", "//old")
        batch.process(self.cfg, self.folder)
        self.assertEqual(self.call("status")["state"], "blocked")
        source.assert_not_called()
        infer.assert_not_called()

    def test_orphaned_status_does_not_kill_active_job(self):
        self.call("start")
        old = time.time() - 60
        os.utime(self.folder / "status.json", (old, old))
        with batch.locked(self.folder / "worker.lock"):
            self.assertEqual(self.call("status")["state"], "running")
        self.assertEqual(self.call("check")["state"], "ready")
        self.assertEqual(batch.read_json(self.folder / "status.json")["state"], "running")
        self.assertEqual(self.call("status")["state"], "failed")
        self.assertEqual(self.call("start")["state"], "failed")
        self.launch.assert_called_once()

    def test_stop_cannot_touch_job_in_a_different_library(self):
        self.call("start")
        self.cfg["libraryID"] = "other"
        with self.assertRaises(batch.RequestError):
            self.call("stop", dict(self.lookup, libraryID="other"))
        self.assertFalse((self.folder / "stop").exists())

    def test_launch_error_is_terminal_and_does_not_include_command(self):
        self.launch.side_effect = subprocess.CalledProcessError(1, ["private"])
        result = self.call("start")
        self.assertEqual(result["state"], "failed")
        self.assertNotIn("private", str(result))
        self.assertEqual(self.call("status"), result)

    def test_configured_power_uses_scoped_keep_awake(self):
        self.cfg["powerPath"] = str(Path(batch.__file__).parent)
        self.assertTrue(batch.awake(self.cfg).enabled)

    def test_cli_always_emits_one_safe_json_object(self):
        raw = json.dumps(dict(self.req, jobID="bad", private="never-echo")).encode()
        out = io.StringIO()
        with patch.object(sys, "argv", ["photo_batch.py", "--config", str(self.config), "start"]), \
             patch.object(sys, "stdin", io.TextIOWrapper(io.BytesIO(raw))), contextlib.redirect_stdout(out), \
             patch.object(os, "umask"):
            batch.main()
        result = json.loads(out.getvalue())
        self.assertEqual(result["state"], "blocked")
        self.assertNotIn("never-echo", out.getvalue())


if __name__ == "__main__":
    unittest.main()
