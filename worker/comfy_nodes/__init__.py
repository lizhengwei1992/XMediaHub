"""Local Comfy nodes for bounded NAS artifacts and process-separated models.

No pickle, network calls, or model downloads. The owning worker sets Comfy's
input/output directories to an isolated job directory. Conditioning roundtrips
preserve values and nested metadata types, not tensor storage aliasing/gradients.
"""
import errno
import json
import math
import os
from pathlib import Path
import select
import shutil
import subprocess
import tempfile
import time
import uuid

MAX_FRAMES = 257
MAX_PIXELS = 64_000_000
MAX_METADATA_BYTES = 16 * 1024 * 1024
IO_TIMEOUT = 180


def artifact(name, output=False):
    import folder_paths
    if not isinstance(name, str) or not name or Path(name).name != name or name in ('.', '..') or any(c in name for c in '\\\0\n\r'):
        raise ValueError('Expected a plain artifact filename')
    root = Path(folder_paths.get_output_directory() if output else folder_paths.get_input_directory()).resolve()
    path = root / name
    if not path.resolve().is_relative_to(root):
        raise ValueError('Artifact escapes job directory')
    return path


def pack(value, tensors, depth=0, active=None):
    import torch
    if depth > 64:
        raise ValueError('Conditioning structure exceeds its limits')
    if isinstance(value, torch.Tensor):
        if len(tensors) >= 4096:
            raise ValueError('Too many conditioning tensors')
        if value.layout != torch.strided or value.is_quantized:
            raise TypeError('Only dense, non-quantized conditioning tensors are supported')
        key = 'tensor_' + str(len(tensors))
        # cpu()/contiguous() alone may preserve shared storage. safetensors must
        # receive an independent allocation for repeated tensors and their views.
        tensors[key] = value.detach().cpu().contiguous().clone()
        return ['tensor', key]
    if isinstance(value, (dict, list, tuple)):
        active = set() if active is None else active
        identity = id(value)
        if identity in active:
            raise ValueError('Cyclic conditioning metadata cannot be serialized')
        active.add(identity)
        try:
            if isinstance(value, dict):
                if any(not isinstance(k, str) for k in value):
                    raise ValueError('Conditioning metadata keys must be strings')
                return ['dict', [[k, pack(v, tensors, depth + 1, active)] for k, v in value.items()]]
            return ['tuple' if isinstance(value, tuple) else 'list', [pack(v, tensors, depth + 1, active) for v in value]]
        finally:
            active.remove(identity)
    if value is None or isinstance(value, (str, bool, int)) or isinstance(value, float) and math.isfinite(value):
        return ['value', value]
    raise TypeError('Unsupported conditioning metadata type: ' + type(value).__name__)


def unpack(value, tensors, depth=0, used=None):
    if depth > 64 or not isinstance(value, list) or len(value) != 2:
        raise ValueError('Invalid conditioning structure')
    tag, data = value
    if tag == 'tensor':
        if not isinstance(data, str) or data not in tensors:
            raise ValueError('Missing conditioning tensor')
        if used is not None: used.add(data)
        return tensors[data]
    if tag == 'dict':
        if not isinstance(data, list): raise ValueError('Invalid conditioning dictionary')
        result = {}
        for pair in data:
            if not isinstance(pair, list) or len(pair) != 2 or not isinstance(pair[0], str) or pair[0] in result:
                raise ValueError('Invalid or duplicate conditioning metadata key')
            result[pair[0]] = unpack(pair[1], tensors, depth + 1, used)
        return result
    if tag in ('list', 'tuple'):
        if not isinstance(data, list): raise ValueError('Invalid conditioning sequence')
        result = [unpack(v, tensors, depth + 1, used) for v in data]
        return tuple(result) if tag == 'tuple' else result
    if tag == 'value' and (data is None or isinstance(data, (str, bool, int)) or isinstance(data, float) and math.isfinite(data)):
        return data
    raise ValueError('Unknown or invalid conditioning metadata type')


def publish_new(temp, path):
    """Publish without replacing a file created concurrently, including symlinks.

    Hard-link publication is atomic. Some SMB servers do not support links; an
    exclusive-create streaming copy is the fallback. The worker only advertises
    success after the complete file is written. Never use replace()/rename().
    """
    try:
        os.link(temp, path, follow_symlinks=False)
        return
    except OSError as error:
        if error.errno not in (errno.EPERM, errno.EOPNOTSUPP, errno.EXDEV, errno.ENOSYS):
            raise
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    identity = os.fstat(fd)
    try:
        with os.fdopen(fd, 'wb') as target, temp.open('rb') as source:
            shutil.copyfileobj(source, target, length=1024 * 1024)
            target.flush()
            os.fsync(target.fileno())
    except BaseException:
        try:
            current = path.lstat()
            if (current.st_dev, current.st_ino) == (identity.st_dev, identity.st_ino):
                path.unlink()
        except FileNotFoundError:
            pass
        raise


def remaining(deadline):
    value = deadline - time.monotonic()
    if value <= 0: raise TimeoutError('Video processing exceeded its deadline')
    return value


def read_frame(fd, length, deadline):
    result = bytearray()
    while len(result) < length:
        readable, _, _ = select.select([fd], [], [], remaining(deadline))
        if not readable: raise TimeoutError('Video decoding stalled')
        part = os.read(fd, min(65536, length - len(result)))
        if not part: break
        result.extend(part)
    return result


def write_frame(fd, data, deadline):
    view = memoryview(data)
    offset = 0
    while offset < len(view):
        _, writable, _ = select.select([], [fd], [], remaining(deadline))
        if not writable: raise TimeoutError('Video encoding stalled')
        try:
            count = os.write(fd, view[offset:offset + 65536])
        except BlockingIOError:
            continue
        if count <= 0: raise BrokenPipeError('Video encoder closed its input')
        offset += count


def stop_child(process):
    if process.poll() is None: process.kill()
    process.wait(timeout=10)


class XMHSaveConditioning:
    @classmethod
    def INPUT_TYPES(cls):
        return {'required': {'positive': ('CONDITIONING',), 'negative': ('CONDITIONING',), 'filename': ('STRING', {'default': 'conditioning.safetensors'})}}
    RETURN_TYPES = ()
    FUNCTION = 'save'
    OUTPUT_NODE = True
    CATEGORY = 'XmediaHub/local'

    def save(self, positive, negative, filename):
        from safetensors.torch import save_file
        path = artifact(filename, output=True)
        if path.exists() or path.is_symlink(): raise FileExistsError('Conditioning already exists')
        tensors = {}
        structure = pack({'positive': positive, 'negative': negative}, tensors)
        metadata = json.dumps(structure, separators=(',', ':'), allow_nan=False)
        if len(metadata.encode()) > MAX_METADATA_BYTES:
            raise ValueError('Conditioning metadata exceeds its size limit')
        temp = path.with_name(path.name + '.' + uuid.uuid4().hex + '.tmp')
        try:
            save_file(tensors, str(temp), metadata={'xmediahub_conditioning_v1': metadata})
            publish_new(temp, path)
        finally:
            temp.unlink(missing_ok=True)
        return {'ui': {'files': [{'filename': path.name, 'subfolder': '', 'type': 'output'}]}}


class XMHLoadConditioning:
    @classmethod
    def INPUT_TYPES(cls):
        return {'required': {'filename': ('STRING', {'default': 'conditioning.safetensors'})}}
    RETURN_TYPES = ('CONDITIONING', 'CONDITIONING')
    RETURN_NAMES = ('positive', 'negative')
    FUNCTION = 'load'
    CATEGORY = 'XmediaHub/local'

    def load(self, filename):
        from safetensors import safe_open
        path = artifact(filename)
        with safe_open(str(path), framework='pt', device='cpu') as f:
            metadata = (f.metadata() or {}).get('xmediahub_conditioning_v1')
            if not isinstance(metadata, str) or len(metadata.encode()) > MAX_METADATA_BYTES:
                raise ValueError('Missing or oversized conditioning metadata')
            structure = json.loads(metadata)
            if len(f.keys()) > 4096: raise ValueError('Too many conditioning tensors')
            tensors = {key: f.get_tensor(key) for key in f.keys()}
        used = set()
        result = unpack(structure, tensors, used=used)
        if not isinstance(result, dict) or set(result) != {'positive', 'negative'} or used != set(tensors):
            raise ValueError('Conditioning metadata does not describe all saved tensors')
        return result['positive'], result['negative']


class XMHLoadVideoFrames:
    @classmethod
    def INPUT_TYPES(cls):
        return {'required': {'filename': ('STRING', {'default': 'source-control.mp4'})}}
    RETURN_TYPES = ('IMAGE',)
    FUNCTION = 'load'
    CATEGORY = 'XmediaHub/local'

    def load(self, filename):
        import numpy as np
        import torch
        path = artifact(filename)
        probe = json.loads(subprocess.check_output(['ffprobe', '-v', 'error', '-select_streams', 'v:0', '-show_entries', 'stream=width,height,nb_frames', '-of', 'json', str(path)], timeout=30))['streams'][0]
        w, h = int(probe['width']), int(probe['height'])
        if min(w, h) < 64 or max(w, h) > 1536:
            raise ValueError('Video exceeds bounded workflow dimensions')
        limit = min(MAX_FRAMES, MAX_PIXELS // (w*h))
        reported = probe.get('nb_frames')
        expected = None if reported in (None, 'N/A') else int(reported)
        if expected is not None and not 1 <= expected <= limit:
            raise ValueError('Video exceeds bounded workflow frame count')
        # Decode one extra frame to detect underestimated metadata, rather than
        # silently truncating the original clip to ffprobe's declared count.
        cap = (expected if expected is not None else limit) + 1
        command = ['ffmpeg', '-nostdin', '-v', 'error', '-xerror', '-i', str(path), '-map', '0:v:0',
                   '-vsync', '0', '-frames:v', str(cap), '-f', 'rawvideo', '-pix_fmt', 'rgb24', '-']
        frames = []
        deadline = time.monotonic() + IO_TIMEOUT
        with tempfile.TemporaryFile() as errors:
            process = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=errors)
            try:
                while True:
                    raw = read_frame(process.stdout.fileno(), w*h*3, deadline)
                    if not raw: break
                    if len(raw) != w*h*3: raise ValueError('Incomplete source frame decode')
                    if len(frames) >= (expected if expected is not None else limit):
                        raise ValueError('Decoded video exceeds its bounded or declared frame count')
                    array = np.frombuffer(raw, dtype=np.uint8).reshape(h, w, 3).copy()
                    frames.append(torch.from_numpy(array))
                if process.wait(timeout=remaining(deadline)):
                    raise RuntimeError('Source video decoder failed')
            finally:
                process.stdout.close()
                stop_child(process)
        if not frames or expected is not None and len(frames) != expected:
            raise ValueError('Incomplete source frame decode')
        images = torch.stack(frames)
        del frames
        return (images.float().div_(255),)


class XMHSaveVideoFrames:
    @classmethod
    def INPUT_TYPES(cls):
        return {'required': {'images': ('IMAGE',), 'filename': ('STRING', {'default': 'animated.mp4'}), 'fps': ('FLOAT', {'default': 24.0, 'min': 1.0, 'max': 60.0})}}
    RETURN_TYPES = ()
    FUNCTION = 'save'
    OUTPUT_NODE = True
    CATEGORY = 'XmediaHub/local'

    def save(self, images, filename, fps):
        import torch
        path = artifact(filename, output=True)
        if path.exists() or path.is_symlink(): raise FileExistsError('Video already exists')
        if not isinstance(images, torch.Tensor) or images.ndim != 4 or not images.is_floating_point():
            raise ValueError('Expected floating-point NHWC video frames')
        count, h, w, channels = images.shape
        if not 1 <= count <= MAX_FRAMES or min(w, h) < 64 or max(w, h) > 1536 or channels not in (3, 4) or w*h*count > MAX_PIXELS or isinstance(fps, bool) or not isinstance(fps, (float, int)) or not math.isfinite(fps) or not 1 <= fps <= 60:
            raise ValueError('Invalid generated video dimensions')
        if w % 2 or h % 2: raise ValueError('Video dimensions must be even')
        temp = path.with_name(path.stem + '.' + uuid.uuid4().hex + '.tmp.mp4')
        command = ['ffmpeg', '-nostdin', '-v', 'error', '-n', '-f', 'rawvideo', '-pix_fmt', 'rgb24',
                   '-s', f'{w}x{h}', '-r', str(fps), '-i', '-', '-an', '-c:v', 'libx264',
                   '-preset', 'medium', '-crf', '18', '-pix_fmt', 'yuv420p', '-movflags', '+faststart', str(temp)]
        deadline = time.monotonic() + IO_TIMEOUT
        try:
            with tempfile.TemporaryFile() as errors:
                process = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=errors)
                os.set_blocking(process.stdin.fileno(), False)
                try:
                    for image in images:
                        frame = image[..., :3].detach().to('cpu')
                        if not torch.isfinite(frame).all(): raise ValueError('Generated frame contains non-finite pixels')
                        raw = frame.clamp(0, 1).mul(255).round().to(dtype=torch.uint8).numpy().tobytes()
                        write_frame(process.stdin.fileno(), raw, deadline)
                    process.stdin.close()
                    if process.wait(timeout=remaining(deadline)):
                        raise RuntimeError('Generated video encoder failed')
                finally:
                    process.stdin.close()
                    stop_child(process)
            publish_new(temp, path)
        finally:
            temp.unlink(missing_ok=True)
        return {'ui': {'videos': [{'filename': path.name, 'subfolder': '', 'type': 'output'}]}}


NODE_CLASS_MAPPINGS = {c.__name__: c for c in (XMHSaveConditioning, XMHLoadConditioning, XMHLoadVideoFrames, XMHSaveVideoFrames)}
NODE_DISPLAY_NAME_MAPPINGS = {name: name.replace('XMH', 'XmediaHub ') for name in NODE_CLASS_MAPPINGS}
