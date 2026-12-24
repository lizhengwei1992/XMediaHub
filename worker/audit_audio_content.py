#!/usr/bin/env python3
"""Read-only, CPU-only, bounded audio sampling audit for a private media manifest.

Every original audio stream is sampled separately for at most 30 seconds. Sources
and decoded WAV artifacts must be on authorized shared storage; only JSON/text
results should travel between control and compute machines. No model downloads or
cloud calls are made. Results are unverified observations, not full-clip transcripts.
"""
import argparse
from collections import Counter
from datetime import datetime, timezone
import hashlib
import importlib.metadata
import json
import math
import os
from pathlib import Path
import re
import subprocess
import time
import wave

FORMAT = 'xmediahub.audio-audit.v1'
FINGERPRINT_METHOD = 'size+mtime_ns+first_last_64KiB/SHA256; change detector, not full hash'


def atomic_json(path, data):
    temporary = path.with_suffix(path.suffix + '.tmp')
    temporary.write_text(json.dumps(data, ensure_ascii=False, indent=2, allow_nan=False) + '\n')
    os.chmod(temporary, 0o600)
    temporary.replace(path)


def sha256_file(path):
    digest = hashlib.sha256()
    with path.open('rb') as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b''):
            digest.update(chunk)
    return digest.hexdigest()


def fingerprint(path):
    before = path.stat()
    digest = hashlib.sha256(f'{before.st_size}:{before.st_mtime_ns}'.encode())
    with path.open('rb') as stream:
        digest.update(stream.read(65536))
        if before.st_size > 65536:
            stream.seek(max(0, before.st_size - 65536))
            digest.update(stream.read(65536))
    after = path.stat()
    if (before.st_size, before.st_mtime_ns) != (after.st_size, after.st_mtime_ns):
        raise ValueError('Source changed during fingerprint read')
    return digest.hexdigest()


def run(command, timeout=120):
    process = subprocess.run(command, capture_output=True, text=True, timeout=timeout, stdin=subprocess.DEVNULL)
    if process.returncode:
        raise RuntimeError('Extractor failed: ' + process.stderr[-2000:])
    return process


def number(value, default=None):
    try:
        result = float(value)
        return result if math.isfinite(result) else default
    except (TypeError, ValueError):
        return default


def choose_window(stream, format_info, limit):
    origin = number(format_info.get('start_time'), 0.0)
    stream_start = number(stream.get('start_time'), origin)
    duration = number(stream.get('duration'))
    basis = 'stream.duration'
    if duration is None:
        format_duration = number(format_info.get('duration'))
        duration = None if format_duration is None else max(0, format_duration - max(0, stream_start-origin))
        basis = 'format.duration_fallback'
    if duration is None or duration <= 0:
        raise ValueError('No valid duration; cannot claim midpoint coverage')
    length = min(limit, duration)
    start = max(0.0, stream_start - origin + max(0.0, (duration-length)/2))
    return {'source_start_seconds': start, 'requested_duration_seconds': length,
            'stream_start_seconds': stream_start, 'container_start_seconds': origin,
            'source_duration_seconds': duration, 'duration_basis': basis,
            'time_coordinate': 'container_elapsed_seconds; zero=ffprobe format.start_time',
            'selection': 'center_window_or_entire_short_audio_stream'}


def parse_loudness(log):
    values = {}
    for label, pattern in [('integrated_lufs', r'I:\s*([-+\d.]+) LUFS'),
                           ('loudness_range_lu', r'LRA:\s*([-+\d.]+) LU'),
                           ('true_peak_dbfs', r'Peak:\s*([-+\d.]+) dBFS')]:
        matches = re.findall(pattern, log)
        values[label] = number(matches[-1]) if matches else None
    # FFmpeg reports a floor value for silence; do not treat it as a measured LUFS.
    values['integrated_loudness_is_floor'] = values['integrated_lufs'] is not None and values['integrated_lufs'] <= -69.9
    return values


def pcm_metrics(wav):
    import numpy as np
    with wave.open(str(wav), 'rb') as stream:
        rate, channels, frames = stream.getframerate(), stream.getnchannels(), stream.getnframes()
        if stream.getsampwidth() != 2:
            raise ValueError('Expected 16-bit PCM analysis rendition')
        samples = np.frombuffer(stream.readframes(frames), dtype='<i2').reshape(-1, channels).astype(np.float64)/32768
    if not len(samples):
        raise ValueError('Decoded audio contains no samples')
    peaks = np.max(np.abs(samples), axis=0)
    rms = np.sqrt(np.mean(samples*samples, axis=0))
    def db(value):
        return float(20*np.log10(value)) if value > 0 else None
    frame_size = max(1, round(rate*.1))
    quiet = []
    for first in range(0, len(samples), frame_size):
        chunk = samples[first:first+frame_size]
        # All original channels must be quiet. Opposite-phase channels cannot cancel.
        quiet.append(float(np.max(np.sqrt(np.mean(chunk*chunk, axis=0)))) < .01)
    silent_ranges = []
    beginning = None
    duration = len(samples)/rate
    for index, is_quiet in enumerate(quiet + [False]):
        if is_quiet and beginning is None:
            beginning = index*.1
        elif not is_quiet and beginning is not None:
            ending = min(index*.1, duration)
            if ending-beginning >= .5-1e-9:
                silent_ranges.append({'start_seconds': beginning, 'end_seconds': ending})
            beginning = None
    return {'rendition': 'PCM signed 16-bit, original channel count and sample rate',
            'decoded_duration_seconds': duration, 'sample_rate': rate, 'channels': channels,
            'per_channel': [{'channel': index, 'sample_peak_dbfs': db(peaks[index]), 'rms_dbfs': db(rms[index]),
                             'at_full_scale_fraction': float(np.mean(np.abs(samples[:,index]) >= 32767/32768))}
                            for index in range(channels)],
            'silence': {'method': '100ms RMS windows; all channels below -40dBFS for >=500ms',
                        'relative_intervals': silent_ranges,
                        'total_seconds': sum(item['end_seconds']-item['start_seconds'] for item in silent_ranges)},
            'all_pcm_samples_zero': bool(np.all(samples == 0))}


def transcribe(wav, window, model_loader):
    import numpy as np
    from faster_whisper.audio import decode_audio
    audio = decode_audio(str(wav), sampling_rate=16000)
    coverage_start = window['source_start_seconds']
    try:
        from faster_whisper.vad import get_speech_timestamps, VadOptions
    except ImportError as error:
        return {'vad': {'status': 'unsupported', 'error': str(error)}, 'asr': {'status': 'not_run_vad_unsupported'}}
    options = {'threshold': .5, 'min_speech_duration_ms': 250, 'min_silence_duration_ms': 500, 'speech_pad_ms': 200}
    try:
        speech = get_speech_timestamps(audio, VadOptions(**options), sampling_rate=16000)
    except Exception as error:
        return {'vad': {'status': 'error', 'error': str(error)}, 'asr': {'status': 'not_run_vad_error'}}
    intervals = [{'start_seconds': coverage_start+item['start']/16000,
                  'end_seconds': coverage_start+item['end']/16000} for item in speech]
    vad = {'status': 'speech_detected' if speech else 'no_speech_detected', 'model': 'bundled Silero VAD',
           'sample_rate': 16000, 'parameters': options, 'source_intervals': intervals,
           'speech_seconds': sum((item['end']-item['start'])/16000 for item in speech)}
    if not speech or not len(audio) or np.max(np.abs(audio)) == 0:
        return {'vad': vad, 'asr': {'status': 'skipped_no_speech_detected', 'segments': [], 'requires_review': True}}
    segments, info = model_loader().transcribe(audio, beam_size=3, language=None, word_timestamps=True,
                                               vad_filter=True, vad_parameters=options, condition_on_previous_text=False)
    limit = len(audio)/16000
    entries = []
    for segment in segments:
        if not segment.text.strip():
            continue
        first, last = max(0, float(segment.start)), min(limit, float(segment.end))
        if last <= first:
            continue
        words = []
        for word in segment.words or []:
            a, b = max(0, float(word.start)), min(limit, float(word.end))
            if b > a:
                words.append({'start_seconds': coverage_start+a, 'end_seconds': coverage_start+b,
                              'text': word.word, 'model_probability': float(word.probability)})
        entries.append({'start_seconds': coverage_start+first, 'end_seconds': coverage_start+last,
                        'text': segment.text.strip(), 'words': words, 'avg_logprob': float(segment.avg_logprob),
                        'no_speech_probability': float(segment.no_speech_prob), 'requires_review': True})
    return {'vad': vad, 'asr': {'status': 'transcribed_unreviewed' if entries else 'speech_detected_no_transcript',
            'language': info.language, 'language_probability': float(info.language_probability),
            'segments': entries, 'requires_review': True,
            'limits': ['Language and words are model estimates, not manually verified.',
                       'Music, wind, dialects and overlapping voices may cause omissions or hallucinations.',
                       'No speaker diarization or acoustic event classification was run.']}}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--manifest', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--model-directory', type=Path, required=True)
    parser.add_argument('--seconds', type=float, default=30)
    args = parser.parse_args()
    if not 0 < args.seconds <= 30:
        parser.error('sample duration must be >0 and <=30 seconds')
    args.output.mkdir(parents=True, exist_ok=True)
    os.environ['OMP_NUM_THREADS'] = '2'
    os.environ['MKL_NUM_THREADS'] = '2'
    os.environ['OPENBLAS_NUM_THREADS'] = '2'
    os.environ['HF_HUB_OFFLINE'] = '1'
    started = time.monotonic()
    models = []
    def model_loader():
        if not models:
            from faster_whisper import WhisperModel
            models.append(WhisperModel(str(args.model_directory), device='cpu', compute_type='int8',
                                       cpu_threads=2, num_workers=1, local_files_only=True))
        return models[0]
    model_binary = args.model_directory/'model.bin'
    recipe = {'faster_whisper_version': importlib.metadata.version('faster-whisper'),
              'model_directory': str(args.model_directory), 'model_sha256': sha256_file(model_binary),
              'device': 'cpu', 'compute_type': 'int8', 'cpu_threads': 2, 'workers': 1,
              'script_sha256': sha256_file(Path(__file__)), 'maximum_sample_seconds': args.seconds,
              'ffmpeg': run(['ffmpeg', '-version']).stdout.splitlines()[0]}
    items = [item for item in json.loads(args.manifest.read_text())['items'] if item['kind'] == 'video']
    records = []
    for index, item in enumerate(items):
        begin = time.monotonic()
        source = Path(item.get('original_path', item['path']))
        directory = args.output/item['id']
        directory.mkdir(exist_ok=True)
        record = {'format': FORMAT, 'sample_id': item['id'], 'source_path': str(source), 'streams': [],
                  'input_fingerprint_expected': item['input_fingerprint'], 'fingerprint_method': FINGERPRINT_METHOD,
                  'recipe': recipe, 'read_only': True}
        try:
            before = fingerprint(source)
            record['input_fingerprint_before'] = before
            if before != item['input_fingerprint']:
                raise ValueError('Manifest fingerprint mismatch; sample was not analyzed')
            probe = json.loads(run(['ffprobe', '-v', 'error', '-show_streams', '-show_format', '-of', 'json', str(source)]).stdout)
            streams = [stream for stream in probe.get('streams', []) if stream.get('codec_type') == 'audio']
            record['status'] = 'no_audio_stream' if not streams else 'completed'
            for stream in streams:
                stream_index = int(stream['index'])
                data = {'original_stream_index': stream_index, 'source_stream': stream}
                record['streams'].append(data)
                try:
                    window = choose_window(stream, probe.get('format', {}), args.seconds)
                    data['coverage'] = window
                    wav = directory/f'stream-{stream_index}.wav'
                    if wav.exists():
                        raise ValueError('Existing audio artifact refused; use a new audit output directory')
                    run(['ffmpeg', '-nostdin', '-hide_banner', '-v', 'error', '-n', '-threads', '2',
                         '-ss', str(window['source_start_seconds']), '-i', str(source), '-map', f'0:{stream_index}',
                         '-t', str(window['requested_duration_seconds']), '-vn', '-sn', '-dn',
                         '-c:a', 'pcm_s16le', '-threads', '2', str(wav)])
                    data['derived_audio'] = {'path': str(wav), 'sha256': sha256_file(wav), 'scope': 'sample_only'}
                    data['metrics'] = pcm_metrics(wav)
                    window['actual_duration_seconds'] = data['metrics']['decoded_duration_seconds']
                    window['source_end_seconds'] = window['source_start_seconds']+window['actual_duration_seconds']
                    window['coverage_fraction_of_audio_stream'] = window['actual_duration_seconds']/window['source_duration_seconds']
                    try:
                        loudness = run(['ffmpeg', '-nostdin', '-hide_banner', '-threads', '2', '-i', str(wav),
                                        '-filter_threads', '2', '-af', 'ebur128=peak=true', '-f', 'null', '-']).stderr
                        (directory/f'stream-{stream_index}-loudness.txt').write_text(loudness)
                        data['loudness'] = {'status': 'measured', **parse_loudness(loudness),
                                            'scope': 'PCM16 sample rendition only; not whole-file loudness'}
                    except Exception as error:
                        data['loudness'] = {'status': 'error', 'error': str(error)}
                    data.update(transcribe(wav, window, model_loader))
                    data['status'] = 'completed'
                except Exception as error:
                    data['status'] = 'error'
                    data['error'] = str(error)
            after = fingerprint(source)
            record['input_fingerprint_after'] = after
            record['input_unchanged'] = before == after
            if before != after:
                record['status'] = 'source_changed_results_invalid'
            elif any(stream['status'] != 'completed' for stream in record['streams']):
                record['status'] = 'partial_error'
        except Exception as error:
            record['status'] = 'error'
            record['error'] = str(error)
        record['elapsed_seconds'] = round(time.monotonic()-begin, 3)
        atomic_json(directory/'result.json', record)
        records.append(record)
        print(json.dumps({'completed': index+1, 'total': len(items), 'sample_id': item['id'], 'status': record['status'],
                          'audio_streams': len(record['streams']), 'elapsed_seconds': record['elapsed_seconds']}), flush=True)
    streams = [stream for record in records for stream in record['streams']]
    summary = {'format': FORMAT, 'created_at': datetime.now(timezone.utc).isoformat(), 'video_count': len(records),
               'elapsed_seconds': round(time.monotonic()-started, 3), 'recipe': recipe,
               'video_status_counts': dict(Counter(record['status'] for record in records)),
               'audio_stream_count': len(streams), 'stream_status_counts': dict(Counter(stream['status'] for stream in streams)),
               'sampled_audio_seconds': sum(stream.get('coverage', {}).get('actual_duration_seconds', 0) for stream in streams),
               'vad_status_counts': dict(Counter(stream.get('vad', {}).get('status', 'not_run') for stream in streams)),
               'asr_status_counts': dict(Counter(stream.get('asr', {}).get('status', 'not_run') for stream in streams)),
               'language_counts': dict(Counter(stream['asr']['language'] for stream in streams if stream.get('asr', {}).get('language'))),
               'transcript_segments': sum(len(stream.get('asr', {}).get('segments', [])) for stream in streams),
               'word_entries': sum(len(segment['words']) for stream in streams for segment in stream.get('asr', {}).get('segments', [])),
               'input_fingerprints_unchanged': sum(record.get('input_unchanged') is True for record in records),
               'limits': ['At most 30 seconds per original audio stream; no full-clip understanding claim.',
                          'All ASR words, timestamps and languages require human review.',
                          'VAD no_speech_detected means no speech found in this sample, not whole-video silence.',
                          'Metrics describe a PCM16 analysis rendition, not bit-perfect native encoded samples.',
                          'Fingerprint is a change detector, not a full content hash or byte-for-byte audit.']}
    atomic_json(args.output/'summary.json', summary)
    print(json.dumps({key: value for key, value in summary.items() if key not in {'recipe', 'limits'}}, ensure_ascii=False), flush=True)


if __name__ == '__main__':
    main()
