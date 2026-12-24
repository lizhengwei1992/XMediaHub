#!/usr/bin/env python3
"""Convert private read-only audit JSON to a v3 isolated-library integration fixture.

Never opens source media, runs inference, or writes to an existing library. The input
JSON and output contain private paths, GPS and biometric evidence; keep --audit-root
ignored/private. Run the opt-in EnrichmentSampleIntegrationTests to verify the result.
Unproven time zones, guessed physical units and confirmed person identities are never
manufactured. A snapshot here is an audit library, not the user's live library.
"""
import argparse
from collections import Counter
from datetime import datetime, timedelta, timezone
import hashlib
import json
import math
import os
from pathlib import Path
import re

RECIPE = 'audit-evidence-to-enrichment-v3.1'
IMAGE = {'.jpg', '.jpeg', '.heic', '.heif', '.png', '.webp', '.tif', '.tiff', '.gif', '.dng', '.avif', '.bmp'}
AUDIO = {'.wav', '.mp3', '.m4a', '.aac', '.flac', '.aiff'}


def digest(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True, ensure_ascii=False, allow_nan=False, separators=(',', ':')).encode()).hexdigest()


def load(path):
    return json.loads(Path(path).read_text())


def number(value):
    if isinstance(value, bool): return None
    try:
        n = float(value)
        return n if math.isfinite(n) else None
    except (ValueError, TypeError): return None


def timestamp(raw):
    # Only explicit calendar dates, with optional explicit zone. No filename guesses.
    text = str(raw)
    match = re.fullmatch(r'(\d{4})[:-](\d{2})[:-](\d{2})(?:[ T](\d{2}):(\d{2}):(\d{2})(\.\d+)?)?(Z|[+-]\d{2}:?\d{2})?', text)
    if not match: return None
    year, month, day, h, m, s, frac, zone = match.groups()
    try: datetime(int(year), int(month), int(day), int(h or 0), int(m or 0), int(s or 0))
    except ValueError: return None
    local = f'{year}-{month}-{day}' + (f'T{h}:{m}:{s}{frac or ""}' if h else '')
    value = {'raw': text, 'local': local, 'timezoneStatus': 'unknown', 'precision': 'subsecond' if frac else 'second' if h else 'day'}
    if zone:
        offset = 0 if zone == 'Z' else (1 if zone[0] == '+' else -1) * (int(zone[1:3]) * 60 + int(zone[-2:]))
        if abs(offset) > 840 or (zone != 'Z' and int(zone[-2:]) >= 60): return None
        value.update(timezoneStatus='known_offset', offsetMinutes=offset)
        if h:
            micros = int(((frac or '.')[1:] + '000000')[:6])
            parsed = datetime(int(year),int(month),int(day),int(h),int(m),int(s),micros,tzinfo=timezone(timedelta(minutes=offset)))
            value['utc'] = parsed.astimezone(timezone.utc).isoformat().replace('+00:00', 'Z')
    return value


def clean_box(box):
    if isinstance(box, list) and len(box) == 4: box = dict(zip(('x','y','width','height'), box))
    if not isinstance(box, dict): return None
    coords = [number(box.get(k)) for k in ('x','y','width','height')]
    if any(x is None for x in coords): return None
    x,y,w,h = coords
    if x < 0 or y < 0 or w <= 0 or h <= 0 or x+w > 1.000001 or y+h > 1.000001: return None
    return dict(zip(('x','y','width','height'), coords))


class Builder:
    def __init__(self, audit_root, records):
        self.root = Path(audit_root).resolve()
        self.records = {r['sample']['id']: r for r in records}
        self.by_path = {r['source_path']: r['sample']['id'] for r in records}
        self.report = {'warnings': [], 'skipped': [], 'source_media_opened': False, 'live_library_modified': False}
        manifests = [self.root/'samples.json', self.root/'face/summary.json']
        self.created = next((load(p).get('created_at') for p in manifests if p.exists() and load(p).get('created_at')), datetime.now(timezone.utc).isoformat())
        self.library_id = 'audit-' + digest(sorted((r['sample']['id'],r['input_fingerprint']) for r in records))[:24]
        self.snapshot = {k: [] for k in ('assets','versions','sources','locations','targets','dimensions','runs','resultSets','coverage','observations','preferences','annotations','collections','selections')}
        self.snapshot.update(id=self.library_id, name='多维素材理解 · 私有抽样验收', schemaVersion=3)
        self.enrichment = {k: [] for k in ('runs','scopes','properties','relations','artifacts')}
        self.versions = {}; self.scope_ids = set(); self.target_ids = set(); self.source_ids = set(); self.run_ids = set(); self.property_ids = set()
        self.face_properties = {}; self.face_scopes = {}; self.visual_properties = {}; self.frame_manifest = {}
        self.tool_versions = load(self.root/'tool-versions.json') if (self.root/'tool-versions.json').exists() else {}
        for record in records: self.register(record)

    def register(self, r):
        sid = r['sample']['id']; sample = r['sample']; vid = 'version-' + sid; aid = 'asset-' + sid
        if not r.get('input_metadata_unchanged') or not r.get('fingerprint_check',{}).get('matches_metadata_stat') or not r.get('input_fingerprint'):
            raise ValueError('Metadata fingerprint identity is not verified: ' + sid)
        rel = Path(sample['relative_path'])
        if rel.is_absolute() or '..' in rel.parts: raise ValueError('Unsafe relative input path')
        source_root = Path(r['source_path'])
        for _ in rel.parts: source_root = source_root.parent
        source_id = 'source-' + digest(str(source_root))[:24]
        if source_id not in self.source_ids:
            self.source_ids.add(source_id)
            self.snapshot['sources'].append({'id':source_id,'name':source_root.name,'kind':'nas-audit','rootPath':str(source_root)})
        raw = r.get('raw_exiftool',{}); probe = r.get('raw_ffprobe',{}); streams = probe.get('streams',[])
        video = next((s for s in streams if s.get('codec_type')=='video' and not s.get('disposition',{}).get('attached_pic')), {})
        kind = 'image' if sample['extension'].lower() in IMAGE else 'audio' if sample['extension'].lower() in AUDIO else 'video'
        duration = number(probe.get('format',{}).get('duration')) if kind != 'image' else None
        width = number(video.get('width')) or next((number(v) for k,v in raw.items() if k.endswith(':ImageWidth') and number(v)),0)
        height = number(video.get('height')) or next((number(v) for k,v in raw.items() if k.endswith(':ImageHeight') and number(v)),0)
        version = {'id':vid,'assetID':aid,'revision':1,'durationMS':math.ceil(duration*1000) if duration is not None and duration>0 else None,'width':int(width),'height':int(height),'byteSize':r['fingerprint_stat']['size'],'fingerprint':r['input_fingerprint'],'fingerprintMethod':r['fingerprint_method']}
        self.versions[sid] = version
        self.snapshot['assets'].append({'id':aid,'name':rel.name,'kind':kind,'currentVersionID':vid,'isExample':False})
        self.snapshot['versions'].append(version)
        self.snapshot['locations'].append({'id':'location-'+sid,'versionID':vid,'sourceID':source_id,'relativePath':str(rel),'available':False})
        self.scope(sid)

    def scope(self, sid, *, milliseconds=None, end_ms=None, stream=None, region=None, track=None, pts=None, timebase=None):
        version = self.versions[sid]; duration = version['durationMS']
        if milliseconds is not None:
            milliseconds = int(milliseconds)
            if duration is None or milliseconds<0 or milliseconds>=duration: raise ValueError('Evidence time outside source: '+sid)
            if end_ms is not None:
                end_ms = min(int(end_ms),duration)
                if end_ms <= milliseconds: raise ValueError('Empty evidence interval: '+sid)
        target = {'versionID':version['id'],'kind':'whole' if milliseconds is None else 'interval' if end_ms is not None else 'point','startMS':milliseconds,'endMS':end_ms}
        target['id'] = 'target-'+digest(target)[:24]
        if target['id'] not in self.target_ids: self.snapshot['targets'].append(target); self.target_ids.add(target['id'])
        scope = {'targetID':target['id']}
        if stream is not None: scope['streamIndex'] = int(stream)
        if region is not None:
            rect = clean_box(region)
            if rect: scope['region'] = rect
            else: self.report['warnings'].append('Out-of-frame detection kept in property raw coordinates without indexed region: '+sid)
        if track is not None: scope['trackID'] = str(track)
        if pts is not None and timebase and stream is not None:
            scope.update(pts=int(pts),timeBaseNumerator=int(timebase[0]),timeBaseDenominator=int(timebase[1]))
        scope['id'] = 'scope-'+digest(scope)[:24]
        if scope['id'] not in self.scope_ids: self.enrichment['scopes'].append(scope); self.scope_ids.add(scope['id'])
        return scope['id']

    def run(self, sid, tool, version, evidence, parameters=None, state='complete'):
        params = {'converterRecipe':RECIPE,'createdAtBasis':'audit manifest/import record time; not a source capture time', **(parameters or {})}
        value = {'versionID':self.versions[sid]['id'],'tool':tool,'toolVersion':str(version),'recipeVersion':RECIPE,'parameters':params,'inputDigest':self.versions[sid]['fingerprint'],'state':state,'createdAt':self.created,'dependencyDigests':{'auditEvidence':digest(evidence)}}
        value['id']='run-'+digest(value)[:32]
        if value['id'] not in self.run_ids: self.enrichment['runs'].append(value); self.run_ids.add(value['id'])
        return value['id']

    def prop(self, run, scope, field, value=None, *, status='present', kind='embedded', text='', tags=(), confidence=None, evidence=()):
        p={'runID':run,'scopeID':scope,'field':field,'fieldVersion':1,'status':status,'evidenceKind':kind,'text':text,'sourceTags':list(tags),'evidenceObservationIDs':[]}
        if status in ('present','uncertain'): p['value']=value
        if confidence is not None and number(confidence) is not None and 0<=float(confidence)<=1: p['confidence']=float(confidence)
        if evidence: p['evidencePropertyIDs']=list(evidence)
        p['id']='property-'+digest(p)[:32]
        if p['id'] not in self.property_ids: self.enrichment['properties'].append(p); self.property_ids.add(p['id'])
        return p['id']

    def artifact(self, path, run, scope):
        path=Path(path).resolve()
        try: relative=path.relative_to(self.root)
        except ValueError: return
        data=path.read_bytes() # Audit text only, never media.
        value={'runID':run,'scopeID':scope,'kind':'raw_metadata','storageRootID':'private-audit-text-'+digest(str(self.root))[:16],'relativePath':str(relative),'sha256':hashlib.sha256(data).hexdigest(),'byteSize':len(data),'mediaType':'application/json','rebuildable':False}
        value['id']='artifact-'+digest(value)[:24]
        self.enrichment['artifacts'].append(value)

    def metadata(self, r):
        sid=r['sample']['id']; scope=self.scope(sid); raw=r.get('raw_exiftool',{}); norm=r.get('normalized',{}); probe=r.get('raw_ffprobe',{})
        missing='not_present' if r.get('tools',{}).get('exiftool',{}).get('status')=='ok' else 'failed'
        state='complete' if all(x.get('status')=='ok' for x in r.get('tools',{}).values()) else 'partial'
        run=self.run(sid,'ExifTool + ffprobe',raw.get('ExifTool:ExifToolVersion','unrecorded'),r,{'exiftoolFlags':['-G1:4','-a','-s','-n','-struct','RequestAll=3','QuickTimeUTC=0'],'toolVersions':self.tool_versions,'inputFingerprintVerified':True},state)
        rawid=self.prop(run,scope,'metadata.raw',{'exiftool':raw,'ffprobe':probe,'extractorStatus':r.get('tools',{})},text='原始只读提取结果，保留厂商字段及冲突。')
        self.prop(run,scope,'file.identity',{'algorithm':r['fingerprint_method'],'digest':r['input_fingerprint'],'isFullContentHash':False,'stat':r['fingerprint_stat']},kind='measured',text='快速变更检测指纹；不是完整内容哈希。')
        times=norm.get('time_candidates',[])
        self.prop(run,scope,'metadata.time_candidates',times,status='present' if times else missing,text='分开保存文件系统、修改、拍摄和容器时钟，不自动选为拍摄时间。',evidence=[rawid])
        for candidate in times:
            if candidate.get('capture_candidate_priority') is None or candidate.get('possible_placeholder_or_epoch'): continue
            parsed=timestamp(candidate['value'])
            if not parsed: continue
            tag=candidate['tag']; parsed.update(sourceTag=tag,clockRole=candidate.get('role'),canonicalSelected=False)
            tags=[tag]
            offset_tag=tag.rsplit(':',1)[0]+':OffsetTimeOriginal'
            if parsed['timezoneStatus']=='unknown' and tag.endswith(':DateTimeOriginal') and isinstance(raw.get(offset_tag),str):
                with_zone=timestamp(str(candidate['value'])+raw[offset_tag])
                if with_zone and with_zone['timezoneStatus']=='known_offset':
                    parsed.update({k:v for k,v in with_zone.items() if k in ('timezoneStatus','offsetMinutes','utc')});parsed['offsetSourceTag']=offset_tag;tags.append(offset_tag)
            self.prop(run,scope,'capture.time',parsed,text='内嵌时间候选；尚未确认哪个时钟代表拍摄时刻。',tags=tags,evidence=[rawid])
        lat=number(raw.get('Composite:GPSLatitude')); lon=number(raw.get('Composite:GPSLongitude'))
        if lat is not None and lon is not None and -90<=lat<=90 and -180<=lon<=180:
            datum=next((v for k,v in raw.items() if k.endswith(':GPSMapDatum')),None)
            value={'latitude':lat,'longitude':lon,'coordinateSystem':datum or 'unspecified','declaredDatum':datum,'sourceTag':'Composite:GPSLatitude/Longitude','normalizer':'ExifTool Composite (signed degrees only; no datum conversion)'}
            altitude=number(raw.get('Composite:GPSAltitude'))
            if altitude is not None: value['altitudeM']=altitude
            self.prop(run,scope,'capture.location',value,text='文件自带坐标；未反向地理编码或猜测地点。',tags=['Composite:GPSLatitude','Composite:GPSLongitude'],evidence=[rawid])
        else: self.prop(run,scope,'capture.location',status=missing,text='未获得可规范化的成对 GPS 坐标；原始地点候选仍在 metadata.raw。',evidence=[rawid])
        for field,key in [('capture.device','device_candidates'),('capture.exposure','capture_candidates'),('capture.orientation','orientation_candidates'),('capture.auxiliary','auxiliary_candidates'),('visual.color','color_candidates')]:
            values=norm.get(key,[])
            if field=='capture.auxiliary': values=values+norm.get('relationship_candidates',[])
            self.prop(run,scope,field,{'sourceTagValues':values,'unitPolicy':'source tag units; no guessed conversion'},status='present' if values else missing,tags=[v['tag'] for v in values],evidence=[rawid])
        regions=[{'sourceTag':k,'sourceValue':v,'coordinatePolicy':'original MWG area and AppliedToDimensions; not converted without verified orientation mapping','newlyDetected':False} for k,v in raw.items() if k.endswith(':RegionInfo')]
        self.prop(run,scope,'person.embedded_regions',regions,status='present' if regions else missing,text='文件已有的人物区域/标签，不等于本轮检测或身份确认。',tags=[x['sourceTag'] for x in regions],evidence=[rawid])
        container={'fileType':raw.get('File:FileType'),'mimeType':raw.get('File:MIMEType'),'ffprobeFormat':probe.get('format'),'chapters':probe.get('chapters',[])}
        self.prop(run,scope,'technical.container',container,evidence=[rawid])
        streams=probe.get('streams',[])
        self.prop(run,scope,'technical.streams',streams,status='present' if streams else 'not_run' if 'ffprobe' not in r.get('tools',{}) else 'failed' if r['tools']['ffprobe']['status']!='ok' else 'not_present',kind='measured',text='保留原流编号、有理帧率/时基、色彩与音频编码字段。',evidence=[rawid])

    def vision(self, path):
        r=load(path); sid=r.get('sample_id') or self.by_path.get(r.get('source_path'))
        if sid not in self.versions: self.report['skipped'].append({'type':'vision_unmatched','file':str(path)}); return
        provided=r.get('source_fingerprint') or r.get('input_fingerprint')
        if provided and provided!=self.versions[sid]['fingerprint']: raise ValueError('Vision input mismatch: '+sid)
        video=r.get('source_kind')=='video';frame=r.get('frame_info',{}) if video else {}
        if video:
            recorded=self.frame_manifest.get((sid,r.get('sample_index')))
            if recorded is None or recorded.get('source_fingerprint')!=provided or recorded.get('frame_sha256')!=r.get('frame_sha256') or recorded.get('frame_info')!=frame: raise ValueError('Video Vision frame has no matching verified extraction manifest')
        verified=provided==self.versions[sid]['fingerprint'] and r.get('input_unchanged') is True and r.get('fingerprint_after')==r.get('input_fingerprint') and (r.get('source_input_unchanged_at_frame_extraction') is True if video else True)
        status='present' if verified else 'uncertain'
        run=self.run(sid,'Apple Vision + ImageIO',r.get('os','unrecorded'),r,{'requestRevisions':{k:v.get('revision') for k,v in r.items() if isinstance(v,dict) and 'revision' in v},'coordinateSpace':r.get('coordinate_space'),'imageLongSideLimit':r.get('image_long_side_limit'),'inputBinding':'verified source and derivative fingerprints' if verified else 'matched source path in audit; Vision-stage fingerprint not recorded','frameEvidence':frame},'complete' if r.get('status')=='completed' else 'failed')
        base={}
        if video:
            tb=frame.get('decoded_time_base',{})
            base={'milliseconds':round(frame['decoded_container_elapsed_seconds']*1000),'stream':frame['source_stream_index'],'pts':frame.get('decoded_source_pts'),'timebase':(tb['numerator'],tb['denominator'])}
        scope=self.scope(sid,**base)
        self.artifact(path,run,scope)
        if video: self.prop(run,scope,'metadata.raw',{'frameInfo':frame,'derivativeSHA256':r.get('frame_sha256'),'coverage':'single sampled frame; not continuous video'},kind='measured')
        else: self.prop(run,scope,'capture.auxiliary',{'imageCount':r.get('container_image_count'),'decodedImageIndex':r.get('decoded_image_index'),'resources':r.get('auxiliary_resources',{}),'test':'ImageIO auxiliary descriptor presence; payload quality not tested'},status=status,kind='measured')
        for key,field in [('classification','visual.labels'),('saliency','visual.saliency'),('body_pose','person.body_pose')]:
            block=r.get(key,{})
            values=block.get('value',[])
            if key=='body_pose':
                values=[{**body,'joints':{k:v for k,v in body.get('joints',{}).items() if number(v.get('confidence')) and v['confidence']>0},'unobservedJointNames':[k for k,v in body.get('joints',{}).items() if not number(v.get('confidence')) or v['confidence']<=0]} for body in values]
            self.prop(run,scope,field,values,status=status if values else 'not_present' if block.get('status')=='completed' else 'failed' if block else 'not_run',kind='inferred',text='单张取样图的候选，未确认身份或全片范围。')
        self.prop(run,scope,'visual.quality',{'faceCaptureQuality':r.get('face_capture_quality',{}),'decodedSize':r.get('decoded_size')},status=status,kind='inferred')
        for key,field in [('ocr','visual.ocr'),('faces','person.face_detection')]:
            block=r.get(key,{}); values=block.get('value',[])
            if not values: self.prop(run,scope,field,status='not_present' if block.get('status')=='completed' else 'failed' if block else 'not_run',kind='inferred')
            for item in values:
                region_scope=self.scope(sid,region=item.get('box'),**base)
                self.prop(run,region_scope,field,[item] if key=='ocr' else item,status=status,kind='inferred',text=item.get('text','检出人脸，不推断身份。'),confidence=item.get('confidence'))

    def video_frames(self,path):
        report=load(path)
        for r in report.get('records',[]):
            sid=r['sample_id'];fp=self.versions[sid]['fingerprint']
            if not r.get('input_unchanged') or r.get('fingerprint_before')!=fp or r.get('fingerprint_after')!=fp: raise ValueError('Unverified video extraction source')
            for sample in r.get('samples',[]): self.frame_manifest[sid,sample['sample_index']]=sample

    def telemetry(self,path):
        r=load(path);sid=r['source_id']
        if sid not in self.versions or r['source_input_fingerprint']!=self.versions[sid]['fingerprint']: raise ValueError('Telemetry source identity mismatch')
        metadata_track=r.get('alignment_evidence',{}).get('metadata_track_id')
        stream_index=None
        for stream in self.records[sid].get('raw_ffprobe',{}).get('streams',[]):
            try: track_id=int(str(stream.get('id','')),0)
            except ValueError: continue
            if track_id==metadata_track: stream_index=stream['index']
        scope=self.scope(sid,stream=stream_index)
        run=self.run(sid,r.get('extractor','ExifTool telemetry'),r.get('extractor_revision','unrecorded'),r,{'extractorOptions':r.get('extractor_options'),'timeSemantics':r.get('sample_time_semantics'),'notVerifiedPresentationPTS':True})
        raw=self.prop(run,scope,'metadata.raw',{k:v for k,v in r.items() if k!='samples'},text='原生DJI遥测的工具版本、原始证据摘要和时钟/单位边界。')
        samples=[{**sample,'timeBase':r['time_base'],'sampleDeltaTicks':r.get('sample_delta_ticks'),'clockKind':'track_decode_time_not_verified_presentation_pts','accelerometerUnit':r.get('accelerometer_unit'),'accelerometerAxesReference':r.get('accelerometer_axes_reference'),'quaternionComponentOrder':r.get('quaternion_component_order'),'quaternionReferenceFrame':r.get('quaternion_reference_frame')} for sample in r.get('samples',[])]
        self.prop(run,scope,'capture.motion_samples',samples,text='内嵌四元数和加速度样本；单位、坐标系、分量顺序未确认，不能直接当作相机朝向或速度。',evidence=[raw])
        self.artifact(path,run,scope)

    def faces(self, directory):
        directory=Path(directory); summary=load(directory/'summary.json'); recipe=summary.get('recipe',{})
        for path in sorted((directory/'records').glob('*.json')):
            r=load(path); sid=r['sample']['id']
            if sid not in self.versions: continue
            st=r.get('source_stat_after',{}); metadata=self.records[sid]['fingerprint_stat']
            if r.get('status')!='ok' or not r.get('input_metadata_unchanged') or any(st.get(k)!=metadata.get(k) for k in ('size','mtime_ns')):
                self.report['skipped'].append({'type':'face_unverified','sample_id':sid}); continue
            run=self.run(sid,'OpenCV YuNet + SFace',r.get('decode',{}).get('opencv_version','unrecorded'),r,{'recipe':recipe,'recipeDigest':r.get('recipe_digest'),'decode':r.get('decode'),'inputBinding':'same size/mtime_ns as metadata fingerprint plus full source SHA256'})
            scope=self.scope(sid);self.artifact(path,run,scope)
            self.prop(run,scope,'file.identity',{'algorithm':'sha256-full-file','digest':r['source_sha256'],'isFullContentHash':True},kind='measured')
            if not r.get('faces'): self.prop(run,scope,'person.face_detection',status='not_present',kind='inferred',text='此模型在本次缩放图未检出脸；不能推论原图没有人。')
            for face in r.get('faces',[]):
                fscope=self.scope(sid,region=face['bbox_xywh']); value={k:v for k,v in face.items() if k!='embedding'}
                value['embeddingStorage']='private source audit JSON; not copied into catalog'
                pid=self.prop(run,fscope,'person.face_detection',value,kind='inferred',confidence=face.get('detection_score'),text='人脸检测和质量筛选；不是实名识别。')
                self.face_properties[face['id']]=pid;self.face_scopes[face['id']]=(sid,fscope)
        clusters=load(directory/'clusters.json')
        for cluster in clusters.get('clusters',[]):
            for fid in cluster['members']:
                if fid not in self.face_scopes: continue
                sid,scope=self.face_scopes[fid]
                run=self.run(sid,'Anonymous complete-link face candidates',clusters['recipe_digest'],clusters,{'algorithm':clusters['algorithm'],'threshold':clusters['threshold'],'thresholdCalibrated':clusters['threshold_calibrated_on_this_library'],'identityAssertions':False})
                value={'clusterID':cluster['id'],'method':clusters['algorithm'],'memberFaceID':fid,'memberFaceIDs':cluster['members'],'reviewStatus':cluster['status'],'verifiedIdentity':False,'minimumPairCosine':cluster.get('minimum_pair_cosine'),'threshold':clusters['threshold']}
                self.prop(run,scope,'person.cluster_membership',value,status='uncertain',kind='inferred',text='匿名候选组，待人工合并、拆分或命名；不代表已确认人物。',evidence=[self.face_properties[fid]])

    def pairs(self, path):
        if not path or not Path(path).exists(): return
        for pair in load(path).get('probes',[]):
            a,b=pair['image_id'],pair['movie_id']
            if a not in self.versions or b not in self.versions:
                self.report['skipped'].append({'type':'live_photo_endpoint_not_sampled','image_id':a,'movie_id':b});continue
            if not pair.get('matching_embedded_content_identifier'): continue
            run=self.run(a,'ExifTool Live Photo pairing','embedded-content-identifier-v1',pair)
            relation={'fromVersionID':self.versions[a]['id'],'toVersionID':self.versions[b]['id'],'runID':run,'kind':'live_photo_pair','evidenceKind':'embedded','evidence':{'matchingEmbeddedContentIdentifier':True,'sameStem':pair.get('same_stem'),'raw':pair.get('raw',[])}}
            relation['id']='relation-'+digest(relation)[:24]; self.enrichment['relations'].append(relation)

    def visual(self, path):
        report=load(path); self.report['visual_report_complete']=report.get('complete',False)
        lineage_path=self.root/'render-lineage-verification.json'
        lineage=load(lineage_path) if lineage_path.exists() else None
        for r in report.get('records',[]):
            sid=r['id']
            if sid not in self.versions: continue
            if r.get('input_fingerprint')!=self.versions[sid]['fingerprint']: raise ValueError('Visual input fingerprint mismatch')
            run=self.run(sid,'Qwen visual sampled stills',report.get('recipe',{}).get('model','unrecorded'),r,{'recipe':report.get('recipe'),'reportComplete':report.get('complete',False),'coverage':'only individual sampled images; no continuous video claim'},'complete' if r.get('status')=='completed' else 'partial')
            for item in r.get('samples',[]):
                if item.get('status')!='completed': continue
                ms=round(item['requested_seconds']*1000) if item.get('requested_seconds') is not None else None
                scope=self.scope(sid,milliseconds=ms); value=item['value']
                rawid=self.prop(run,scope,'metadata.raw',{'visualSample':item,'sourceKind':r.get('source_kind'),'laterIndependentRenderLineageAudit':lineage,'lineageAuditIsNotRetroactiveExecutionEvidence':True},kind='inferred')
                for key,field in [('description','visual.description'),('objects','visual.objects'),('visible_actions','visual.actions'),('scene_tags','visual.scenes'),('spatial_relations','visual.spatial_relations'),('lighting_and_composition','visual.composition'),('uncertainties','visual.uncertainties')]:
                    pid=self.prop(run,scope,field,value[key],status='uncertain',kind='inferred',text=value[key] if isinstance(value[key],str) else '；'.join(value[key]),evidence=[rawid])
                    if field=='visual.description': self.visual_properties.setdefault(sid,[]).append(pid)
                text=value.get('readable_text',[])
                self.prop(run,scope,'visual.ocr',[{'text':t,'box':None,'method':'multimodal-language-reading'} for t in text],status='uncertain' if text else 'not_present',kind='inferred',text='；'.join(text),evidence=[rawid])

    def visual_review(self,path):
        review=load(path)
        for sid, evidence in self.visual_properties.items():
            findings=[f for f in review.get('findings',[]) if f.get('sample_id')==sid]
            run=self.run(sid,'Assistant visual spot review','inferred-review-v1',review,{'reviewer':review.get('reviewer'),'humanReview':False})
            self.prop(run,self.scope(sid),'visual.quality',{'reviewKind':'inferred_review','reviewer':review.get('reviewer'),'findings':findings,'overallConclusion':review.get('conclusion'),'accuracyEstimate':None,'absenceOfFlagIsNotProofOfAccuracy':True},status='uncertain',kind='inferred',text='助手抽查，不是人工确认或准确率评估；保留原描述及错误线索。',evidence=evidence)

    def audio(self, directory):
        for path in sorted(Path(directory).glob('*.json')):
            r=load(path); sid=r.get('sample_id')
            if not sid or sid not in self.versions: continue
            fingerprint=self.versions[sid]['fingerprint']
            if not r.get('input_unchanged') or r.get('input_fingerprint_before')!=fingerprint or r.get('input_fingerprint_after')!=fingerprint:
                self.report['skipped'].append({'type':'audio_unverified','sample_id':sid});continue
            run=self.run(sid,'ffmpeg audio metrics + Silero VAD + faster-whisper',r.get('recipe',{}).get('faster_whisper_version','unrecorded'),r,{'recipe':r.get('recipe'),'inputFingerprintVerified':True},'complete' if r.get('status')=='completed' else 'partial')
            self.artifact(path,run,self.scope(sid))
            for stream in r.get('streams',[]):
                c=stream.get('coverage',{}); start=number(c.get('source_start_seconds'));end=number(c.get('source_end_seconds')); index=stream['original_stream_index']
                if start is None or end is None or end<=start: continue
                scope=self.scope(sid,milliseconds=math.floor(start*1000),end_ms=math.ceil(end*1000),stream=index)
                self.prop(run,scope,'audio.levels',{'metrics':stream.get('metrics',{}),'loudness':stream.get('loudness',{}),'coverage':c},kind='measured',text='仅对应已解码音轨区间的响度、静音和波形指标。')
                vad=stream.get('vad',{}); intervals=vad.get('source_intervals',[])
                self.prop(run,scope,'audio.speech_activity',intervals,status='present' if intervals else 'not_present' if vad.get('status') in ('completed','no_speech_detected') else 'failed',kind='inferred',text='VAD语音候选区间，时间坐标见同范围音频指标；不识别说话人。')
                asr=stream.get('asr',{}); segments=asr.get('segments',[])
                if not segments:
                    status='not_run' if asr.get('status','').startswith('skipped') else 'failed' if asr.get('status')=='failed' else 'not_present'
                    self.prop(run,scope,'audio.transcript',status=status,kind='inferred',text='ASR状态：'+str(asr.get('status','not_run')))
                for segment in segments:
                    start=math.floor(segment['start_seconds']*1000);end=math.ceil(segment['end_seconds']*1000)
                    if end<=start: self.report['skipped'].append({'type':'zero_length_asr','sample_id':sid});continue
                    ss=self.scope(sid,milliseconds=start,end_ms=end,stream=index)
                    detail=self.prop(run,ss,'audio.transcript_detail',{**segment,'language':asr.get('language'),'languageProbability':asr.get('language_probability'),'timeCoordinate':c.get('time_coordinate')},status='uncertain',kind='inferred',text='逐词时间与模型分数未经人工校对。')
                    self.prop(run,ss,'audio.transcript',segment['text'],status='uncertain',kind='inferred',text=segment['text'],evidence=[detail])

    def finish(self):
        for key in self.snapshot:
            if isinstance(self.snapshot[key],list): self.snapshot[key].sort(key=lambda x:x.get('id',''))
        for values in self.enrichment.values(): values.sort(key=lambda x:x['id'])
        present=[p for p in self.enrichment['properties'] if p['status'] in ('present','uncertain')]
        self.report.update(schema_version=3,assets=len(self.snapshot['assets']),runs=len(self.enrichment['runs']),scopes=len(self.enrichment['scopes']),properties=len(self.enrichment['properties']),relations=len(self.enrichment['relations']),artifacts=len(self.enrichment['artifacts']),property_fields=dict(Counter(p['field'] for p in self.enrichment['properties'])),property_statuses=dict(Counter(p['status'] for p in self.enrichment['properties'])),fields_with_values=dict(Counter(p['field'] for p in present)),motion_samples=sum(len(p['value']) for p in present if p['field']=='capture.motion_samples'),video_vision_samples=len(self.frame_manifest),identity_claims=False,source_availability_rechecked=False)
        return {'snapshot':self.snapshot,'batch':{'format':'xmediahub.enrichment.v3','libraryID':self.library_id,'enrichment':self.enrichment}}


def write_private(path, value):
    path=Path(path);path.parent.mkdir(parents=True,exist_ok=True)
    temporary=path.with_suffix(path.suffix+'.tmp')
    temporary.write_text(json.dumps(value,ensure_ascii=False,indent=2,allow_nan=False)+'\n');os.chmod(temporary,0o600);temporary.replace(path)


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--audit-root',type=Path,required=True)
    parser.add_argument('--metadata-dir',type=Path,action='append',help='Repeat for metadata record directories; defaults to records, dji-complete/records and live-photo-companions/records when present.')
    parser.add_argument('--vision-dir',type=Path)
    parser.add_argument('--video-vision-dir',type=Path)
    parser.add_argument('--video-frame-manifest',type=Path)
    parser.add_argument('--face-dir',type=Path)
    parser.add_argument('--pair-probes',type=Path)
    parser.add_argument('--visual-report',type=Path)
    parser.add_argument('--visual-review',type=Path)
    parser.add_argument('--audio-dir',type=Path)
    parser.add_argument('--telemetry-report',type=Path)
    parser.add_argument('--output',type=Path,required=True)
    args=parser.parse_args(); root=args.audit_root.resolve();output=args.output.resolve()
    if root not in output.parents or output.suffix!='.json': parser.error('--output must be JSON within the private --audit-root')
    if output.exists():
        old=load(output)
        if not isinstance(old,dict) or old.get('batch',{}).get('format')!='xmediahub.enrichment.v3' or 'snapshot' not in old: parser.error('Refusing to overwrite an existing non-fixture JSON')
    records={}
    for directory in args.metadata_dir or [root/'records',root/'dji-complete/records',root/'live-photo-companions/records']:
        for path in sorted(directory.glob('*.json')):
            r=load(path);sid=r['sample']['id']
            if sid in records and records[sid]['input_fingerprint']!=r['input_fingerprint']: raise ValueError('Conflicting sample fingerprint: '+sid)
            records[sid]=r
    if not records: parser.error('No metadata records')
    builder=Builder(root,[records[sid] for sid in sorted(records)])
    for r in builder.records.values():builder.metadata(r)
    vision=args.vision_dir or (root/'vision-verified' if (root/'vision-verified').exists() else root/'vision')
    if vision.exists():
        for path in sorted(vision.glob('*.json')):builder.vision(path)
    if args.video_vision_dir:
        if not args.video_frame_manifest: parser.error('--video-vision-dir requires --video-frame-manifest')
        builder.video_frames(args.video_frame_manifest)
        for path in sorted(args.video_vision_dir.glob('*.json')):
            if path.name!='summary.json': builder.vision(path)
    face=args.face_dir or root/'face'
    if face.exists():builder.faces(face)
    builder.pairs(args.pair_probes or root/'live-photo-pair-probes.json')
    if args.visual_report:builder.visual(args.visual_report)
    review=args.visual_review or root/'visual-spot-review.json'
    if args.visual_report and review.exists():builder.visual_review(review)
    if args.audio_dir:builder.audio(args.audio_dir)
    if args.telemetry_report:builder.telemetry(args.telemetry_report)
    fixture=builder.finish();write_private(output,fixture)
    report_path=output.with_name(output.stem+'-conversion-report.json');write_private(report_path,builder.report)
    print(json.dumps({k:v for k,v in builder.report.items() if k not in ('warnings','skipped')},ensure_ascii=False))
    print(json.dumps({'warnings':len(builder.report['warnings']),'skipped':len(builder.report['skipped']),'fixture':str(output),'report':str(report_path)},ensure_ascii=False))


if __name__=='__main__':main()
