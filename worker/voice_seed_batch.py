#!/usr/bin/env python3
"""CPU-only sampled speaker candidates. No identities, separation, or training.

Uses Silero VAD, 3D-Speaker CAM++ via sherpa-onnx, and DNSMOS P.835.
DNSMOS calibration follows Microsoft DNS-Challenge dnsmos_local.py (MIT code;
model/content CC-BY-4.0). Original clips retain channels/rate and are not enhanced.
"""
import argparse
from datetime import datetime, timezone
import hashlib
import json
import math
import os
from pathlib import Path
import subprocess
import time
import wave

RECIPE = 'voice-seeds-campp-dnsmos-v3'


def write_json(path, value):
    tmp = path.with_suffix(path.suffix + '.tmp')
    tmp.write_text(json.dumps(value, ensure_ascii=False, indent=2, allow_nan=False) + '\n')
    tmp.replace(path)


def sha(path):
    digest = hashlib.sha256()
    with path.open('rb') as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b''):
            digest.update(block)
    return digest.hexdigest()


def fingerprint(path):
    stat = path.stat()
    digest = hashlib.sha256(str((stat.st_size, stat.st_mtime_ns)).encode())
    with path.open('rb') as stream:
        digest.update(stream.read(65536))
        stream.seek(max(0, stat.st_size - 65536))
        digest.update(stream.read(65536))
    return dict(size=stat.st_size, mtimeNS=stat.st_mtime_ns, edgeSHA256=digest.hexdigest())


def command(args):
    p = subprocess.run(args, check=True, capture_output=True, timeout=180)
    return p.stdout


def source_windows(duration, seconds=60):
    length = min(duration, seconds)
    # Non-overlapping windows spread across the source. Small sources only once.
    result = []
    for fraction in (.18, .50, .82):
        start = max(0., min(duration - length, duration * fraction - length / 2))
        if all(start >= b or start + length <= a for a, b in result):
            result.append((start, start + length))
    return result


def complete_link_groups(vectors, threshold=.60):
    """Deterministic conservative greedy groups; never force a speaker count."""
    groups = []
    for index, vector in enumerate(vectors):
        matches = []
        for gid, members in enumerate(groups):
            similarities = [float(vector @ vectors[j]) for j in members]
            if min(similarities) >= threshold:
                matches.append((sum(similarities) / len(similarities), gid))
        if matches:
            groups[max(matches)[1]].append(index)
        else:
            groups.append([index])
    return groups


def quality_tier(metrics):
    reasons = ['音质为模型估计；说话人身份与重叠仍需试听确认']
    if metrics['durationSeconds'] < 2.5:
        reasons.append('片段较短，克隆参考信息有限')
    if metrics['durationSeconds'] < 1.8:
        reasons.append('短应答仅供身份确认；前后音色一致性未评估')
    if metrics['clipFraction'] > .001:
        reasons.append('检测到削波，可能有失真')
    if metrics['rmsDBFS'] < -35:
        reasons.append('声音较轻')
    if metrics['dnsBak'] < 3.2:
        reasons.append('模型估计背景干扰较明显')
    if metrics.get('halfReliability', 1) and metrics['halfSimilarity'] < .50:
        reasons.append('前后声音特征变化较大，可能换人或受噪声影响')
    poor = metrics['dnsOvr'] < 2.0 or metrics['clipFraction'] > .01 or metrics['rmsDBFS'] < -42
    good = (metrics['dnsOvr'] >= 3.0 and metrics['dnsSig'] >= 3.1 and metrics['dnsBak'] >= 3.5
            and metrics['clipFraction'] <= .001 and metrics['durationSeconds'] >= 2.5
            and metrics['halfSimilarity'] >= .50)
    tier = 'poor' if poor else ('good' if good else 'review')
    if good:
        reasons.append('模型估计清晰度和背景音表现较好；不等于训练样本已验收')
    return tier, reasons


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--source-root', type=Path, required=True)
    parser.add_argument('--source-folder', default='20260830')
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--models', type=Path, required=True)
    parser.add_argument('--sensevoice', type=Path, required=True)
    parser.add_argument('--batch-id', required=True)
    parser.add_argument('--groups', type=int, default=16)
    parser.add_argument('--window-seconds', type=float, default=20)
    args = parser.parse_args()
    if not 1 <= args.groups <= 50 or not math.isfinite(args.window_seconds) or not 1 <= args.window_seconds <= 60:
        parser.error('groups must be 1..50 and window seconds 1..60')
    import numpy as np
    import onnxruntime as ort
    import sherpa_onnx
    from faster_whisper.vad import get_speech_timestamps, VadOptions

    root = args.source_root.resolve(strict=True)
    folder = (root / args.source_folder).resolve(strict=True)
    if not folder.is_relative_to(root):
        raise ValueError('Source folder escaped source root')
    if args.output.resolve().is_relative_to(folder):
        raise ValueError('Output must not be in source folder')
    args.output.mkdir(parents=True, exist_ok=True)
    for sub in ['analysis', 'samples']:
        (args.output / sub).mkdir(exist_ok=True)
    if (args.output / 'manifest.json').exists():
        raise ValueError('Published batches are immutable; choose a new batch ID')
    started = time.monotonic()
    model = args.models / '3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx'
    extractor = sherpa_onnx.SpeakerEmbeddingExtractor(sherpa_onnx.SpeakerEmbeddingExtractorConfig(
        model=str(model), num_threads=2, provider='cpu'))
    session_options = ort.SessionOptions()
    session_options.intra_op_num_threads = 2
    session_options.inter_op_num_threads = 1
    quality = ort.InferenceSession(str(args.models / 'dnsmos.onnx'), session_options, providers=['CPUExecutionProvider'])
    recognizer = sherpa_onnx.OfflineRecognizer.from_sense_voice(
        model=str(args.sensevoice / 'model.int8.onnx'), tokens=str(args.sensevoice / 'tokens.txt'),
        num_threads=2, use_itn=True, language='zh', provider='cpu')

    def embedding(audio):
        stream = extractor.create_stream()
        stream.accept_waveform(16000, np.ascontiguousarray(audio))
        stream.input_finished()
        if not extractor.is_ready(stream):
            raise ValueError('Too little audio for embedding')
        vector = np.asarray(extractor.compute(stream), dtype=np.float32)
        norm = np.linalg.norm(vector)
        if not np.all(np.isfinite(vector)) or norm < 1e-8:
            raise ValueError('Invalid embedding')
        return vector / norm

    def dnsmos(audio):
        # Official P.835 inference repeats short inputs to fill a 9.01s window.
        x = np.tile(audio, math.ceil(144160 / len(audio)))[:144160]
        raw = quality.run(None, {quality.get_inputs()[0].name: x[None].astype(np.float32)})[0][0]
        sig, bak, ovr = [float(x) for x in raw]
        return (float(np.polyval([-.08397278, 1.22083953, .0052439], sig)),
                float(np.polyval([-.13166888, 1.60915514, -.39604546], bak)),
                float(np.polyval([-.06766283, 1.11546468, .04602535], ovr)))

    paths = sorted(folder.glob('*.MP4'))
    sources, source_records, candidates, vectors, windows = [], [], [], [], []
    for source_index, path in enumerate(paths):
        if not path.resolve(strict=True).is_relative_to(root):
            raise ValueError('Source symlink escaped source root')
        relative = path.relative_to(root).as_posix()
        before = fingerprint(path)
        source_id = hashlib.sha256((relative+before['edgeSHA256']).encode()).hexdigest()[:20]
        probe = json.loads(command(['ffprobe', '-v', 'error', '-show_format', '-show_streams', '-of', 'json', str(path)]))
        audio_streams = [x for x in probe['streams'] if x['codec_type'] == 'audio']
        if not audio_streams:
            continue
        duration = float(probe['format']['duration'])
        sources.append(dict(id=source_id, relativePath=relative, fileSize=before['size'], durationMs=round(duration * 1000)))
        source_records.append(dict(id=source_id, path=str(path), before=before, formatStart=probe['format'].get('start_time'), audio=audio_streams[0]))
        for window_index, (first, last) in enumerate(source_windows(duration, args.window_seconds)):
            window_file = args.output / 'analysis' / f'{source_id}-{window_index}.wav'
            command(['ffmpeg', '-v', 'error', '-nostdin', '-y', '-ss', f'{first:.6f}', '-i', str(path),
                     '-t', f'{last-first:.6f}', '-map', '0:a:0', '-vn', '-ac', '1', '-ar', '16000', '-c:a', 'pcm_s16le', str(window_file)])
            with wave.open(str(window_file)) as wav:
                audio = np.frombuffer(wav.readframes(wav.getnframes()), dtype='<i2').astype(np.float32) / 32768
            vad = get_speech_timestamps(audio, VadOptions(threshold=.65, min_speech_duration_ms=250,
                     min_silence_duration_ms=180, speech_pad_ms=100, max_speech_duration_s=6.0), sampling_rate=16000)
            window_record = dict(sourceID=source_id, startMs=round(first*1000), endMs=round(first*1000+len(audio)/16), vadCount=len(vad))
            windows.append(window_record)
            eligible = [x for x in vad if 1.8 <= (x['end']-x['start'])/16000 <= 6.5]
            short_turns = [x for x in vad if .8 <= (x['end']-x['start'])/16000 < 1.8]
            # Prefer informative-duration turns, but span different times in each window.
            eligible.sort(key=lambda x: (abs((x['end']-x['start'])/16000-4), x['start']))
            for turn in eligible[:16] + short_turns[:3]:
                a, b = turn['start'], turn['end']
                segment = audio[a:b]
                try:
                    vector = embedding(segment)
                    half = len(segment)//2
                    half_reliability = 1 if len(segment) >= 28800 else 0
                    half_similarity = float(embedding(segment[:half]) @ embedding(segment[half:])) if half_reliability else 0.
                    sig, bak, ovr = dnsmos(segment)
                except Exception as error:
                    print('candidate_error', source_id, a, str(error), flush=True)
                    continue
                start, end = round(first*1000+a/16), round(first*1000+b/16)
                sample_id = hashlib.sha256(f'{source_id}:{start}:{end}:{RECIPE}'.encode()).hexdigest()[:24]
                metrics = dict(durationSeconds=(b-a)/16000, clipFraction=float(np.mean(np.abs(segment)>=32767/32768)),
                               rmsDBFS=float(20*np.log10(max(float(np.sqrt(np.mean(segment**2))),1e-8))),
                               dnsSig=sig, dnsBak=bak, dnsOvr=ovr, halfSimilarity=half_similarity,halfReliability=half_reliability)
                tier, reasons = quality_tier(metrics)
                candidates.append(dict(id=sample_id, sourceID=source_id, startMs=start, endMs=end,
                    audioRelativePath=f'samples/{sample_id}.wav',
                    quality=dict(tier=tier, reasons=reasons, metrics=metrics, overlap='unknown',
                    method='DNSMOS P.835 calibrated + PCM clipping/level + CAM++ half-clip consistency; overlap detector not run')))
                vectors.append(vector)
            print('window', source_index+1, len(paths), window_index+1, 'candidates', len(candidates), flush=True)
            write_json(args.output/'progress.json', dict(state='analyzing', videosProcessed=source_index+1,
                       windows=len(windows), candidates=len(candidates), elapsedSeconds=time.monotonic()-started))
        source_records[-1]['after'] = fingerprint(path)
        if source_records[-1]['after'] != before:
            raise ValueError('Source changed during analysis')
    if not candidates:
        raise ValueError('No eligible speech found')
    matrix = np.asarray(vectors)
    np.save(args.output/'analysis'/'embeddings.npy', matrix)
    write_json(args.output/'analysis'/'candidates.json', candidates)
    groups = complete_link_groups(matrix)
    # Low quality/within-clip instability never drives a named reference automatically.
    eligible_groups = []
    for members in groups:
        good = [i for i in members if candidates[i]['quality']['tier'] != 'poor'
                and candidates[i]['quality']['metrics']['halfSimilarity'] >= .50]
        if good:
            eligible_groups.append(good)
    eligible_groups.sort(key=lambda g:(len(g), max(candidates[i]['quality']['metrics']['dnsOvr'] for i in g)),reverse=True)
    selected_groups = eligible_groups[:args.groups]
    # Short child/adult responses remain visible as independent uncertain candidates.
    # Never infer age/identity from transcript or force short voices into long-turn groups.
    short_indices = [i for i,x in enumerate(candidates) if x['quality']['metrics']['durationSeconds'] < 1.8
                     and x['quality']['tier'] != 'poor']
    short_indices.sort(key=lambda i:candidates[i]['quality']['metrics']['dnsOvr'],reverse=True)
    short_picks = []
    for i in short_indices:
        if all(candidates[i]['sourceID'] != candidates[j]['sourceID'] for j in short_picks):
            short_picks.append(i)
        if len(short_picks) == 4:
            break
    selected_groups.extend([[i] for i in short_picks])
    selected, manifest_groups = [], []
    for members in selected_groups:
        members.sort(key=lambda i:candidates[i]['quality']['metrics']['dnsOvr'],reverse=True)
        picked = []
        # Ensure representative clips from different sources when available.
        for i in members:
            if not any(candidates[i]['sourceID']==candidates[j]['sourceID'] for j in picked):
                picked.append(i)
            if len(picked)==4:
                break
        for i in members:
            if i not in picked and len(picked)<4:
                picked.append(i)
        ids = [candidates[i]['id'] for i in picked]
        group_id = hashlib.sha256(('|'.join(sorted(ids))+':group-v1').encode()).hexdigest()[:20]
        manifest_groups.append(dict(id=group_id,sampleIDs=ids))
        for i in picked:
            sample = candidates[i]
            source = next(x for x in sources if x['id']==sample['sourceID'])
            wav_path = args.output/sample['audioRelativePath']
            command(['ffmpeg','-v','error','-nostdin','-y','-ss',f"{sample['startMs']/1000:.3f}",'-i',str(root/source['relativePath']),
                     '-t',f"{(sample['endMs']-sample['startMs'])/1000:.3f}",'-map','0:a:0','-vn','-c:a','pcm_s16le',str(wav_path)])
            raw = command(['ffmpeg','-v','error','-i',str(wav_path),'-f','f32le','-ac','1','-ar','16000','pipe:1'])
            stream = recognizer.create_stream()
            stream.accept_waveform(16000,np.frombuffer(raw,dtype='<f4'))
            recognizer.decode_stream(stream)
            sample['transcript'] = stream.result.text
            sample['audioSHA256'] = sha(wav_path)
            selected.append(sample)
            print('export',len(selected),sample['id'],sample['quality']['tier'],flush=True)
    method = 'Silero VAD + CAM++ Chinese/English speaker embeddings; complete-link cosine ≥0.60; anonymous candidates, no verified identity or overlapping-source separation'
    manifest = dict(format='xmediahub.voice-seeds.v1',batchID=args.batch_id,
        createdAt=datetime.now(timezone.utc).isoformat(timespec='seconds'),title='媒体资料库 · 首批声音候选',sourceLabel='媒体资料库',method=method,
        coverage=dict(videoCount=len(sources),analyzedSeconds=sum((w['endMs']-w['startMs'])/1000 for w in windows),
                      description=f'从 {len(sources)} 段视频抽样 {len(windows)} 个时间窗；非完整素材分析。转录和音质为自动估计，重叠未检测。'),
        sources=sources,groups=manifest_groups,samples=selected)
    provenance = dict(batchID=args.batch_id,recipeVersion=RECIPE,scriptSHA256=sha(Path(__file__)),device='cpu',threads=2,
        models=json.loads((args.models/'download-manifest.json').read_text()),sources=source_records,windows=windows,
        candidateCount=len(candidates),allCandidateGroups=len(groups),exportedGroups=len(manifest_groups),
        extraction='ffmpeg -ss START -i SOURCE -t DURATION -map 0:a:0 -vn -c:a pcm_s16le; source rate/channels retained; no enhancement/normalization',
        analysis='16kHz mono PCM only for VAD/embedding/quality; final samples independently decoded from original',
        dnsmos='P.835 non-personalized polynomial calibration; short clips repeated to 9.01 seconds as upstream; quality estimate not identity/purity proof',
        groupingThreshold=.60,elapsedSeconds=time.monotonic()-started,
        sampleHashes={s['audioRelativePath']:sha(args.output/s['audioRelativePath']) for s in selected})
    for record in source_records:
        record['afterExport'] = fingerprint(Path(record['path']))
        if record['afterExport'] != record['before']:
            raise ValueError('Source changed before final publication')
    write_json(args.output/'provenance.json',provenance)
    write_json(args.output/'manifest.json',manifest)
    write_json(args.output/'progress.json',dict(state='succeeded',samples=len(selected),groups=len(manifest_groups),elapsedSeconds=time.monotonic()-started))
    print('DONE',len(selected),len(manifest_groups),time.monotonic()-started,flush=True)


if __name__ == '__main__':
    main()
