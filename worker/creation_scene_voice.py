"""Design reusable character voices, then synthesize English dialogue locally.

Run each stage in its own process so VoiceDesign and Base never coexist on GPU.
Reference WAVs are synthetic character voices, not recordings of the source cast.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import resource
import time

from creation import atomic_json, check_mount


def _inside(root, value, *, exists=False):
    path = Path(value).resolve()
    if not path.is_relative_to(root) or path == root:
        raise ValueError('Voice artifact is outside the isolated output root')
    if exists and not path.is_file():
        raise FileNotFoundError(path)
    return path


def _identifier(value):
    if not isinstance(value, str) or not re.fullmatch(r'[a-z][a-z0-9_-]{0,47}', value):
        raise ValueError('Invalid voice or line identifier')
    return value


def _sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def _spec(path):
    data = json.loads(path.read_text())
    voices = data.get('voices', [])
    lines = data.get('lines', [])
    if not 1 <= len(voices) <= 4 or not 1 <= len(lines) <= 24:
        raise ValueError('Expected one to four voices and one to 24 dialogue lines')
    ids = [_identifier(v['id']) for v in voices]
    if len(ids) != len(set(ids)):
        raise ValueError('Duplicate voice identifier')
    for voice in voices:
        for key in ['reference_text', 'instruct']:
            if not isinstance(voice.get(key), str) or not 1 <= len(voice[key]) <= 1000:
                raise ValueError('Missing voice reference text/instructions')
    line_ids = [_identifier(line['id']) for line in lines]
    if len(line_ids) != len(set(line_ids)):
        raise ValueError('Duplicate line identifier')
    for line in lines:
        if line.get('speaker_id') not in ids:
            raise ValueError('Unknown dialogue speaker')
        if not isinstance(line.get('text'), str) or not 1 <= len(line['text']) <= 240:
            raise ValueError('Invalid dialogue text')
    return data


def run(config, spec_path, output_dir, stage, references_dir=None, device='cuda:0'):
    root = Path(config['output_root']).resolve()
    check_mount(root, config['output_share'])
    spec_path = _inside(root, spec_path, exists=True)
    output = _inside(root, output_dir)
    references = _inside(root, references_dir or output_dir)
    spec = _spec(spec_path)
    result_path = output / ('voice-references.json' if stage == 'design' else 'voice-lines.json')
    if result_path.exists():
        raise FileExistsError('Voice stage already has a completed result')
    model_path = Path(config['voice_design_model' if stage == 'design' else 'voice_base_model']).resolve()
    if not (model_path/'config.json').is_file() or not (model_path/'model.safetensors').is_file():
        raise FileNotFoundError('Qwen3-TTS local model is incomplete')
    model_manifest = model_path/'download-manifest.json'
    if not model_manifest.is_file():
        raise ValueError('Voice weights have no completed download verification manifest')
    manifest = json.loads(model_manifest.read_text())
    if not manifest or any(x.get('sha256') != x.get('verified_sha256') for x in manifest):
        raise ValueError('Voice model download verification is incomplete')
    os.environ['HF_HUB_OFFLINE'] = '1'
    os.environ['TRANSFORMERS_OFFLINE'] = '1'
    import numpy as np
    import soundfile as sf
    import torch
    from qwen_tts import Qwen3TTSModel

    torch.set_num_threads(4)
    output.mkdir(parents=True, exist_ok=True)
    started = time.time()
    if device.startswith('cuda'):
        torch.cuda.reset_peak_memory_stats()
    model = Qwen3TTSModel.from_pretrained(
        str(model_path), device_map=device,
        dtype=torch.bfloat16 if device.startswith('cuda') else torch.float32,
        attn_implementation='sdpa', local_files_only=True,
    )
    result = dict(stage=stage, model=str(model_path), model_revision=manifest[0]['revision'],
                  spec_sha256=_sha(spec_path), language='English',
                  note='Designed synthetic character voices; no source-person voice was cloned.', items=[])

    def write_audio(name, array, rate):
        wave = np.asarray(array, dtype=np.float32)
        if wave.ndim != 1 or not np.isfinite(wave).all() or not 0.15 < len(wave)/rate < 30:
            raise ValueError('Generated voice has invalid shape, samples or duration')
        path = output/name
        if path.exists():
            raise FileExistsError('Voice output already exists: ' + name)
        sf.write(str(path), wave, rate, subtype='PCM_16')
        return dict(audio_relative_path=str(path.relative_to(root)), sha256=_sha(path),
                    duration_seconds=len(wave)/rate, sample_rate=rate, frames=len(wave),
                    peak_amplitude=float(np.max(np.abs(wave))), rms=float(np.sqrt(np.mean(wave**2))))

    if stage == 'design':
        for i, voice in enumerate(spec['voices']):
            seed = int(voice.get('seed', 20261202+i))
            torch.manual_seed(seed)
            wavs, rate = model.generate_voice_design(
                text=voice['reference_text'], language='English', instruct=voice['instruct'],
                non_streaming_mode=True, max_new_tokens=600,
            )
            record = dict(id=voice['id'], text=voice['reference_text'], instruct=voice['instruct'], seed=seed,
                          **write_audio(voice['id']+'-reference.wav', wavs[0], rate))
            result['items'].append(record)
            print(json.dumps(dict(completed_voice=voice['id'], duration_seconds=record['duration_seconds'])), flush=True)
    else:
        refs = json.loads(_inside(root, references/'voice-references.json', exists=True).read_text())
        prompts = {}
        for voice in spec['voices']:
            ref = next((x for x in refs['items'] if x['id'] == voice['id']), None)
            if ref is None or ref['text'] != voice['reference_text'] or ref['instruct'] != voice['instruct']:
                raise ValueError('Reference voice does not match the requested persona')
            path = _inside(root, root/ref['audio_relative_path'], exists=True)
            if _sha(path) != ref['sha256']:
                raise ValueError('Reference voice was modified')
            prompts[voice['id']] = model.create_voice_clone_prompt(ref_audio=str(path), ref_text=ref['text'], x_vector_only_mode=False)
        for i, line in enumerate(spec['lines']):
            seed = int(line.get('seed', 20261302+i))
            torch.manual_seed(seed)
            wavs, rate = model.generate_voice_clone(
                text=line['text'], language='English', voice_clone_prompt=prompts[line['speaker_id']],
                non_streaming_mode=True, max_new_tokens=240,
            )
            record = dict(id=line['id'], speaker_id=line['speaker_id'], text=line['text'], seed=seed,
                          **write_audio(line['id']+'.wav', wavs[0], rate))
            result['items'].append(record)
            print(json.dumps(dict(completed_line=line['id'], duration_seconds=record['duration_seconds'])), flush=True)
    result['elapsed_seconds'] = round(time.time()-started, 3)
    result['process_maxrss_kib'] = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
    if device.startswith('cuda'):
        result['torch_max_allocated_bytes'] = torch.cuda.max_memory_allocated()
        result['torch_max_reserved_bytes'] = torch.cuda.max_memory_reserved()
    atomic_json(result_path, result)
    print(json.dumps(dict(result=str(result_path), elapsed_seconds=result['elapsed_seconds'])), flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--config', required=True)
    parser.add_argument('--spec', required=True)
    parser.add_argument('--output-dir', required=True)
    parser.add_argument('--references-dir')
    parser.add_argument('--stage', choices=['design','synthesize'], required=True)
    parser.add_argument('--device', default='cuda:0')
    args = parser.parse_args()
    run(json.loads(Path(args.config).read_text()), args.spec, args.output_dir, args.stage, args.references_dir, args.device)
