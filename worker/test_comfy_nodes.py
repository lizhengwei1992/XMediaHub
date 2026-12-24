import errno
import importlib.util
import json
import os
from pathlib import Path
import shutil
import sys
import tempfile
import types
import unittest
from unittest.mock import patch

import comfy_nodes as nodes

TENSOR_RUNTIME = all(importlib.util.find_spec(name) for name in ('torch', 'safetensors', 'numpy'))
VIDEO_RUNTIME = TENSOR_RUNTIME and shutil.which('ffmpeg') and shutil.which('ffprobe')
if TENSOR_RUNTIME:
    import torch
    torch.set_num_threads(2)


class ArtifactCase(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name).resolve()
        self.folders = patch.dict(sys.modules, {'folder_paths': types.SimpleNamespace(
            get_input_directory=lambda: str(self.root), get_output_directory=lambda: str(self.root))})
        self.folders.start()

    def tearDown(self):
        self.folders.stop()
        self.temp.cleanup()

    def assert_no_temporary_artifacts(self):
        self.assertFalse([p for p in self.root.iterdir() if '.tmp' in p.name])


class ArtifactSafetyTests(ArtifactCase):
    def test_artifact_names_cannot_escape_or_inject_paths(self):
        for name in ('../secret', '/tmp/secret', 'dir/file', 'bad\\file', 'bad\nfile', '.', '..', ''):
            with self.subTest(name=name), self.assertRaises(ValueError): nodes.artifact(name)
        (self.root/'escape').symlink_to(self.root.parent/'other')
        with self.assertRaises(ValueError): nodes.artifact('escape')

    def test_publish_never_replaces_existing_destination_or_symlink(self):
        temp = self.root/'temporary'; temp.write_bytes(b'new')
        existing = self.root/'existing'; existing.write_bytes(b'keep')
        with self.assertRaises(FileExistsError): nodes.publish_new(temp, existing)
        self.assertEqual(existing.read_bytes(), b'keep')
        link = self.root/'link'; link.symlink_to(existing)
        with self.assertRaises(FileExistsError): nodes.publish_new(temp, link)
        self.assertTrue(link.is_symlink()); self.assertEqual(existing.read_bytes(), b'keep')

    def test_non_linking_filesystem_uses_exclusive_copy(self):
        temp = self.root/'temporary'; temp.write_bytes(b'new bytes')
        result = self.root/'result'
        with patch.object(nodes.os, 'link', side_effect=OSError(errno.EOPNOTSUPP, 'No hard links')):
            nodes.publish_new(temp, result)
            with self.assertRaises(FileExistsError): nodes.publish_new(temp, result)
        self.assertEqual(result.read_bytes(), b'new bytes')

    def test_unpack_rejects_missing_tensors_duplicate_keys_and_nonfinite_values(self):
        for value in (['tensor', 'missing'], ['dict', [['a', ['value', 1]], ['a', ['value', 2]]]],
                      ['value', float('nan')], ['value', {}], ['list', 'bad'], ['tensor'], ['unknown', 1]):
            with self.subTest(value=value), self.assertRaises(ValueError): nodes.unpack(value, {})


@unittest.skipUnless(TENSOR_RUNTIME, 'CPU torch/safetensors/numpy runtime required')
class ConditioningTests(ArtifactCase):
    def assert_tree(self, expected, actual):
        if isinstance(expected, torch.Tensor):
            self.assertIsInstance(actual, torch.Tensor)
            self.assertEqual(expected.dtype, actual.dtype)
            self.assertEqual(expected.shape, actual.shape)
            self.assertEqual(actual.device.type, 'cpu')
            self.assertTrue(torch.equal(expected, actual))
        else:
            self.assertIs(type(expected), type(actual))
            if isinstance(expected, dict):
                self.assertEqual(list(expected), list(actual))
                for key in expected: self.assert_tree(expected[key], actual[key])
            elif isinstance(expected, (tuple, list)):
                self.assertEqual(len(expected), len(actual))
                for left, right in zip(expected, actual): self.assert_tree(left, right)
            else: self.assertEqual(expected, actual)

    def test_real_tensor_roundtrip_preserves_all_nested_metadata_and_shared_views(self):
        base = torch.arange(48, dtype=torch.float32).reshape(2, 3, 8)
        metadata = {'pooled_output': base[:, 0], 'mask': torch.tensor([[True, False]]),
                    'area': (8, 12, 1, 2), 'strength': .75, 'start_percent': 0., 'end_percent': 1.,
                    'nested': {'same_tensor': base, 'noncontiguous': base.transpose(1, 2),
                               'values': [None, True, 12, '中文', (1.2, False)]},
                    'bf16': base.to(torch.bfloat16), 'fp16': base.to(torch.float16),
                    'ids': torch.tensor([1, 2, 3], dtype=torch.int64), 'scalar': torch.tensor(2.5)}
        positive = [[base, metadata]]
        negative = [[base, {'pooled_output': base[:, 0], 'strength': 1.0}]]
        original = base.clone()
        self.assertEqual(base.untyped_storage().data_ptr(), metadata['pooled_output'].untyped_storage().data_ptr())
        nodes.XMHSaveConditioning().save(positive, negative, 'conditioning.safetensors')
        restored = nodes.XMHLoadConditioning().load('conditioning.safetensors')
        self.assert_tree(positive, restored[0]); self.assert_tree(negative, restored[1])
        self.assertTrue(torch.equal(base, original))
        self.assert_no_temporary_artifacts()
        self.assertFalse(torch.cuda.is_initialized(), 'Review must remain CPU only')
        print('CPU_CONDITIONING_ROUNDTRIP shared_views=true nested_metadata=true fp32_fp16_bf16_int64_bool=true')

    def test_unsupported_metadata_fails_instead_of_silently_dropping_it(self):
        cyclic = []; cyclic.append(cyclic)
        for value in (object(), float('nan'), {1: 'key'}, cyclic):
            with self.subTest(kind=type(value).__name__), self.assertRaises((TypeError, ValueError)):
                nodes.XMHSaveConditioning().save([[torch.zeros(1), {'unsupported': value}]], [], 'bad.safetensors')
            self.assertFalse((self.root/'bad.safetensors').exists())
            self.assert_no_temporary_artifacts()

    def test_conditioning_publish_race_does_not_overwrite_the_winner(self):
        publish = nodes.publish_new
        def race(temp, path):
            path.write_bytes(b'other writer')
            return publish(temp, path)
        with patch.object(nodes, 'publish_new', side_effect=race):
            with self.assertRaises(FileExistsError): nodes.XMHSaveConditioning().save([[torch.ones(1), {}]], [], 'race.safetensors')
        self.assertEqual((self.root/'race.safetensors').read_bytes(), b'other writer')
        self.assert_no_temporary_artifacts()


@unittest.skipUnless(VIDEO_RUNTIME, 'CPU tensor runtime and ffmpeg/ffprobe required')
class VideoTests(ArtifactCase):
    def images(self, count=6):
        images = torch.zeros(count, 64, 96, 4)
        images[..., 0] = torch.linspace(.1, .8, count).view(count, 1, 1)
        images[..., 1] = torch.linspace(0, 1, 96).view(1, 1, 96)
        images[..., 2] = .25; images[..., 3] = 1
        return images

    def test_real_video_roundtrip_is_bounded_nhwc_rgb_and_keeps_inputs(self):
        images = self.images(); before = images.clone()
        nodes.XMHSaveVideoFrames().save(images, 'video.mp4', 12.)
        loaded, = nodes.XMHLoadVideoFrames().load('video.mp4')
        self.assertEqual(tuple(loaded.shape), (6, 64, 96, 3))
        self.assertEqual(loaded.dtype, torch.float32)
        self.assertLess((loaded - images[..., :3]).abs().mean().item(), .04)
        self.assertTrue(torch.equal(images, before))
        self.assert_no_temporary_artifacts()
        original = (self.root/'video.mp4').read_bytes()
        with self.assertRaises(FileExistsError): nodes.XMHSaveVideoFrames().save(images, 'video.mp4', 12)
        self.assertEqual(original, (self.root/'video.mp4').read_bytes())
        print('CPU_VIDEO_ROUNDTRIP frames=6 dimensions=96x64 original_tensor_unchanged=true')

    def test_decoder_rejects_understated_and_overstated_frame_metadata(self):
        nodes.XMHSaveVideoFrames().save(self.images(), 'source.mp4', 12)
        for declared in ('1', '8'):
            probe = json.dumps({'streams': [{'width': 96, 'height': 64, 'nb_frames': declared}]}).encode()
            with patch.object(nodes.subprocess, 'check_output', return_value=probe), self.assertRaises(ValueError):
                nodes.XMHLoadVideoFrames().load('source.mp4')

    def test_unknown_frame_count_is_decoded_with_a_hard_upper_limit(self):
        nodes.XMHSaveVideoFrames().save(self.images(), 'source.mp4', 12)
        probe = json.dumps({'streams': [{'width': 96, 'height': 64, 'nb_frames': 'N/A'}]}).encode()
        with patch.object(nodes.subprocess, 'check_output', return_value=probe):
            loaded, = nodes.XMHLoadVideoFrames().load('source.mp4')
            self.assertEqual(loaded.shape[0], 6)
            with patch.object(nodes, 'MAX_FRAMES', 3), self.assertRaises(ValueError):
                nodes.XMHLoadVideoFrames().load('source.mp4')

    def test_invalid_video_limits_and_nonfinite_pixels_never_publish(self):
        cases = [(torch.empty((258, 64, 96, 3), device='meta'), 24),
                 (torch.empty((257, 512, 512, 3), device='meta'), 24),
                 (torch.empty((1, 65, 96, 3), device='meta'), 24),
                 (self.images(), float('nan')), (self.images(), float('inf')), (self.images(), True)]
        for frames, fps in cases:
            with self.assertRaises(ValueError): nodes.XMHSaveVideoFrames().save(frames, 'bad.mp4', fps)
        bad = self.images(); bad[3, 0, 0, 0] = float('nan')
        with self.assertRaises(ValueError): nodes.XMHSaveVideoFrames().save(bad, 'bad.mp4', 24)
        self.assertFalse((self.root/'bad.mp4').exists()); self.assert_no_temporary_artifacts()

    def test_video_publish_race_does_not_overwrite_the_winner(self):
        publish = nodes.publish_new
        def race(temp, path):
            path.write_bytes(b'other video')
            return publish(temp, path)
        with patch.object(nodes, 'publish_new', side_effect=race):
            with self.assertRaises(FileExistsError): nodes.XMHSaveVideoFrames().save(self.images(), 'race.mp4', 24)
        self.assertEqual((self.root/'race.mp4').read_bytes(), b'other video')
        self.assert_no_temporary_artifacts()

    def test_pipe_read_and_write_have_deadlines(self):
        import time
        read_fd, write_fd = os.pipe()
        try:
            with self.assertRaises(TimeoutError): nodes.read_frame(read_fd, 12, time.monotonic() + .03)
            os.set_blocking(write_fd, False)
            with self.assertRaises(TimeoutError): nodes.write_frame(write_fd, b'x' * 1024 * 1024, time.monotonic() + .03)
        finally:
            os.close(read_fd); os.close(write_fd)


if __name__ == '__main__': unittest.main()
