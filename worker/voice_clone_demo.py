"""Clone explicitly approved source voices with a local Qwen3-TTS Base model.

This is reference-conditioned inference, not fine tuning. This subprocess does
not own GPU scheduling: its caller must hold the deployment's shared GPU lease.
Media inputs and outputs are confined to a caller-provided NAS artifact root.
"""
import argparse
import hashlib
import importlib.metadata
import json
import os
from pathlib import Path
import re
import subprocess
import time


def sha(path):
    digest = hashlib.sha256()
    with Path(path).open('rb') as handle:
        for block in iter(lambda: handle.read(8 * 1024 * 1024), b''):
            digest.update(block)
    return digest.hexdigest()


def inside(root, value, exists=False):
    raw = Path(value)
    if '..' in raw.parts:
        raise ValueError('Path traversal refused')
    path = (raw if raw.is_absolute() else root / raw).resolve()
    if not path.is_relative_to(root) or path == root:
        raise ValueError('Artifact escapes the authorized media root')
    if exists and not path.is_file():
        raise ValueError('Missing artifact')
    return path


def validate_spec(spec, media_root):
    if spec.get('schema') != 'xmediahub.voice-clone-demo.v1':
        raise ValueError('Unknown clone spec')
    voices = spec.get('voices', [])
    if not 1 <= len(voices) <= 3:
        raise ValueError('Expected one to three explicitly approved people')
    seen_people, seen_ids, seen_samples = set(), set(), {}
    for voice in voices:
        identifier = voice.get('id', '')
        person = voice.get('personID', '')
        if not re.fullmatch(r'[a-z][a-z0-9_-]{0,39}', identifier) or identifier in seen_ids:
            raise ValueError('Invalid or duplicate voice ID')
        if not person or person in seen_people or not voice.get('personName'):
            raise ValueError('Missing or duplicate person')
        if voice.get('mode') not in ('icl', 'x-vector-only'):
            raise ValueError('Explicit clone mode is required')
        seen_people.add(person); seen_ids.add(identifier)
        references = voice.get('references', [])
        if not 1 <= len(references) <= 5:
            raise ValueError('Expected one to five selected references')
        for ref in references:
            if ref.get('personID') != person or ref.get('identityStatus') != 'human-confirmed':
                raise ValueError('Clone reference must have matching human-confirmed identity')
            if ref.get('screeningStatus') != 'approved' or not ref.get('screeningEvidence'):
                raise ValueError('Clone reference lacks explicit screening approval')
            if voice['mode'] == 'icl' and (not isinstance(ref.get('text'), str) or not ref['text'].strip()):
                raise ValueError('Accurate reference transcript is required')
            sample = ref.get('sampleID')
            if not sample or sample in seen_samples:
                raise ValueError('Duplicate or missing reference sample')
            seen_samples[sample] = person
            start, end = ref.get('startMs'), ref.get('endMs')
            if not isinstance(start, int) or not isinstance(end, int) or not 0 <= start < end:
                raise ValueError('Invalid source interval')
            if not ref.get('sourceID') or not re.fullmatch(r'[0-9a-f]{64}', ref.get('sha256', '')):
                raise ValueError('Reference needs source provenance and SHA256')
            path = inside(media_root, ref['audioPath'], exists=True)
            if sha(path) != ref['sha256']:
                raise ValueError('Approved reference audio changed')
        lines = voice.get('lines', [])
        if not 1 <= len(lines) <= 4:
            raise ValueError('Expected one to four short test lines')
        if len({line.get('id') for line in lines}) != len(lines):
            raise ValueError('Duplicate line ID')
        for line in lines:
            if (not re.fullmatch(r'[a-z][a-z0-9_-]{0,39}', line.get('id', ''))
                    or line.get('language') not in ('Chinese', 'English')
                    or not isinstance(line.get('text'), str) or not 1 <= len(line['text']) <= 200):
                raise ValueError('Invalid test line')
    return spec


def verify_model(model_path):
    manifest_path = model_path / 'download-manifest.json'
    manifest = json.loads(manifest_path.read_text())
    if not manifest or not (model_path / 'model.safetensors').is_file():
        raise ValueError('Incomplete local model')
    for entry in manifest:
        path = inside(model_path, entry['path'], exists=True)
        if entry.get('sha256') != entry.get('verified_sha256') or sha(path) != entry['sha256']:
            raise ValueError('Model verification failed: ' + entry['path'])
    return manifest


def run(spec_path, media_root, output, model_path, device='cuda:0'):
    spec_bytes = spec_path.read_bytes()
    spec = validate_spec(json.loads(spec_bytes), media_root)
    # Immutable attempt directories keep failed candidates available for review.
    output = inside(media_root, output)
    output.mkdir(parents=True, exist_ok=False)
    manifest = verify_model(model_path)
    os.environ['HF_HUB_OFFLINE'] = '1'
    os.environ['TRANSFORMERS_OFFLINE'] = '1'
    import numpy as np
    import soundfile as sf
    import torch
    from qwen_tts import Qwen3TTSModel
    torch.set_num_threads(4)
    started = time.monotonic()
    if device.startswith('cuda'):
        torch.cuda.reset_peak_memory_stats()
    model = Qwen3TTSModel.from_pretrained(str(model_path), device_map=device,
        dtype=torch.bfloat16 if device.startswith('cuda') else torch.float32,
        attn_implementation='sdpa', local_files_only=True)
    result = dict(schema='xmediahub.voice-clone-result.v1', isAIGenerated=True,
        model='Qwen3-TTS-12Hz-1.7B-Base', modelRevision=manifest[0]['revision'],
        modelManifestSHA256=sha(model_path / 'download-manifest.json'),
        specSHA256=hashlib.sha256(spec_bytes).hexdigest(), mode='reference-conditioned; no fine tuning',
        packages={name: importlib.metadata.version(name) for name in ['qwen-tts','torch','transformers','soundfile']},
        humanListeningCompleted=False, identitySimilarityIsProbability=False, items=[])

    def write_audio(path, samples, rate):
        samples = np.asarray(samples, dtype=np.float32)
        if samples.ndim != 1 or not len(samples) or not np.isfinite(samples).all():
            raise ValueError('Invalid generated waveform')
        duration = len(samples) / rate
        if not .3 <= duration <= 40:
            raise ValueError('Unexpected output duration')
        peak = float(np.max(np.abs(samples)))
        gain = min(1., .97 / max(peak, 1e-8))
        samples = samples * gain
        sf.write(str(path), samples, rate, subtype='PCM_16')
        return dict(path=str(path.relative_to(media_root)), sha256=sha(path), frames=len(samples),
            sampleRate=rate, durationSeconds=duration, peakBefore=peak, appliedGain=gain)

    for voice_index, voice in enumerate(spec['voices']):
        pcm, reference_text = [], []
        for ref in voice['references']:
            path = inside(media_root, ref['audioPath'], exists=True)
            raw = subprocess.check_output(['ffmpeg','-nostdin','-v','error','-threads','1','-i',str(path),
                '-ac','1','-ar','24000','-f','f32le','pipe:1'], timeout=60)
            audio = np.frombuffer(raw, dtype='<f4')
            if len(audio) < 24000 // 2 or not np.isfinite(audio).all():
                raise ValueError('Reference has insufficient valid audio')
            if pcm:
                pcm.append(np.zeros(6000, dtype=np.float32))
            pcm.append(audio)
            if voice['mode'] == 'icl':
                reference_text.append(ref['text'].strip())
        reference_pcm = np.concatenate(pcm)
        if not 3 <= len(reference_pcm) / 24000 <= 18:
            raise ValueError('Combined reference must be 3–18 seconds')
        reference_path = output / (voice['id'] + '-reference.wav')
        sf.write(str(reference_path), reference_pcm, 24000, subtype='PCM_16')
        # Reload exactly the recorded PCM used by inference; no hidden denoising.
        ref_text = ' '.join(reference_text) if voice['mode'] == 'icl' else None
        prompt = model.create_voice_clone_prompt(ref_audio=str(reference_path),
            ref_text=ref_text, x_vector_only_mode=voice['mode'] == 'x-vector-only')
        record = dict(id=voice['id'], personID=voice['personID'], personName=voice['personName'],
            cloneMode=voice['mode'],
            references=voice['references'], referencePath=str(reference_path.relative_to(media_root)),
            referenceSHA256=sha(reference_path), referenceText=ref_text,
            referenceProcessing='mono 24kHz resampling; 250ms silence between approved references; no denoising', lines=[])
        generated = []
        for line_index, line in enumerate(voice['lines']):
            seed = int(spec.get('seed', 20261205)) + 31 * voice_index + line_index
            torch.manual_seed(seed)
            wavs, rate = model.generate_voice_clone(text=line['text'], language=line['language'],
                voice_clone_prompt=prompt, non_streaming_mode=True, max_new_tokens=512)
            path = output / (voice['id'] + '-' + line['id'] + '.wav')
            metadata = write_audio(path, wavs[0], rate)
            saved_pcm, read_rate = sf.read(str(path), dtype='float32')
            if read_rate != rate:
                raise ValueError('Unexpected output sample rate')
            if record['lines'] and record['lines'][0]['sampleRate'] != rate:
                raise ValueError('Test lines have different sample rates')
            if generated:
                generated.append(np.zeros(round(.65 * rate), dtype=np.float32))
            generated.append(saved_pcm)
            record['lines'].append(dict(**line, seed=seed, **metadata))
            print(json.dumps(dict(voice=voice['id'], line=line['id'], duration=metadata['durationSeconds'])), flush=True)
        path = output / (voice['id'] + '-ai-demo.wav')
        record['audio'] = write_audio(path, np.concatenate(generated), rate)
        mp3 = output / (voice['id'] + '-ai-demo.mp3')
        subprocess.run(['ffmpeg','-nostdin','-v','error','-n','-i',str(path),'-codec:a','libmp3lame',
            '-q:a','2','-metadata','comment=AI-generated voice cloning test',str(mp3)],check=True,timeout=60)
        record['mp3'] = dict(path=str(mp3.relative_to(media_root)), sha256=sha(mp3))
        result['items'].append(record)
    if spec_path.read_bytes() != spec_bytes:
        raise ValueError('Spec changed during inference')
    validate_spec(spec, media_root)  # Reference hashes must still match after generation.
    result['elapsedSeconds'] = round(time.monotonic() - started, 3)
    if device.startswith('cuda'):
        result['torchPeakAllocatedBytes'] = torch.cuda.max_memory_allocated()
        result['torchPeakReservedBytes'] = torch.cuda.max_memory_reserved()
    (output / 'clone-result.json').write_text(json.dumps(result, ensure_ascii=False, indent=2) + '\n')
    print(json.dumps(dict(state='generated', output=str(output), seconds=result['elapsedSeconds'])), flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--spec', type=Path, required=True)
    parser.add_argument('--media-root', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--model', type=Path, required=True)
    parser.add_argument('--device', default='cuda:0')
    parser.add_argument('--validate-only', action='store_true')
    args = parser.parse_args()
    root = args.media_root.resolve()
    spec_path = inside(root, args.spec, exists=True)
    if args.validate_only:
        validate_spec(json.loads(spec_path.read_text()), root)
        print('CLONE_SPEC_VALID')
    else:
        run(spec_path, root, args.output, args.model.resolve(), args.device)
