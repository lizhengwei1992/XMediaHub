#!/usr/bin/env python3
"""Private, read-only CPU face-clustering audit; no images or crops are written.

Input: audit-media-metadata.py sample manifest. Dependencies: opencv-python-headless,
numpy, Pillow and pillow-heif (HEIC). Model manifest: {revision, models: {yunet,
sface: {path, sha256, license}}}. Fetch weights and their licenses separately from
a fixed OpenCV Zoo revision; models and any derived media belong on isolated NAS
output, while this command writes only private JSON metadata to --output.

Clusters are anonymous review candidates, never verified identities. No demographic
or sensitive attributes are inferred. Complete-link clustering avoids similarity
chains; detections from one image cannot share a candidate. Human merge/split/name
decisions must live separately from these replaceable candidates.
"""
import argparse
from collections import Counter, defaultdict
from datetime import datetime, timezone
import hashlib
import io
import json
import math
import os
from pathlib import Path
import random
import subprocess
import sys
import time

FORMAT = 'xmediahub.face-audit.v1'
EXTENSIONS = {'.jpg', '.jpeg', '.heic', '.heif', '.png', '.webp', '.tif', '.tiff'}


def write_json(path, value):
    path = Path(path)
    temporary = path.with_suffix(path.suffix + '.tmp')
    temporary.write_text(json.dumps(value, ensure_ascii=False, indent=2, allow_nan=False) + '\n')
    os.chmod(temporary, 0o600)
    temporary.replace(path)


def sha256_file(path):
    digest = hashlib.sha256()
    with open(path, 'rb') as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b''):
            digest.update(chunk)
    return digest.hexdigest()


def select_samples(samples, count, seed, root_index=None):
    groups = defaultdict(list)
    for sample in sorted(samples, key=lambda item: item['id']):
        if sample['extension'].lower() not in EXTENSIONS:
            continue
        if root_index is not None and sample['root_index'] != root_index:
            continue
        groups[(sample['extension'].lower(), sample.get('directory_group', ''),
                sample.get('directory_year', ''))].append(sample)
    rng = random.Random(seed)
    for group in groups.values():
        rng.shuffle(group)
    # Round-robin formats first ensures common JPEG years cannot crowd out HEIC.
    by_format = defaultdict(list)
    for key in sorted(groups, key=lambda key: (len(groups[key]), key)):
        by_format[key[0]].append(key)
    selected = []
    while by_format and len(selected) < count:
        for extension in sorted(list(by_format)):
            key = by_format[extension].pop(0)
            selected.append(groups[key].pop())
            if groups[key]:
                by_format[extension].append(key)
            if not by_format[extension]:
                del by_format[extension]
            if len(selected) == count:
                break
    return selected


def cosine(first, second):
    if len(first) != len(second) or not first:
        raise ValueError('embedding dimensions differ or are empty')
    if not all(math.isfinite(v) for v in first + second):
        raise ValueError('nonfinite embedding')
    denominator = math.sqrt(sum(v*v for v in first) * sum(v*v for v in second))
    if denominator == 0:
        raise ValueError('zero embedding')
    return sum(a*b for a, b in zip(first, second)) / denominator


def cluster_candidates(faces, threshold):
    """Deterministic complete-link agglomeration with same-image cannot-links."""
    faces = sorted(faces, key=lambda face: face['id'])
    groups = [[index] for index in range(len(faces))]
    similarities = {}
    for i, first in enumerate(faces):
        for j in range(i + 1, len(faces)):
            second = faces[j]
            similarities[i, j] = (-1.0 if first['sample_id'] == second['sample_id'] else
                                   cosine(first['embedding'], second['embedding']))

    def similarity(i, j):
        return similarities[min(i, j), max(i, j)]

    while True:
        best = None
        for a, first in enumerate(groups):
            for b in range(a + 1, len(groups)):
                score = min(similarity(i, j) for i in first for j in groups[b])
                if score >= threshold and (best is None or score > best[0]):
                    best = score, a, b
        if best is None:
            break
        _, a, b = best
        groups[a] = sorted(groups[a] + groups[b])
        groups.pop(b)
    result = []
    for group in groups:
        members = [faces[i]['id'] for i in group]
        digest = hashlib.sha256('\0'.join(members).encode()).hexdigest()[:16]
        pair_scores = [similarity(i, j) for n, i in enumerate(group) for j in group[n+1:]]
        result.append({'id': 'candidate-' + digest, 'members': members,
                       'status': 'needs_human_review' if len(group) > 1 else 'singleton_unassigned',
                       'verified_identity': False, 'minimum_pair_cosine': min(pair_scores) if pair_scores else None})
    return result


def file_stat(path):
    value = path.stat()
    return {'size': value.st_size, 'mtime_ns': value.st_mtime_ns}


def analyze_one(request):
    import cv2
    import numpy as np
    from PIL import Image, ImageOps
    import pillow_heif
    pillow_heif.register_heif_opener()
    cv2.setNumThreads(2)
    sample = request['sample']
    source = Path(request['source'])
    before = file_stat(source)
    payload = source.read_bytes()
    digest = hashlib.sha256(payload).hexdigest()
    with Image.open(io.BytesIO(payload)) as original:
        original_size = list(original.size)
        orientation = original.getexif().get(274)
        decoded = ImageOps.exif_transpose(original).convert('RGB')
        oriented_size = list(decoded.size)
        decoded.thumbnail((request['max_edge'], request['max_edge']), Image.Resampling.LANCZOS)
        image = cv2.cvtColor(np.array(decoded), cv2.COLOR_RGB2BGR)
    height, width = image.shape[:2]
    models = request['models']
    detector = cv2.FaceDetectorYN.create(models['yunet']['path'], '', (width, height),
                                         request['score_threshold'], 0.3, 5000,
                                         cv2.dnn.DNN_BACKEND_OPENCV, cv2.dnn.DNN_TARGET_CPU)
    recognizer = cv2.FaceRecognizerSF.create(models['sface']['path'], '',
                                            cv2.dnn.DNN_BACKEND_OPENCV, cv2.dnn.DNN_TARGET_CPU)
    _, detections = detector.detect(image)
    faces = []
    for index, detection in enumerate([] if detections is None else detections):
        x, y, w, h = [float(v) for v in detection[:4]]
        points = detection[4:14].reshape(5, 2)
        aligned = recognizer.alignCrop(image, detection)
        sharpness = float(cv2.Laplacian(cv2.cvtColor(aligned, cv2.COLOR_BGR2GRAY), cv2.CV_64F).var())
        eye_ratio = float(np.linalg.norm(points[0] - points[1])) / max(w, 1)
        reasons = []
        if min(w, h) < request['min_face_pixels']:
            reasons.append('small_face_at_analysis_resolution')
        if sharpness < request['min_sharpness']:
            reasons.append('low_aligned_laplacian_variance')
        if eye_ratio < 0.12:
            reasons.append('small_eye_separation')
        record = {'id': sample['id'] + '-face-' + str(index), 'sample_id': sample['id'],
                  'bbox_xywh': [x/width, y/height, w/width, h/height],
                  'coordinate_space': 'orientation_corrected_image_normalized_top_left',
                  'landmarks_xy': [[float(px)/width, float(py)/height] for px, py in points],
                  'detection_score': float(detection[-1]),
                  'quality': {'aligned_laplacian_variance': sharpness, 'eye_separation_width_ratio': eye_ratio,
                              'analysis_face_size_pixels': [w, h], 'rejection_reasons': reasons},
                  'embedding_status': 'quality_rejected' if reasons else 'computed'}
        if not reasons:
            feature = recognizer.feature(aligned).flatten()
            norm = float(np.linalg.norm(feature))
            if not np.isfinite(feature).all() or norm == 0:
                record['embedding_status'] = 'invalid_embedding'
            else:
                record['embedding'] = [float(value) for value in feature/norm]
                record['embedding_dimensions'] = int(feature.size)
        faces.append(record)
    after = file_stat(source)
    unchanged = before == after
    return {'format': FORMAT, 'sample': sample, 'source_path': str(source),
            'status': 'ok' if unchanged else 'source_changed_during_read',
            'source_sha256': digest, 'source_stat_before': before, 'source_stat_after': after,
            'input_metadata_unchanged': unchanged,
            'decode': {'backend': 'Pillow+pillow-heif', 'pillow_version': Image.__version__,
                       'pillow_heif_version': pillow_heif.__version__, 'opencv_version': cv2.__version__,
                       'original_size': original_size, 'exif_orientation': orientation,
                       'oriented_size': oriented_size, 'analysis_size': [width, height],
                       'conversion': 'EXIF orientation; Pillow RGB 8-bit; Lanczos thumbnail; BGR for OpenCV',
                       'color_limit': 'Analysis rendition; HDR/color fidelity is not evaluated.'},
            'faces': faces if unchanged else [], 'read_only': True, 'media_files_written': 0}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--manifest', type=Path)
    parser.add_argument('--models-manifest', type=Path)
    parser.add_argument('--output', type=Path)
    parser.add_argument('--count', type=int, default=60)
    parser.add_argument('--seed', type=int, default=20261202)
    parser.add_argument('--root-index', type=int)
    parser.add_argument('--timeout', type=int, default=45)
    parser.add_argument('--max-edge', type=int, default=1600)
    parser.add_argument('--score-threshold', type=float, default=0.9)
    parser.add_argument('--min-face-pixels', type=float, default=40)
    parser.add_argument('--min-sharpness', type=float, default=15)
    parser.add_argument('--cluster-threshold', type=float, default=0.6)
    parser.add_argument('--one-request', type=Path, help=argparse.SUPPRESS)
    args = parser.parse_args()
    if args.one_request:
        print(json.dumps(analyze_one(json.loads(args.one_request.read_text())), allow_nan=False))
        return
    if not all([args.manifest, args.models_manifest, args.output]):
        parser.error('--manifest, --models-manifest, --output are required')
    if args.count <= 0 or args.timeout <= 0 or args.max_edge <= 0 or not 0 < args.cluster_threshold <= 1:
        parser.error('count, timeout, max-edge must be positive; cluster threshold must be in (0, 1]')
    manifest = json.loads(args.manifest.read_text())
    models = json.loads(args.models_manifest.read_text())
    for name in ['yunet', 'sface']:
        model = models['models'][name]
        if sha256_file(model['path']) != model['sha256']:
            raise ValueError('Model hash mismatch: ' + name)
    args.output.mkdir(parents=True, exist_ok=True)
    (args.output/'records').mkdir(exist_ok=True)
    selected = select_samples(manifest['samples'], args.count, args.seed, args.root_index)
    parameters = {key: getattr(args, key) for key in ['max_edge', 'score_threshold', 'min_face_pixels', 'min_sharpness']}
    recipe = {'script_sha256': sha256_file(__file__), 'model_provenance': models, 'parameters': parameters}
    recipe_digest = hashlib.sha256(json.dumps(recipe, sort_keys=True).encode()).hexdigest()
    write_json(args.output/'samples.json', {'format': FORMAT, 'seed': args.seed, 'roots': manifest['roots'],
                                          'samples': selected, 'sampling': 'seeded format/group/year round robin from parent sample manifest'})
    records = []
    start = time.monotonic()
    for index, sample in enumerate(selected):
        source = Path(manifest['roots'][sample['root_index']]) / sample['relative_path']
        request = {'sample': sample, 'source': str(source), 'models': models['models'], **parameters}
        request_path = args.output/'current-request.json'
        write_json(request_path, request)
        record_path = args.output/'records'/(sample['id']+'.json')
        # Always re-read in this bounded sample audit. A production cache additionally
        # keys content digests, decoder versions and upstream artifacts independently.
        try:
            process = subprocess.run([sys.executable, str(Path(__file__).resolve()), '--one-request', str(request_path)],
                                     capture_output=True, text=True, timeout=args.timeout)
            if process.returncode:
                record = {'sample': sample, 'status': 'analysis_error', 'error': process.stderr[-2000:]}
            else:
                record = json.loads(process.stdout)
        except subprocess.TimeoutExpired:
            record = {'sample': sample, 'status': 'timeout', 'timeout_seconds': args.timeout}
        except json.JSONDecodeError:
            record = {'sample': sample, 'status': 'invalid_worker_json'}
        record['recipe_digest'] = recipe_digest
        write_json(record_path, record)
        records.append(record)
        print(json.dumps({'completed': index+1, 'total': len(selected), 'status': record['status'],
                          'faces': len(record.get('faces', []))}), flush=True)
    faces = [face for record in records for face in record.get('faces', [])]
    eligible = [face for face in faces if face['embedding_status'] == 'computed']
    clusters = cluster_candidates(eligible, args.cluster_threshold)
    write_json(args.output/'clusters.json', {'format': FORMAT, 'recipe_digest': recipe_digest,
        'algorithm': 'greedy_complete_link_cosine_same_image_cannot_link', 'threshold': args.cluster_threshold,
        'threshold_calibrated_on_this_library': False, 'identity_assertions': False, 'clusters': clusters})
    summary = {'format': FORMAT, 'created_at': datetime.now(timezone.utc).isoformat(),
               'sample_count': len(selected), 'seed': args.seed, 'elapsed_seconds': round(time.monotonic()-start, 2),
               'sample_formats': dict(Counter(sample['extension'] for sample in selected)),
               'status_counts': dict(Counter(record['status'] for record in records)),
               'decoded_formats': dict(Counter(record['sample']['extension'] for record in records if record['status'] == 'ok')),
               'face_count': len(faces), 'images_with_faces': sum(bool(record.get('faces')) for record in records),
               'embedding_count': len(eligible), 'quality_rejected_count': sum(face['embedding_status'] == 'quality_rejected' for face in faces),
               'candidate_group_count': sum(len(group['members']) > 1 for group in clusters),
               'grouped_face_count': sum(len(group['members']) for group in clusters if len(group['members']) > 1),
               'singleton_count': sum(len(group['members']) == 1 for group in clusters),
               'recipe': recipe, 'recipe_digest': recipe_digest, 'cluster_threshold': args.cluster_threshold,
               'all_successful_input_metadata_unchanged': all(record.get('input_metadata_unchanged') for record in records if record['status'] == 'ok'),
               'limits': ['Sample only, not a library census or identity accuracy evaluation.',
                          'Candidates require human merge/split/label; no confirmed identities or person count.',
                          'Growth, pose, blur, relatives, occlusion and lighting can split or merge candidates.',
                          'No video frames or face tracking were included.',
                          'No demographics, names, sensitive attributes, or GPS are inferred.',
                          'Originals were only read; no image/crop/thumbnail files were written.']}
    write_json(args.output/'summary.json', summary)
    print(json.dumps({key: value for key, value in summary.items() if key not in {'recipe', 'limits'}}, ensure_ascii=False))


if __name__ == '__main__':
    main()
