#!/usr/bin/env python3
"""Freeze a stratified private sample, read metadata, and render NAS-only covers.

No content understanding, face recognition, embeddings, models, source writes or
media transfer. Run in a persistent tmux session. Every source read is bounded.
Resume keeps the frozen sample and all failures; --retry-failed retries those IDs.
"""
import argparse
from collections import Counter, defaultdict
from concurrent.futures import ThreadPoolExecutor, as_completed
from datetime import datetime, timezone
import fcntl
import hashlib
import importlib.util
import json
import math
import os
from pathlib import Path
import random
import re
import subprocess
import sys
import time

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location('metadata_audit', HERE / 'audit-media-metadata.py')
audit = importlib.util.module_from_spec(spec); spec.loader.exec_module(audit)
IMAGE = audit.IMAGE
VIDEO = audit.VIDEO - {'.lrf'}
EXCLUDED = {'videocut', 'xmediahub', 'proxy', 'proxies', 'thumbnail', 'thumbnails', 'previews', 'cache', 'caches', 'derivatives', 'derived', 'exports', 'output', 'outputs', '$recycle.bin', 'recycle'}


def now(): return datetime.now(timezone.utc).isoformat()
def load(path): return json.loads(Path(path).read_text())
def save(path, obj): audit.save(path, obj)
def emit(**event): print(json.dumps(event, ensure_ascii=False), flush=True)


def scan_one(path):
    files, skipped = [], Counter()
    with os.scandir(path) as entries:
        for e in entries:
            if e.name.startswith(('.', '#', '@')) or e.name.lower() in EXCLUDED:
                skipped['hidden_or_output_name'] += 1; continue
            if e.is_symlink(): skipped['symlink'] += 1; continue
            if e.is_dir(follow_symlinks=False): files.append({'name': e.name, 'directory': True}); continue
            extension = Path(e.name).suffix.lower()
            if extension not in IMAGE | VIDEO:
                skipped['lrf_proxy' if extension == '.lrf' else 'unsupported_extension'] += 1; continue
            info = e.stat(follow_symlinks=False)
            files.append({'name': e.name, 'directory': False, 'byteSize': info.st_size, 'mtimeNS': info.st_mtime_ns})
    return {'entries': sorted(files, key=lambda x: x['name']), 'skipped': dict(skipped)}


def inventory(roots, output, timeout):
    path = output / 'inventory.json'
    if path.exists():
        state = load(path)
        if state['roots'] != roots: raise ValueError('Existing inventory roots differ')
        if state.get('completed'): return state
    else:
        state = {'roots': roots, 'pending': [[r['id'], ''] for r in roots], 'files': [], 'errors': [], 'directoriesScanned': 0, 'skipped': {}}
    byid = {r['id']: r for r in roots}
    while state['pending']:
        sid, relative = state['pending'][0]
        result = audit.bounded([sys.executable, str(Path(__file__).resolve()), '--scan-one', str(Path(byid[sid]['macPath']) / relative)], timeout)
        if result['status'] == 'ok':
            found = json.loads(result['stdout'])
            state['skipped'] = dict(Counter(state['skipped']) + Counter(found['skipped']))
            for f in found['entries']:
                relative_path = str(Path(relative) / f['name'])
                if f['directory']: state['pending'].append([sid, relative_path]); continue
                parts = Path(relative_path).parts
                ext = Path(relative_path).suffix.lower()
                year = next((p[:4] for p in parts[:-1] if re.match(r'^(19|20)\d{2}(?:\D|\d|$)', p)), 'unknown')
                record = {'id': hashlib.sha256((sid+'\0'+relative_path).encode()).hexdigest()[:24], 'sourceID': sid,
                    'relativePath': relative_path, 'filename': f['name'], 'kind': 'image' if ext in IMAGE else 'video',
                    'byteSize': f['byteSize'], 'format': ext[1:].upper(), 'inventoryMtimeNS': f['mtimeNS'],
                    'directoryGroup': parts[0] if len(parts)>1 else '(root)', 'directoryYearStratum': year}
                state['files'].append(record)
        else: state['errors'].append({'sourceID': sid, 'relativePath': relative, 'error': result['status']})
        state['pending'].pop(0); state['directoriesScanned'] += 1
        save(path, state)
        if state['directoriesScanned'] % 20 == 0: emit(stage='inventory', directories=state['directoriesScanned'], candidates=len(state['files']), pending=len(state['pending']))
    state.update(completed=True, completeWithoutErrors=not state['errors'], completedAt=now())
    save(path, state)
    return state


def stratum(item): return '|'.join(str(item[k]) for k in ['sourceID', 'kind', 'format', 'directoryGroup', 'directoryYearStratum'])


def select(items, count, seed):
    buckets = defaultdict(list)
    for item in sorted(items, key=lambda x:x['id']): buckets[stratum(item)].append(item)
    rng = random.Random(seed)
    for bucket in buckets.values(): rng.shuffle(bucket)
    keys = sorted(buckets, key=lambda k: (len(buckets[k]), k))
    result = []
    while keys and len(result) < count:
        remaining = []
        for key in keys:
            if len(result) >= count: break
            result.append(dict(buckets[key].pop()))
            if buckets[key]: remaining.append(key)
        keys = remaining
    return result


def number(value):
    if isinstance(value, bool): return None
    try:
        n = float(value)
        return n if math.isfinite(n) else None
    except (TypeError, ValueError): return None


def parse_time(raw, tag):
    text = str(raw)
    m = re.fullmatch(r'(\d{4})[:-](\d{2})[:-](\d{2})(?:[ T](\d{2}):(\d{2}):(\d{2})(\.\d+)?)?(Z|[+-]\d{2}:?\d{2})?', text)
    if not m: return None
    y, mo, d, h, mi, s, fraction, zone = m.groups()
    try: datetime(int(y),int(mo),int(d),int(h or 0),int(mi or 0),int(s or 0))
    except ValueError: return None
    if text.startswith(('1904:01:01', '1970:01:01', '1904-01-01', '1970-01-01')): return None
    value = {'raw': text, 'sourceTag':tag, 'localDate':f'{y}-{mo}-{d}', 'timezoneStatus':'unknown', 'precision':'subsecond' if fraction else 'second' if h else 'day'}
    if h: value['localDateTime'] = f'{y}-{mo}-{d}T{h}:{mi}:{s}{fraction or ""}'
    if zone:
        offset = 0 if zone == 'Z' else (1 if zone[0]=='+' else -1)*(int(zone[1:3])*60+int(zone[-2:]))
        if abs(offset)>840 or (zone!='Z' and int(zone[-2:])>=60): return None
        value.update(timezoneStatus='known_offset', offsetMinutes=offset)
    return value


def project_metadata(record):
    raw = record.get('raw_exiftool', {})
    out = {'captureTime':None, 'location':None}
    candidates = sorted(record.get('normalized',{}).get('time_candidates', []), key=lambda x:x.get('capture_candidate_priority') or 999)
    for candidate in candidates:
        if candidate.get('capture_candidate_priority') is None or candidate['role'] in {'gps_clock','content_creation_component'}: continue
        parsed = parse_time(candidate['value'], candidate['tag'])
        if not parsed: continue
        if parsed['timezoneStatus']=='unknown' and candidate['tag'].split(':')[-1]=='DateTimeOriginal':
            offset = raw.get('ExifIFD:OffsetTimeOriginal')
            if isinstance(offset,str):
                zoned = parse_time(str(candidate['value'])+offset, candidate['tag'])
                if zoned: parsed = {**zoned,'raw':str(candidate['value']),'offsetSourceTag':'ExifIFD:OffsetTimeOriginal'}
        parsed['clockRole'] = candidate['role']
        parsed['selectionStatus'] = 'preferred_embedded_candidate_not_user_confirmed'
        out['captureTime'] = parsed; break
    # ExifTool Composite signed degrees incorporates the source hemisphere refs.
    lat, lon = number(raw.get('Composite:GPSLatitude')), number(raw.get('Composite:GPSLongitude'))
    if lat is not None and lon is not None and -90<=lat<=90 and -180<=lon<=180:
        location = {'latitude':lat, 'longitude':lon, 'sourceTag':'Composite:GPSLatitude/Longitude'}
        for tag,key in [('Composite:GPSAltitude','altitudeM'),('GPS:GPSHPositioningError','accuracyM')]:
            n = number(raw.get(tag))
            if n is not None: location[key] = n
        datum = raw.get('GPS:GPSMapDatum')
        if isinstance(datum,str) and datum.strip(): location['datum'] = datum
        out['location'] = location
    for key,tags in [('width',['ExifIFD:ExifImageWidth','File:ImageWidth','PNG:ImageWidth','IFD0:ImageWidth','QuickTime:ImageWidth','Track1:ImageWidth']),('height',['ExifIFD:ExifImageHeight','File:ImageHeight','PNG:ImageHeight','IFD0:ImageHeight','QuickTime:ImageHeight','Track1:ImageHeight'])]:
        for tag in tags:
            n = number(raw.get(tag))
            if n is not None and n>0: out[key] = int(n); break
    probe = record.get('raw_ffprobe',{})
    streams = [s for s in probe.get('streams',[]) if s.get('codec_type')=='video' and not s.get('disposition',{}).get('attached_pic')]
    if streams:
        out.update(width=streams[0].get('width'),height=streams[0].get('height'))
    duration = number(probe.get('format',{}).get('duration'))
    if duration is not None and duration>=0: out['durationSeconds'] = duration
    return out


def process(item, roots, output, args):
    target = output / 'item-results' / (item['id']+'.json')
    if target.exists():
        cached=load(target)
        if not args.retry_failed or (cached['metadataStatus']=='completed' and cached['thumbnailStatus']=='completed'): return cached
    source_index = next(i for i,r in enumerate(roots) if r['id']==item['sourceID'])
    source = Path(roots[source_index]['macPath']) / item['relativePath']
    audititem = {'id':item['id'],'root_index':source_index,'relative_path':item['relativePath'],'extension':'.'+item['format'].lower()}
    result = dict(item); result.update(metadataStatus='failed',thumbnailStatus='pending',captureTime=None,location=None)
    try:
        record = audit.extract(audititem,[Path(r['macPath']) for r in roots],output,args.exiftool,args.ffprobe,args.timeout)
        failures = [k+':'+v['status'] for k,v in record['tools'].items() if v['status']!='ok']
        if not record.get('input_metadata_unchanged'): failures.append('source_stat_changed_or_unavailable')
        result.update(project_metadata(record),metadataStatus='partial' if failures else 'completed',rawMetadataPath=str(output/'records'/(item['id']+'.json')))
        if record['input_stat_after'].get('status')=='ok': result['byteSize']=record['input_stat_after']['value']['size']
        if failures: result['error']=';'.join(failures)
        thumb = Path(args.thumbnail_directory) / (item['id']+'.jpg')
        thumbproof = output/'thumbnail-records'/(item['id']+'.json')
        # Existing verified output is resumable; never overwrite an unrecognized file.
        if thumbproof.exists() and load(thumbproof).get('status')=='completed':
            prior=load(thumbproof)
            if prior.get('sourceStat')==record['input_stat_after'].get('value') and audit.bounded([sys.executable,'-c','import os,sys; assert os.path.isfile(sys.argv[1])',str(thumb)],args.timeout)['status']=='ok':
                result.update(thumbnailPath=str(thumb),thumbnailStatus='completed'); save(target,result); return result
        if item['kind']=='image':
            run = audit.bounded([args.thumbnail_tool,str(source),str(thumb),roots[source_index]['macPath']],args.thumbnail_timeout)
            proof = json.loads(run['stdout']) if run['status']=='ok' else {'status':run['status'],'error':run.get('stderr','')}
        else:
            seconds=min(1.0,(result.get('durationSeconds') or 0)/4)
            run = audit.bounded([args.ffmpeg,'-v','error','-nostdin','-n','-hwaccel','none','-ss',str(seconds),'-i',str(source),'-map','0:v:0','-frames:v','1','-vf','scale=768:768:force_original_aspect_ratio=decrease','-q:v','3','-threads','1',str(thumb)],args.thumbnail_timeout)
            proof = {'status':'completed' if run['status']=='ok' else run['status'],'error':run.get('stderr',''),'path':str(thumb),'recipe':'ffmpeg-software-decode-one-frame-jpeg768-v1','requestedFrameSeconds':seconds}
        after = audit.source_stat(source,args.timeout)
        proof['sourceStat']=record['input_stat_after'].get('value')
        proof['sourceStatUnchanged']=after.get('status')=='ok' and after.get('value')==record['input_stat_after'].get('value')
        if not proof['sourceStatUnchanged']: proof['status']='source_changed_or_unavailable'
        save(thumbproof,proof)
        result['thumbnailStatus']=proof['status']
        if proof['status']=='completed': result['thumbnailPath']=str(thumb)
        else: result['error']=';'.join(filter(None,[result.get('error'),'thumbnail:'+proof['status'],proof.get('error')]))
    except Exception as error: result['error']=type(error).__name__+':'+str(error)
    result['processedAt']=now(); save(target,result)
    return result


def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('--scan-one',help=argparse.SUPPRESS)
    p.add_argument('--root',action='append',default=[],help='id=absolute-path')
    p.add_argument('--output',type=Path); p.add_argument('--thumbnail-directory')
    p.add_argument('--thumbnail-tool'); p.add_argument('--exiftool',default='exiftool');p.add_argument('--ffprobe',default='ffprobe');p.add_argument('--ffmpeg',default='ffmpeg')
    p.add_argument('--count',type=int,default=500);p.add_argument('--seed',default='media-space-20261202-v1');p.add_argument('--experiment-id',default='media-space-500-20261202')
    p.add_argument('--workers',type=int,default=2);p.add_argument('--timeout',type=float,default=30);p.add_argument('--directory-timeout',type=float,default=15);p.add_argument('--thumbnail-timeout',type=float,default=45)
    p.add_argument('--inventory-only',action='store_true');p.add_argument('--retry-failed',action='store_true')
    args=p.parse_args()
    if args.scan_one: print(json.dumps(scan_one(args.scan_one),ensure_ascii=False));return
    if not args.root or not args.output or not args.thumbnail_directory or not args.thumbnail_tool: p.error('roots, output, thumbnail-directory and thumbnail-tool required')
    if not 1<=args.workers<=2 or args.count<1:p.error('workers must be 1–2; count positive')
    roots=[]
    for value in args.root:
        sid,path=value.split('=',1)
        if not re.fullmatch(r'[a-zA-Z0-9_-]+',sid):p.error('invalid source id')
        roots.append({'id':sid,'label':Path(path).name,'macPath':str(Path(path).absolute())})
    output=args.output.resolve();output.mkdir(parents=True,exist_ok=True,mode=0o700)
    if any(output.is_relative_to(Path(r['macPath'])) for r in roots):p.error('metadata output must be off source roots')
    lock=open(output/'run.lock','a');fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
    for name in ['records','item-results','thumbnail-records']:(output/name).mkdir(exist_ok=True,mode=0o700)
    frozen=output/'frozen-sample.json'
    if frozen.exists():
        base=load(frozen)
        if (base['roots']!=roots or base['sampleSeed']!=args.seed or base['requestedCount']!=args.count
            or base['experimentID']!=args.experiment_id or base.get('thumbnailRoots')!=[str(Path(args.thumbnail_directory).absolute())]):raise ValueError('Frozen sample parameters differ')
    else:
        inv=inventory(roots,output,args.directory_timeout)
        samples=select(inv['files'],args.count,args.seed)
        for item in samples:item.update(metadataStatus='pending',thumbnailStatus='pending',captureTime=None,location=None)
        base={'schemaVersion':1,'experimentID':args.experiment_id,'createdAt':now(),'sampleSeed':args.seed,'requestedCount':args.count,'candidateCount':len(inv['files']),'roots':roots,'thumbnailRoots':[str(Path(args.thumbnail_directory).absolute())],'items':samples,
          'sampling':{'method':'seeded shuffled strata; rare strata first then round robin; not uniform whole-library random',
          'stratumFields':['sourceID','kind','format','directoryGroup','directoryYearStratum'],'candidateStrata':dict(Counter(stratum(i) for i in inv['files'])),'sampleStrata':dict(Counter(stratum(i) for i in samples)),
          'inventoryErrors':inv['errors'],'exclusions':sorted(EXCLUDED)+['dot/hash/at names','symlinks','.LRF'],'skipped':inv['skipped'],'failureReplacement':False,'directoryDatesAreNotCaptureTime':True}}
        save(frozen,base)
    manifest=output/'manifest.json'
    if not manifest.exists():save(manifest,base)
    emit(stage='frozen',candidateCount=base['candidateCount'],sampleCount=len(base['items']),manifest=str(manifest),formats=dict(Counter(i['format'] for i in base['items'])),sources=dict(Counter(i['sourceID'] for i in base['items'])))
    if args.inventory_only:return
    # A bounded subprocess must confirm the actual SMB mount before any derivative write.
    check=audit.bounded([args.thumbnail_tool,'--prepare-output',args.thumbnail_directory],args.timeout)
    if check['status']!='ok':raise ValueError('NAS isolated output check failed: '+str(check))
    base['toolVersions']={'exiftool':audit.bounded([args.exiftool,'-ver'],10),'ffprobe':audit.bounded([args.ffprobe,'-version'],10),'thumbnailRecipe':'imageio-srgb-or-ffmpeg-software-frame-v1','os':audit.bounded(['sw_vers'],10)}
    started=time.monotonic(); results={};items=base['items']
    with ThreadPoolExecutor(max_workers=args.workers) as pool:
        tasks=[pool.submit(process,item,roots,output,args) for item in items]
        for task in as_completed(tasks):
            result=task.result();results[result['id']]=result
            current={**base,'updatedAt':now(),'items':[results.get(i['id'],i) for i in items]}
            save(manifest,current)
            if len(results)%10==0 or len(results)==len(items):
                summary={'stage':'processing','completed':len(results),'total':len(items),'elapsedSeconds':round(time.monotonic()-started,1),
                    'metadata':dict(Counter(i['metadataStatus'] for i in results.values())),'thumbnails':dict(Counter(i['thumbnailStatus'] for i in results.values())),
                    'withLocation':sum(i.get('location') is not None for i in results.values()),'withCaptureTime':sum(i.get('captureTime') is not None for i in results.values())}
                save(output/'progress.json',summary);emit(**summary)
    current['completedAt']=now();save(manifest,current)


if __name__=='__main__':main()
