#!/usr/bin/env python3
"""Read-only, resumable, stratified metadata audit. Keep the output directory private.

No media is copied, decoded into files, or changed. Directory enumeration and every
extractor run in separate bounded subprocesses so an unresponsive NAS cannot hang
the orchestration process. Missing tags are not interpreted as negative findings.
"""
import argparse
from collections import Counter, defaultdict
from concurrent.futures import ThreadPoolExecutor, as_completed
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import random
import re
import stat
import subprocess
import sys
import time

IMAGE = {'.heic', '.heif', '.jpg', '.jpeg', '.png', '.tif', '.tiff', '.webp', '.gif', '.dng', '.avif', '.bmp'}
VIDEO = {'.mov', '.mp4', '.m4v', '.avi', '.mkv', '.3gp', '.mts', '.m2ts', '.lrf'}
AUDIO = {'.m4a', '.mp3', '.wav', '.aac', '.flac', '.aiff'}
SIDECAR = {'.aae', '.xmp', '.srt'}
EXTENSIONS = IMAGE | VIDEO | AUDIO | SIDECAR
FORMAT = 'xmediahub.metadata-audit.v1'


def save(path, value):
    path = Path(path)
    temp = path.with_suffix(path.suffix + '.tmp')
    temp.write_text(json.dumps(value, ensure_ascii=False, indent=2, allow_nan=False) + '\n')
    os.chmod(temp, 0o600)
    temp.replace(path)


def bounded(command, timeout):
    start = time.monotonic()
    try:
        run = subprocess.run(command, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=timeout)
        return {'status': 'ok' if run.returncode == 0 else 'extractor_error',
                'returncode': run.returncode, 'elapsed_seconds': round(time.monotonic()-start, 3),
                'stdout': run.stdout, 'stderr': run.stderr[-10000:]}
    except subprocess.TimeoutExpired:
        return {'status': 'timeout', 'elapsed_seconds': round(time.monotonic()-start, 3)}
    except OSError as error:
        return {'status': 'tool_unavailable', 'elapsed_seconds': round(time.monotonic()-start, 3), 'stderr': str(error)}


def scan_one(path):
    # Do not follow symlinks or index recycle bins, temporary backup trees, or dotfiles.
    items = []
    with os.scandir(path) as entries:
        for e in entries:
            if e.name.startswith(('.', '#', '@')):
                continue
            if e.is_symlink():
                continue
            if e.is_dir(follow_symlinks=False):
                items.append({'name': e.name, 'directory': True})
            elif Path(e.name).suffix.lower() in EXTENSIONS:
                items.append({'name': e.name, 'directory': False})
    return sorted(items, key=lambda x: x['name'])


def inventory(roots, output, timeout):
    path = output / 'inventory.json'
    if path.exists():
        old = json.loads(path.read_text())
        if old.get('roots') == [str(p) for p in roots] and old.get('completed'):
            return old
    state_path = output / 'inventory-progress.json'
    state = {'roots': [str(p) for p in roots], 'pending': [[i, ''] for i in range(len(roots))], 'files': [], 'errors': [], 'directories_scanned': 0}
    if state_path.exists():
        previous = json.loads(state_path.read_text())
        if previous.get('roots') == state['roots']:
            state = previous
    while state['pending']:
        index, relative = state['pending'][0]
        result = bounded([sys.executable, str(Path(__file__).resolve()), '--scan-one', str(roots[index] / relative)], timeout)
        if result['status'] == 'ok':
            for item in json.loads(result['stdout']):
                child = str(Path(relative) / item['name'])
                if item['directory']:
                    state['pending'].append([index, child])
                else:
                    suffix = Path(child).suffix.lower()
                    parts = Path(child).parts
                    # Directory year is a sampling stratum, never a capture-time claim.
                    year = next((x for x in parts[:-1] if re.fullmatch(r'(19|20)\d{2}', x)), 'unknown-year')
                    group = parts[0] if len(parts) > 1 else 'root-files'
                    identifier = hashlib.sha256((str(roots[index]) + '\0' + child).encode()).hexdigest()[:24]
                    state['files'].append({'id': identifier, 'root_index': index, 'relative_path': child,
                                           'extension': suffix, 'directory_group': group, 'directory_year': year})
        else:
            state['errors'].append({'root_index': index, 'relative_path': relative, 'error': result['status']})
        state['pending'].pop(0)
        state['directories_scanned'] += 1
        save(state_path, state)
        if state['directories_scanned'] % 20 == 0:
            print(json.dumps({'stage': 'inventory', 'directories': state['directories_scanned'], 'files': len(state['files']), 'pending': len(state['pending'])}), flush=True)
    state['completed'] = True
    state['complete_without_errors'] = not state['errors']
    save(path, state)
    return state


def select_samples(records, count, seed):
    buckets = defaultdict(list)
    for item in sorted(records, key=lambda x: x['id']):
        buckets[(item['root_index'], item['directory_group'], item['extension'], item['directory_year'])].append(item)
    rng = random.Random(seed)
    for items in buckets.values():
        rng.shuffle(items)
    # Rare format/source/year strata go first; then round-robin until the target count.
    keys = sorted(buckets, key=lambda k: (len(buckets[k]), k))
    selected = []
    while keys and len(selected) < count:
        next_keys = []
        for key in keys:
            if len(selected) == count:
                break
            selected.append(buckets[key].pop())
            if buckets[key]:
                next_keys.append(key)
        keys = next_keys
    return selected


def candidates(raw, predicate):
    return [{'tag': key, 'value': value} for key, value in raw.items() if predicate(key.split(':')[-1])]


def source_stat(path, timeout):
    command = [sys.executable, '-c',
               'import os,sys,json; s=os.stat(sys.argv[1],follow_symlinks=False); '
               'print(json.dumps(dict(size=s.st_size,mtime_ns=s.st_mtime_ns,device=s.st_dev,inode=s.st_ino)))', str(path)]
    result = bounded(command, timeout)
    if result['status'] == 'ok':
        result['value'] = json.loads(result.pop('stdout'))
    return result


def fingerprint_one(path):
    descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC)
    with os.fdopen(descriptor, 'rb', buffering=0) as handle:
        before = os.fstat(handle.fileno())
        if not stat.S_ISREG(before.st_mode): raise ValueError('Not a regular file')
        digest = hashlib.sha256(f'{before.st_size}:{before.st_mtime_ns}'.encode())
        digest.update(handle.read(65536))
        if before.st_size > 65536:
            handle.seek(before.st_size - 65536)
            digest.update(handle.read(65536))
        after = os.fstat(handle.fileno())
        def sig(s): return {'size':s.st_size,'mtime_ns':s.st_mtime_ns,'device':s.st_dev,'inode':s.st_ino}
        if sig(before) != sig(after): raise ValueError('Source changed while reading')
        return {'fingerprint':digest.hexdigest(), 'method':'sha256-size-mtime_ns-head_tail_64KiB',
                'is_full_content_hash':False, 'stat':sig(after)}


def add_fingerprint(item, roots, output, timeout):
    path = output / 'records' / (item['id'] + '.json')
    record = json.loads(path.read_text())
    result = bounded([sys.executable,str(Path(__file__).resolve()),'--fingerprint-one',str(roots[item['root_index']] / item['relative_path'])], timeout)
    if result['status'] == 'ok':
        payload = json.loads(result.pop('stdout'))
        record['input_fingerprint'] = payload['fingerprint']
        record['fingerprint_method'] = payload['method']
        record['fingerprint_is_full_content_hash'] = False
        result['matches_metadata_stat'] = payload['stat'] == record.get('input_stat_after', {}).get('value')
        record['fingerprint_stat'] = payload['stat']
    record['fingerprint_check'] = result
    save(path,record)
    return record


def time_candidate(tag, value):
    """Separate capture candidates from filesystem, profile and editing clocks."""
    group, name = tag.split(':')[0], tag.split(':')[-1]
    role, priority = 'embedded_other', None
    if group in {'System','MacOS'} or name.startswith(('File','MDItem')):
        role = 'filesystem_or_index'
    elif group.startswith('ICC') or name == 'ProfileDateTime':
        role = 'color_profile'
    elif name.startswith(('OffsetTime','TimeZone')):
        role = 'timezone_hint'
    elif name == 'SubSecDateTimeOriginal':
        role, priority = 'capture_composite', 5
    elif name == 'DateTimeOriginal':
        role, priority = 'capture_wall_clock', 10
    elif group == 'Keys' and name == 'CreationDate':
        role, priority = 'capture_container_metadata', 15
    elif name in {'GPSDateTime','GPSDateStamp','GPSTimeStamp'}:
        role, priority = 'gps_clock', 20
    elif group == 'IPTC' and name in {'DateCreated','TimeCreated'}:
        role, priority = 'content_creation_component', 25
    elif (group == 'ExifIFD' and name == 'CreateDate') or name in {'SubSecCreateDate','DateTimeDigitized'}:
        role, priority = 'digitized_clock', 30
    elif name in {'CreateDate','TrackCreateDate','MediaCreateDate'} and (group == 'QuickTime' or group.startswith(('Track','Media'))):
        role, priority = 'container_created', 40
    elif 'Modify' in name or 'Modified' in name:
        role = 'modified_clock'
    text = str(value)
    zone = 'explicit_offset' if re.search(r'([+-]\d{2}:?\d{2}|Z)$',text) else 'unspecified'
    if role == 'gps_clock': zone = 'gps_utc_by_specification'
    result = {'tag':tag, 'value':value, 'role':role, 'timezone_status':zone,
              'capture_candidate_priority':priority, 'canonical_selected':False}
    if re.match(r'^(0000[:\-]00[:\-]00|1904[:\-]01[:\-]01|1970[:\-]01[:\-]01)',text):
        result['possible_placeholder_or_epoch'] = True
    return result


def normalize(raw, probe):
    # Evidence candidates deliberately retain disagreement and unknown time zones.
    dates = candidates(raw, lambda k: bool(re.search(r'Date|TimeOriginal|TimeDigitized|TimeCreated|TimeStamp|OffsetTime|TimeZone', k))
                       and k not in {'FileAccessDate', 'FileInodeChangeDate'})
    dates = [time_candidate(item['tag'], item['value']) for item in dates]
    return {
        'time_candidates': dates,
        'location_candidates': candidates(raw, lambda k: k.startswith('GPS') or k in {'Location', 'LocationName', 'LocationInformation', 'City', 'Country', 'Province-State'}),
        'device_candidates': candidates(raw, lambda k: k in {'Make', 'Model', 'LensMake', 'LensModel', 'LensID', 'SerialNumber', 'CameraSerialNumber', 'Software', 'HostComputer'}),
        'capture_candidates': candidates(raw, lambda k: bool(re.search(r'Exposure|Aperture|FNumber|ISO|Shutter|Focal|Flash|WhiteBalance|Focus|Metering|SubjectArea|SubjectDistance|AFMeasuredDepth', k))),
        'relationship_candidates': candidates(raw, lambda k: bool(re.search(r'ContentIdentifier|AssetIdentifier|MediaGroup|Burst|ImageUniqueID|LivePhoto|StillImageTime|OriginalFile', k))),
        'auxiliary_candidates': candidates(raw, lambda k: bool(re.search(r'DepthData|Disparity|Auxiliary|GainMap|HDR|JUMBF|C2PA|Semantic', k))),
        'color_candidates': candidates(raw, lambda k: bool(re.search(r'Color|Colour|Profile|Gamma|Primaries|Transfer|BitDepth|BitsPer', k))),
        'orientation_candidates': candidates(raw, lambda k: bool(re.search(r'Orientation|Rotation|MatrixStructure|Mirror', k))),
        'streams': probe.get('streams', []),
        'format': probe.get('format'),
        'chapters': probe.get('chapters', []),
        'notes': ['No timezone or place name is inferred.', 'A missing tag means not extracted, not a negative finding.',
                  'Directory years are sampling strata only.', 'Content identifiers require validation before pairing Live Photos.']}


def renormalize(item, output):
    path = output / 'records' / (item['id'] + '.json')
    record = json.loads(path.read_text())
    record['normalized'] = normalize(record.get('raw_exiftool', {}), record.get('raw_ffprobe', {}))
    save(path, record)
    return record


def extract(item, roots, output, exiftool, ffprobe, timeout):
    target = output / 'records' / (item['id'] + '.json')
    source = roots[item['root_index']] / item['relative_path']
    before = source_stat(source, timeout)
    if target.exists():
        # This is an audit checkpoint, not a production cache: input identity must be revalidated
        # for an incrementally maintained library. Resume uses the fixed saved sample manifest.
        cached = json.loads(target.read_text())
        if before.get('status') == 'ok' and cached.get('input_stat_after', {}).get('value') == before.get('value'):
            return cached
    result = {'format': FORMAT, 'sample': item, 'source_path': str(source), 'read_only': True,
              'input_stat_before': before, 'tools': {}}
    exif = bounded([exiftool, '-json', '-G1:4', '-a', '-s', '-n', '-struct', '-api', 'RequestAll=3', '-api', 'QuickTimeUTC=0', str(source)], timeout)
    text = exif.pop('stdout', '')
    try:
        result['raw_exiftool'] = json.loads(text)[0] if text else {}
    except (ValueError, IndexError):
        result['raw_exiftool'] = {}; exif['status'] = 'invalid_json'
    result['tools']['exiftool'] = exif
    if item['extension'] in VIDEO | AUDIO:
        ff = bounded([ffprobe, '-v', 'error', '-show_format', '-show_streams', '-show_chapters', '-of', 'json', str(source)], timeout)
        text = ff.pop('stdout', '')
        try:
            result['raw_ffprobe'] = json.loads(text) if text else {}
        except ValueError:
            result['raw_ffprobe'] = {}; ff['status'] = 'invalid_json'
        result['tools']['ffprobe'] = ff
    result['normalized'] = normalize(result['raw_exiftool'], result.get('raw_ffprobe', {}))
    result['input_stat_after'] = source_stat(source, timeout)
    result['input_metadata_unchanged'] = (before.get('status') == 'ok' and result['input_stat_after'].get('status') == 'ok'
                                        and before.get('value') == result['input_stat_after'].get('value'))
    save(target, result)
    return result


def summarize(manifest, results):
    fields = Counter(); formats = defaultdict(Counter); types = defaultdict(Counter); normalized = Counter(); errors = Counter(); devices = Counter()
    for record in results:
        ext = record['sample']['extension']
        formats[ext]['sample_count'] += 1
        for name, run in record['tools'].items():
            formats[ext][name + '_' + run['status']] += 1
            if run['status'] != 'ok': errors[name + ':' + run['status']] += 1
        for key, value in record.get('raw_exiftool', {}).items():
            fields[key] += 1
            types[key][type(value).__name__] += 1
        for key, value in record['normalized'].items():
            if value and key not in {'notes'}: normalized[key] += 1
        models = {str(item['value']) for item in record['normalized']['device_candidates'] if item['tag'].split(':')[-1] == 'Model'}
        devices.update(models)
    return {'format': FORMAT, 'sample_count': len(results), 'requested_samples': len(manifest['samples']), 'seed': manifest['seed'],
            'formats': {k:dict(v) for k,v in formats.items()}, 'extractor_errors': dict(errors),
            'normalized_nonempty_counts': dict(normalized), 'device_models': dict(devices),
            'unique_raw_tag_keys': len(fields), 'raw_tag_occurrence': dict(fields), 'raw_tag_types': {k:dict(v) for k,v in types.items()}}


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--root', action='append', default=[])
    p.add_argument('--output', type=Path)
    p.add_argument('--samples', type=int, default=240)
    p.add_argument('--seed', type=int, default=20261202)
    p.add_argument('--directory-timeout', type=float, default=12)
    p.add_argument('--timeout', type=float, default=30)
    p.add_argument('--workers', type=int, default=3)
    p.add_argument('--exiftool', default='exiftool')
    p.add_argument('--ffprobe', default='ffprobe')
    p.add_argument('--inventory-only', action='store_true')
    p.add_argument('--fingerprints-only', action='store_true', help='Attach bounded, read-only app-compatible fast version checks to existing records')
    p.add_argument('--normalize-only', action='store_true', help='Rebuild normalized candidates from saved raw metadata without reopening media')
    p.add_argument('--scan-one', help=argparse.SUPPRESS)
    p.add_argument('--fingerprint-one', help=argparse.SUPPRESS)
    args = p.parse_args()
    if args.scan_one:
        print(json.dumps(scan_one(args.scan_one), ensure_ascii=False)); return
    if args.fingerprint_one:
        print(json.dumps(fingerprint_one(args.fingerprint_one), ensure_ascii=False)); return
    if not args.root or not args.output: p.error('--root and --output are required')
    roots = [Path(x).resolve() for x in args.root]
    output = args.output.resolve()
    if any(output.is_relative_to(root) or root.is_relative_to(output) for root in roots):
        p.error('output must be separate from source roots')
    if args.samples < 1 or not 1 <= args.workers <= 8: p.error('invalid sample count or workers')
    output.mkdir(parents=True, exist_ok=True, mode=0o700)
    (output / 'records').mkdir(exist_ok=True, mode=0o700)
    inv = inventory(roots, output, args.directory_timeout)
    samples = select_samples(inv['files'], args.samples, args.seed)
    manifest = {'format': FORMAT, 'created_at': datetime.now(timezone.utc).isoformat(), 'roots': [str(p) for p in roots],
                'seed': args.seed, 'sampling': 'seeded, round-robin by source/directory-group/extension/directory-year, rare strata first',
                'inventory_count': len(inv['files']), 'inventory_errors': inv['errors'], 'samples': samples}
    save(output / 'samples.json', manifest)
    print(json.dumps({'stage':'selected','inventory_count':len(inv['files']),'sample_count':len(samples)}), flush=True)
    if args.inventory_only: return
    if not args.fingerprints_only and not args.normalize_only:
        save(output / 'tool-versions.json', {'exiftool': bounded([args.exiftool,'-ver'],10), 'ffprobe':bounded([args.ffprobe,'-version'],10)})
    results = []
    with ThreadPoolExecutor(max_workers=args.workers) as pool:
        tasks = ([pool.submit(renormalize,item,output) for item in samples] if args.normalize_only else
                 [pool.submit(add_fingerprint,item,roots,output,args.timeout) for item in samples] if args.fingerprints_only else
                 [pool.submit(extract, item, roots, output, args.exiftool, args.ffprobe, args.timeout) for item in samples])
        for task in as_completed(tasks):
            results.append(task.result())
            if len(results) % 10 == 0 or len(results) == len(samples):
                save(output / 'summary.json', summarize(manifest, results))
                print(json.dumps({'stage':'extract','complete':len(results),'total':len(samples)}),flush=True)


if __name__ == '__main__': main()
