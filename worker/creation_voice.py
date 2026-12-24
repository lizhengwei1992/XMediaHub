"""CPU-only English narration for already approved learning lines."""
import argparse
import json
from pathlib import Path
import wave

from creation import atomic_json, check_mount, within, validate_story


def synthesize(config, job_path):
    from piper import PiperVoice, SynthesisConfig
    output = Path(config['output_root']).resolve()
    job_path = Path(job_path).resolve()
    if not job_path.is_relative_to(output) or job_path.name != 'job.json':
        raise ValueError('Narration job is outside output directory')
    check_mount(output, config['output_share'])
    job = json.loads(job_path.read_text())
    within(output, str(job_path.relative_to(output)), job['id'], must_exist=True)
    if job.get('selection_mode') == 'directed':
        if not 1 <= len(job['shots']) <= 4:
            raise ValueError('Invalid directed shot count')
        validate_story({'shots': job['shots']}, minimum_shots=1, maximum_shots=4)
    else:
        validate_story({'shots': job['shots']})
    voice = PiperVoice.load(config['tts_model'], use_cuda=False)
    for i, shot in enumerate(job['shots'], 1):
        path = job_path.parent / f'shot-{i:02d}.wav'
        if path.exists():
            raise FileExistsError('Narration output already exists')
        with wave.open(str(path), 'wb') as handle:
            voice.synthesize_wav(shot['english'], handle, syn_config=SynthesisConfig(length_scale=1.15))
        shot['audio_relative_path'] = str(path.relative_to(output))
    job['voice_note'] = '新增英语学习旁白；不是原说话人的翻译或声音复刻，未做口型同步。'
    atomic_json(job_path, job)


if __name__ == '__main__':
    p = argparse.ArgumentParser()
    p.add_argument('--config', required=True)
    p.add_argument('--job', required=True)
    args = p.parse_args()
    synthesize(json.loads(Path(args.config).read_text()), args.job)
