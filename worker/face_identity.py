#!/usr/bin/env python3
"""Deep face extraction and identity matching; originals remain read-only.

Extraction reads independently mounted NAS images. Recognition and reevaluation
read cached JSON only. Human anchors survive model changes; automatic matches
never become reference samples. All output is private runtime evidence.
"""
import argparse
from collections import Counter, defaultdict
import contextlib
import fcntl
import hashlib
import json
import math
import os
from pathlib import Path
import time

import picture_enrichment as pictures

VERSION = "face-identity-v2.1"
PREPROCESSING = "exif-original-bgr-five-landmark-arcface-model-input-v1"
DEFAULT_POLICY = {"acceptSimilarity": .50, "suggestionSimilarity": .32, "minMargin": .08}


def digest(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def load(path):
    try:
        return json.loads(Path(path).read_text())
    except (OSError, ValueError):
        return {}


def file_key(value):
    if (not isinstance(value,str) or not value or len(value)>240 or value in ('.','..')
            or '/' in value or '\\' in value or '\0' in value):
        raise ValueError('Invalid observation/version file key')
    return value


def write(path, value):
    path = Path(path); path.parent.mkdir(parents=True, exist_ok=True)
    pictures.write(path, value)


def vector(value, dimension=512):
    import numpy as np
    arr = np.asarray(value, dtype=np.float32)
    if arr.shape != (dimension,) or not np.isfinite(arr).all():
        raise ValueError("Invalid model embedding")
    norm = float(np.linalg.norm(arr))
    if norm <= 0 or not .95 <= norm * norm <= 1.05:
        raise ValueError("Embedding must be L2 normalized")
    return arr / norm


def iou(a, b):
    left, top = max(a[0], b[0]), max(a[1], b[1])
    right, bottom = min(a[0] + a[2], b[0] + b[2]), min(a[1] + a[3], b[1] + b[3])
    intersection = max(0., right-left) * max(0., bottom-top)
    return intersection / max(1e-12, a[2]*a[3] + b[2]*b[3] - intersection)


def anchor_mapping(boxes, anchors, minimum=.50, margin=.10):
    """One-to-one spatial migration; ambiguous correspondences stay unresolved."""
    proposed = []
    for anchor in anchors:
        scores = sorted(((iou(anchor['bbox'], box), index) for index, box in enumerate(boxes)), reverse=True)
        if scores and scores[0][0] >= minimum and (len(scores) == 1 or scores[0][0]-scores[1][0] >= margin):
            proposed.append((scores[0][1], anchor))
    counts = Counter(index for index, _ in proposed)
    return {index: anchor for index, anchor in proposed if counts[index] == 1}


def model_contract(models):
    hashes = {}
    for key in ('detector', 'recognizer'):
        row = models[key]
        actual = hashlib.sha256(Path(row['path']).read_bytes()).hexdigest()
        if actual != row['sha256']:
            raise ValueError('Model hash mismatch: '+key)
        hashes[key] = actual
    weights = digest(hashes)
    return {'id': 'antelopev2-'+digest({'weights':weights,'preprocessing':PREPROCESSING})[:24],
            'dimension':512,'weightsSHA256':weights,'preprocessing':PREPROCESSING}


def extraction_identity(item, model, detection_size):
    return {**{k:item[k] for k in ('assetID','versionID','byteSize','modifiedAtMS','sampleDigest')},
            'modelID':model['id'],'pipeline':VERSION,'detectionSize':detection_size}


class Engines:
    def __init__(self, models, provider='cuda', gpu_memory_mb=512, detection_size=1280):
        os.environ.setdefault('ORT_DISABLE_TELEMETRY','1')
        import cv2
        import onnxruntime as ort
        from insightface.model_zoo import get_model
        cv2.setNumThreads(2)
        if provider == 'cuda':
            if 'CUDAExecutionProvider' not in ort.get_available_providers():
                raise RuntimeError('CUDA provider unavailable; refusing silent CPU fallback')
            providers = [('CUDAExecutionProvider',{'gpu_mem_limit':str(gpu_memory_mb*1024*1024),
                           'arena_extend_strategy':'kSameAsRequested','cudnn_conv_algo_search':'HEURISTIC'}),
                         'CPUExecutionProvider']
        else:
            providers = ['CPUExecutionProvider']
        options = ort.SessionOptions(); options.intra_op_num_threads=2; options.inter_op_num_threads=1
        self.detector = get_model(models['detector']['path'],providers=providers,sess_options=options)
        self.recognizer = get_model(models['recognizer']['path'],providers=providers,sess_options=options)
        if self.detector is None or self.recognizer is None:
            raise ValueError('Unrecognized ONNX detector/recognizer')
        # Do not call prepare(ctx_id=-1): it would silently reset GPU sessions.
        self.detector.det_thresh = .60
        self.detection_size = detection_size
        actual = {key: model.session.get_providers() for key,model in [('detector',self.detector),('recognizer',self.recognizer)]}
        if provider == 'cuda' and any('CUDAExecutionProvider' not in p for p in actual.values()):
            raise RuntimeError('Model session did not initialize CUDA')
        self.providers = actual

    def detect(self, full_bgr):
        import cv2
        import numpy as np
        height,width = full_bgr.shape[:2]
        ratio = min(1., self.detection_size/max(width,height))
        dw,dh = max(1,round(width*ratio)),max(1,round(height*ratio))
        small = cv2.resize(full_bgr,(dw,dh),interpolation=cv2.INTER_AREA) if ratio < 1 else full_bgr
        boxes, landmarks = self.detector.detect(small,input_size=(self.detection_size,self.detection_size),max_num=0)
        rows=[]
        if landmarks is None:return rows
        for box,points in zip(boxes,landmarks):
            raw = [float(box[0])*width/dw,float(box[1])*height/dh,
                   float(box[2])*width/dw,float(box[3])*height/dh]
            left,top = max(0.,raw[0]),max(0.,raw[1]);right,bottom=min(width,raw[2]),min(height,raw[3])
            if right<=left or bottom<=top:continue
            kps=np.asarray(points,dtype=np.float32)*np.array([width/dw,height/dh],dtype=np.float32)
            rows.append({'bbox':[left/width,top/height,(right-left)/width,(bottom-top)/height],
                         'landmarks':kps,'score':float(box[4])})
        return sorted(rows,key=lambda row:tuple(row['bbox']))

    def feature(self, full_bgr, landmarks):
        from insightface.utils.face_align import norm_crop
        import numpy as np
        import cv2
        size = int(self.recognizer.input_size[0])
        aligned=norm_crop(full_bgr,landmark=landmarks,image_size=size)
        raw=np.asarray(self.recognizer.get_feat(aligned)).flatten()
        norm=float(np.linalg.norm(raw))
        if raw.size!=512 or not np.isfinite(raw).all() or norm<=0:
            raise ValueError('Recognition network returned invalid embedding')
        sharpness=float(cv2.Laplacian(cv2.cvtColor(aligned,cv2.COLOR_BGR2GRAY),cv2.CV_64F).var())
        return (raw/norm).tolist(),sharpness


def reference_recovery(full_bgr, detections, anchors, engines):
    """Re-detect only unmatched anchor crops; no labels guessed from appearance."""
    height,width=full_bgr.shape[:2]
    mapped=anchor_mapping([r['bbox'] for r in detections],anchors)
    covered={r['faceID'] for r in mapped.values()}
    for anchor in anchors:
        if anchor['faceID'] in covered:continue
        x,y,w,h=anchor['bbox'];cx=(x+w/2)*width;cy=(y+h/2)*height
        side=max(w*width,h*height)*1.8
        left,top=max(0,int(cx-side/2)),max(0,int(cy-side/2))
        right,bottom=min(width,int(cx+side/2)),min(height,int(cy+side/2))
        if right<=left or bottom<=top:continue
        for row in engines.detect(full_bgr[top:bottom,left:right]):
            bx,by,bw,bh=row['bbox']
            box=[(left+bx*(right-left))/width,(top+by*(bottom-top))/height,
                 bw*(right-left)/width,bh*(bottom-top)/height]
            if iou(box,anchor['bbox'])<.5 or any(iou(box,r['bbox'])>.65 for r in detections):continue
            row['bbox']=box;row['landmarks']=row['landmarks']+[left,top]
            detections.append(row)
    return detections


def extract_image(item, roots, engines, model, anchors, preview_root):
    import cv2
    import numpy as np
    from PIL import Image,ImageOps
    import pillow_heif
    pillow_heif.register_heif_opener()
    path=pictures.source_path(item,roots)
    with Image.open(path) as source:
        oriented=ImageOps.exif_transpose(source).convert('RGB')
    width,height=oriented.size
    full=cv2.cvtColor(np.asarray(oriented),cv2.COLOR_RGB2BGR)
    detections=reference_recovery(full,engines.detect(full),anchors,engines)
    mapping=anchor_mapping([r['bbox'] for r in detections],anchors)
    faces=[];covered=set()
    for index,row in enumerate(detections):
        anchor=mapping.get(index)
        box=anchor['bbox'] if anchor else row['bbox']
        face_id=file_key(anchor['faceID']) if anchor else 'face2-'+digest({'version':item['versionID'],
                                       'bbox':[round(x,6) for x in box]})[:32]
        if anchor:covered.add(anchor['faceID'])
        pixels=[row['bbox'][2]*width,row['bbox'][3]*height]
        embedding,sharpness=engines.feature(full,row['landmarks'])
        quality=min(1.,max(0.,row['score']*min(1.,min(pixels)/120)**.25*min(1.,sharpness/60)**.15))
        # Retain embeddings for all detected valid faces; quality only controls
        # automatic acceptance and which faces deserve review/reference use.
        face={'id':face_id,'versionID':item['versionID'],'bbox':box,'quality':quality,
              'preview':face_id+'.jpg','embedding':embedding,'detectionScore':row['score'],
              'originalFacePixels':pixels,'sharpness':sharpness,'referenceAnchor':bool(anchor)}
        faces.append(face)
    # Preserve an unmatched human anchor as an explicit missing embedding, not a
    # fabricated recognition result. Existing label and source location survive.
    for anchor in anchors:
        if anchor['faceID'] not in covered:
            file_key(anchor['faceID'])
            faces.append({'id':anchor['faceID'],'versionID':item['versionID'],'bbox':anchor['bbox'],
                          'quality':anchor.get('quality',.5),'preview':anchor['faceID']+'.jpg',
                          'referenceAnchor':True,'embeddingStatus':'anchor_not_redetected'})
    for face in faces:
        x,y,w,h=face['bbox'];cx=(x+w/2)*width;cy=(y+h/2)*height;side=max(w*width,h*height)*1.35
        crop=oriented.crop((max(0,int(cx-side/2)),max(0,int(cy-side/2)),min(width,int(cx+side/2)),min(height,int(cy+side/2))))
        crop.thumbnail((192,192))
        target=preview_root/face['preview'];temporary=target.with_suffix('.tmp')
        crop.save(temporary,format='JPEG',quality=86);temporary.replace(target)
    pictures.source_path(item,roots)
    return {'state':'complete','faces':faces,'orientedSize':[width,height],
            'missingReferenceIDs':[a['faceID'] for a in anchors if a['faceID'] not in covered]}


def extract(args):
    manifest=load(args.manifest);gallery=load(args.gallery);models=load(args.models)
    models=models.get('models',models)
    if gallery.get('libraryID')!=manifest.get('libraryID'):raise ValueError('Gallery library mismatch')
    model=model_contract(models);state=Path(args.state);records=state/'records';records.mkdir(parents=True,exist_ok=True)
    previews=Path(args.preview_root);previews.mkdir(parents=True,exist_ok=True)
    anchors=defaultdict(list)
    for ref in gallery['references']:anchors[ref['versionID']].append(ref)
    selected=manifest['items'][:args.limit or None]
    if args.references_only:selected=[item for item in selected if item['versionID'] in anchors]
    with (state/'extract.lock').open('a') as owned,Path(args.lease).open('a') as lease:
        fcntl.flock(owned,fcntl.LOCK_EX|fcntl.LOCK_NB)
        fcntl.flock(lease,fcntl.LOCK_EX)
        engines=Engines(models,args.provider,args.gpu_memory_mb,args.detection_size)
        write(state/'model.json',model);write(state/'runtime.json',{'providers':engines.providers,'pipeline':VERSION})
        done=failed=cached=0;start=time.time()
        for item in selected:
            if (state/'pause').exists():
                write(state/'progress.json',{'state':'paused','total':len(selected),'complete':done,'failed':failed});return
            identity=extraction_identity(item,model,args.detection_size)
            target=records/(file_key(item['versionID'])+'.json');old=load(target)
            # Human names are not extraction dependencies. New anchors on an
            # existing observation reuse its cached embedding directly.
            required={a['faceID'] for a in anchors[item['versionID']]}
            if old.get('state')=='complete' and old.get('identity')==identity and required.issubset({f['id'] for f in old.get('faces',[])}):
                done+=1;cached+=1;continue
            write(state/'progress.json',{'state':'extracting','total':len(selected),'complete':done,'failed':failed,'cached':cached,'current':item['versionID'],'seconds':time.time()-start})
            try:
                row=extract_image(item,manifest['roots'],engines,model,anchors[item['versionID']],previews)
                done+=1
            except Exception as error:
                row={'state':'failed','error':str(error)};failed+=1
            row['identity']=identity;write(target,row)
            print(json.dumps({'versionID':item['versionID'],'state':row['state'],'complete':done,'failed':failed}),flush=True)
        write(state/'progress.json',{'state':'extracted' if not failed else 'partial','total':len(selected),
                                    'complete':done,'failed':failed,'cached':cached,'seconds':time.time()-start})


def cached_faces(manifest, state):
    state=Path(state);model=load(state/'model.json');faces=[];processed=[];failed=[]
    if not model:raise ValueError('Missing extracted model contract')
    for item in manifest['items']:
        row=load(state/'records'/(file_key(item['versionID'])+'.json'))
        identity=row.get('identity',{})
        expected={key:item[key] for key in ('assetID','versionID','byteSize','modifiedAtMS','sampleDigest')}
        if row.get('state')!='complete' or identity.get('modelID')!=model['id'] or any(identity.get(k)!=v for k,v in expected.items()):
            failed.append(item['versionID']);continue
        processed.append(item['versionID']);faces.extend(row['faces'])
    if len({f['id'] for f in faces})!=len(faces):raise ValueError('Duplicate face identities in cache')
    return model,faces,processed,failed


def reference_rows(gallery, faces, dimension):
    indexed={f['id']:f for f in faces};rows=[];missing=[]
    for ref in gallery['references']:
        face=indexed.get(ref['faceID'])
        if not face or face['versionID']!=ref['versionID'] or face['bbox']!=ref['bbox'] or not face.get('embedding'):
            missing.append(ref['faceID']);continue
        try:embedding=vector(face['embedding'],dimension)
        except ValueError:missing.append(ref['faceID']);continue
        rows.append({**ref,'embedding':embedding,'quality':face['quality']})
    return rows,missing


class Matcher:
    def __init__(self, refs, dimension=512):
        import numpy as np
        self.refs=refs;self.dimension=dimension
        self.matrix=np.asarray([r['embedding'] for r in refs],dtype=np.float32).reshape((-1,dimension))

    def rank(self, face, excluded_people=(), exclude_photo=False, duplicate_cutoff=None):
        import numpy as np
        scores=self.matrix@vector(face['embedding'],self.dimension)
        by_person=defaultdict(list)
        for score,ref in zip(scores,self.refs):
            if ref['personID'] in excluded_people:continue
            if exclude_photo and ref['versionID']==face['versionID']:continue
            if duplicate_cutoff is not None and float(score)>=duplicate_cutoff:continue
            by_person[ref['personID']].append((float(score),ref))
        candidates=[]
        for person,entries in by_person.items():
            entries.sort(key=lambda x:(-x[0],x[1]['faceID']))
            # Two different source photos support a person; same-photo refs do
            # not count as independent evidence. Acceptance still uses policy.
            support=[];versions=set()
            for score,ref in entries:
                if ref['versionID'] not in versions:
                    support.append((score,ref));versions.add(ref['versionID'])
            candidates.append({'personID':person,'similarity':min(1.,max(-1.,support[0][0])),
                               'referenceFaceIDs':[x[1]['faceID'] for x in support[:3]]})
        candidates.sort(key=lambda x:(-x['similarity'],x['personID']))
        if candidates:
            candidates[0]['margin']=max(0.,candidates[0]['similarity']-(candidates[1]['similarity'] if len(candidates)>1 else -1.))
        return candidates


def validate_policy(policy):
    result={**DEFAULT_POLICY,**policy}
    if any(not isinstance(result[k],(int,float)) or not math.isfinite(result[k]) or not 0<=result[k]<=1 for k in DEFAULT_POLICY):
        raise ValueError('Invalid identity policy')
    if result['suggestionSimilarity']>result['acceptSimilarity']:raise ValueError('Suggestion threshold exceeds acceptance')
    return {k:result[k] for k in DEFAULT_POLICY}


def group_unknown(faces, suggestion_people=None, threshold=.55):
    """Bounded representative clustering, O(faces * groups), no chained merges."""
    import numpy as np
    suggestion_people=suggestion_people or {};groups=[];member_vectors=[]
    ordered=sorted(faces,key=lambda f:(-f['quality'],f['id']))
    for face in ordered:
        emb=vector(face['embedding']);hint=suggestion_people.get(face['id'])
        # Named suggestions are a review inbox for that possible person, not a
        # claim that every member is one identity. The UI confirms selected
        # faces only; showing one card avoids repeatedly asking the same name.
        if hint is not None:
            existing=next((g for g in groups if g['hint']==hint),None)
            if existing is not None:
                existing['faces'].append(face)
                continue
        ranked=sorted(((float(emb@g['anchor']),i) for i,g in enumerate(groups) if g['hint']==hint),reverse=True)
        chosen=None
        if ranked and ranked[0][0]>=threshold and (len(ranked)<2 or ranked[0][0]-ranked[1][0]>=.04):
            group=groups[ranked[0][1]]
            # Sample-to-anchor check prevents transitive identity chains;
            # minimum compatibility additionally protects very diverse tails.
            sample=np.asarray(member_vectors[ranked[0][1]])
            if float((sample@emb).min())>=.30:chosen=ranked[0][1]
        if chosen is None:
            chosen=len(groups);groups.append({'anchor':emb,'faces':[],'hint':hint});member_vectors.append([])
        groups[chosen]['faces'].append(face)
        # Keep a bounded set of diverse guard vectors, not all pairwise scores.
        guards=member_vectors[chosen]
        if len(guards)<16 or (np.asarray(guards)@emb).max()<.7:
            if len(guards)<32:guards.append(emb)
    clusters=[]
    for group in groups:
        ids=sorted(f['id'] for f in group['faces']);cid='identity-group-'+digest(ids)[:28]
        for face in group['faces']:face['clusterID']=cid
        clusters.append({'id':cid,'minimumSimilarity':threshold if len(ids)>1 and group['hint'] is None else None})
    return clusters


def build_envelope(manifest, gallery, model, faces, processed, preview_root, policy):
    if gallery.get('format')!='xmediahub.people-foundation-gallery.v2' or gallery.get('libraryID')!=manifest.get('libraryID'):
        raise ValueError('Invalid reference gallery')
    policy=validate_policy(policy);refs,missing=reference_rows(gallery,faces,model['dimension'])
    matcher=Matcher(refs,model['dimension']);human={r['faceID'] for r in gallery['references']}
    excluded=set(gallery.get('excludedFaceIDs',[]));rejected=defaultdict(set)
    for row in gallery.get('rejections',[]):rejected[row['faceID']].add(row['personID'])
    ignored={p['id'] for p in gallery['people'] if p.get('ignored')}
    matches=[];suggestions=[];unknown=[];outcomes=Counter();suggestion_people={}
    for face in faces:
        face.pop('clusterID',None)
        if face['id'] in human:outcomes['human_reference']+=1;continue
        if face['id'] in excluded:outcomes['excluded_observation']+=1;continue
        if not face.get('embedding') or min(face.get('originalFacePixels',[100,100]))<24 or face['quality']<.25:
            outcomes['low_quality']+=1;continue
        candidates=matcher.rank(face,excluded_people=rejected[face['id']])
        best=candidates[0] if candidates else None
        if best and best['similarity']>=policy['acceptSimilarity'] and best['margin']>=policy['minMargin']:
            matches.append({'faceID':face['id'],**best});outcomes['ignored_match' if best['personID'] in ignored else 'matched']+=1;continue
        if best and best['personID'] not in ignored and best['similarity']>=policy['suggestionSimilarity']:
            suggestions.append({'faceID':face['id'],**best});suggestion_people[face['id']]=best['personID'];outcomes['suggestion']+=1
        else:outcomes['unknown']+=1
        if face['quality']>=.35 and min(face.get('originalFacePixels',[100,100]))>=48:unknown.append(face)
    clusters=group_unknown(unknown,suggestion_people)
    keys=['id','versionID','bbox','quality','preview','embedding','clusterID']
    exported=[{k:f[k] for k in keys if k in f} for f in faces]
    envelope={'format':'xmediahub.people-foundation.v2','libraryID':manifest['libraryID'],
              'runID':'identity-'+digest({'model':model,'gallery':gallery['galleryFingerprint'],'versions':sorted(processed),'policy':policy,
                                         'faceDigest':digest(exported)})[:32],
              'galleryFingerprint':gallery['galleryFingerprint'],'model':model,'previewRoot':str(preview_root),
              'processedVersionIDs':processed,'faces':exported,'clusters':clusters,'matches':matches,'suggestions':suggestions,
              'reviewFaceIDs':[f['id'] for f in unknown],
              'recognitionFaceIDs':[f['id'] for f in faces if f.get('embedding') and f['quality']>=.25
                                    and min(f.get('originalFacePixels',[100,100]))>=24],
              'policy':policy}
    report={'state':'awaiting_labels','processedImages':len(processed),'detectedFaces':len(faces),'referenceFaces':len(refs),
            'missingReferenceIDs':missing,'outcomes':dict(outcomes),'reviewFaces':len(unknown),
            'reviewGroups':len(clusters),'groupSizes':sorted(Counter(f.get('clusterID') for f in unknown).values(),reverse=True),
            'policy':policy,'model':model,'note':'Association counts are not accuracy measurements. No automatic matches become trusted references.'}
    return envelope,report


def match(args):
    manifest=load(args.manifest);gallery=load(args.gallery)
    model,faces,processed,failed=cached_faces(manifest,args.state)
    envelope,report=build_envelope(manifest,gallery,model,faces,processed,args.preview_mac_root,load(args.policy) if args.policy else {})
    report['unprocessedOrFailedImages']=len(failed);report['totalImages']=len(manifest['items'])
    write(Path(args.state)/'people.json',envelope);write(Path(args.state)/'recognition-report.json',report)
    write(Path(args.state)/'progress.json',report)
    print(json.dumps({k:v for k,v in report.items() if k not in ('missingReferenceIDs','groupSizes')},ensure_ascii=False))


def evaluate_gallery(gallery, faces, model, max_references=3):
    """Fixed enrollment, separate calibration/test photos; never train a model."""
    import numpy as np
    refs,missing=reference_rows(gallery,faces,model['dimension'])
    by_person=defaultdict(list)
    for ref in refs:by_person[ref['personID']].append(ref)
    # Stable photo-level partition shared across all people in a group photo.
    photo_keys={r['versionID']:digest({'split':20261204,'version':r['versionID']}) for r in refs}
    enrollment_photos={p for p,k in photo_keys.items() if int(k[:8],16)%10<4}
    for person,rows in sorted(by_person.items()):
        if not any(r['versionID'] in enrollment_photos for r in rows):
            enrollment_photos.add(min(rows,key=lambda r:photo_keys[r['versionID']])['versionID'])
    enrollment=[]
    for person,rows in sorted(by_person.items()):
        available=sorted([r for r in rows if r['versionID'] in enrollment_photos],key=lambda r:(-r['quality'],r['faceID']))
        chosen=[];seen_photos=set()
        while available and len(chosen)<max_references:
            if chosen:
                matrix=np.asarray([r['embedding'] for r in chosen])
                available.sort(key=lambda r:(float((matrix@r['embedding']).max()),-r['quality'],r['faceID']))
            row=available.pop(0)
            if row['versionID'] in seen_photos:continue
            if chosen and max(float(row['embedding']@r['embedding']) for r in chosen)>=.95:continue
            chosen.append(row);seen_photos.add(row['versionID'])
        enrollment.extend(chosen)
    matcher=Matcher(enrollment,model['dimension']);indexed={f['id']:f for f in faces}
    splits={'calibration':[],'test':[]};skipped_duplicates=[]
    for ref in refs:
        if ref['versionID'] in enrollment_photos:continue
        if len(enrollment) and float((matcher.matrix@ref['embedding']).max())>=.95:
            skipped_duplicates.append(ref['faceID']);continue
        split='calibration' if int(photo_keys[ref['versionID']][8:16],16)%2==0 else 'test'
        face=indexed[ref['faceID']];ranked=matcher.rank(face)
        absent=matcher.rank(face,excluded_people={ref['personID']})
        splits[split].append({'faceID':ref['faceID'],'versionID':ref['versionID'],'personID':ref['personID'],
                  'candidate':ranked[0] if ranked else None,'unknownCandidate':absent[0] if absent else None})
    # Remove close duplicate observations spanning calibration and test too.
    # Their labels are not used; this is a conservative leakage guard.
    calibration_matrix=np.asarray([vector(indexed[c['faceID']]['embedding']) for c in splits['calibration']])
    independent_test=[]
    for case in splits['test']:
        if len(calibration_matrix) and float((calibration_matrix@vector(indexed[case['faceID']]['embedding'])).max())>=.95:
            skipped_duplicates.append(case['faceID'])
        else:independent_test.append(case)
    splits['test']=independent_test
    calibration_impostors=[c['unknownCandidate']['similarity'] for c in splits['calibration'] if c['unknownCandidate']]
    policy={**DEFAULT_POLICY,'acceptSimilarity':round(min(.95,max(DEFAULT_POLICY['acceptSimilarity'],max(calibration_impostors,default=0)+.03)),4)}
    def metrics(cases):
        accepted=[c for c in cases if c['candidate'] and c['candidate']['similarity']>=policy['acceptSimilarity'] and c['candidate']['margin']>=policy['minMargin']]
        wrong=[c for c in accepted if c['candidate']['personID']!=c['personID']]
        false_unknown=[c for c in cases if c['unknownCandidate'] and c['unknownCandidate']['similarity']>=policy['acceptSimilarity'] and c['unknownCandidate']['margin']>=policy['minMargin']]
        return {'queries':len(cases),'accepted':len(accepted),'correctAccepted':len(accepted)-len(wrong),
                'wrongAccepted':len(wrong),'correctTop1':sum(c['candidate'] is not None and c['candidate']['personID']==c['personID'] for c in cases),
                'rejected':len(cases)-len(accepted),'simulatedUnknownFalseAccepted':len(false_unknown),
                'perPersonQueries':dict(Counter(c['personID'] for c in cases))}
    # Full-gallery cross-check is reported separately. Its queries are not an
    # independent test, and it cannot replace the fixed-reference test above.
    full=Matcher(refs,model['dimension']);full_cases=[]
    for ref in refs:
        ranked=full.rank(indexed[ref['faceID']],exclude_photo=True,duplicate_cutoff=.95)
        absent=full.rank(indexed[ref['faceID']],excluded_people={ref['personID']},exclude_photo=True,duplicate_cutoff=.95)
        full_cases.append({'faceID':ref['faceID'],'personID':ref['personID'],'candidate':ranked[0] if ranked else None,
                           'unknownCandidate':absent[0] if absent else None})
    return {'model':model,'references':len(refs),'missingReferenceIDs':missing,
            'referenceCounts':dict(Counter(r['personID'] for r in refs)),
            'fewReferenceProtocol':{'maximumReferencesPerPerson':max_references,'enrollmentFaceIDs':[r['faceID'] for r in enrollment],
              'enrollmentCounts':dict(Counter(r['personID'] for r in enrollment)),
              'enrollmentPhotoIDs':sorted(enrollment_photos),'calibration':metrics(splits['calibration']),
              'heldOutTest':metrics(splits['test']),'excludedNearDuplicates':len(skipped_duplicates),
              'cases':splits},
            'fullGalleryDiagnostic':metrics(full_cases),'suggestedPolicy':policy,
            'limitations':['All labels came from selected prior clusters and may be biased.',
               'Few-reference enrollment, calibration and test source photos are disjoint; near-duplicates to enrollment are excluded.',
               'Calibration uses only its own queries; held-out metrics use the frozen calibration policy.',
               'Full-gallery diagnostics are not independent accuracy and use more references than the few-shot test.',
               'Production gallery cardinality affects impostor scores; require a conservative full-gallery cross-check before publishing.',
               'People with few references or no held-out queries have insufficient validation coverage.',
               'Unregistered identities outside the current labels still require independent human validation.']}


def evaluate(args):
    manifest=load(args.manifest);gallery=load(args.gallery)
    model,faces,processed,failed=cached_faces(manifest,args.state)
    report=evaluate_gallery(gallery,faces,model)
    write(Path(args.state)/'evaluation.json',report);write(Path(args.state)/'suggested-policy.json',report['suggestedPolicy'])
    summary={k:v for k,v in report.items() if k not in ('referenceCounts','missingReferenceIDs','fewReferenceProtocol')}
    summary['fewReferenceProtocol']={k:v for k,v in report['fewReferenceProtocol'].items() if k not in ('enrollmentFaceIDs','enrollmentPhotoIDs','cases')}
    print(json.dumps(summary,ensure_ascii=False))


def main():
    p=argparse.ArgumentParser(description=__doc__);sub=p.add_subparsers(dest='command',required=True)
    extract_p=sub.add_parser('extract');extract_p.add_argument('--manifest',required=True);extract_p.add_argument('--gallery',required=True)
    extract_p.add_argument('--models',required=True);extract_p.add_argument('--state',required=True);extract_p.add_argument('--preview-root',required=True)
    extract_p.add_argument('--lease',required=True);extract_p.add_argument('--provider',choices=['cuda','cpu'],default='cuda')
    extract_p.add_argument('--gpu-memory-mb',type=int,default=512);extract_p.add_argument('--detection-size',type=int,default=1280)
    extract_p.add_argument('--limit',type=int,default=0);extract_p.add_argument('--references-only',action='store_true');extract_p.set_defaults(run=extract)
    for name,func in [('match',match),('evaluate',evaluate)]:
        child=sub.add_parser(name);child.add_argument('--manifest',required=True);child.add_argument('--gallery',required=True);child.add_argument('--state',required=True)
        if name=='match':child.add_argument('--preview-mac-root',required=True);child.add_argument('--policy')
        child.set_defaults(run=func)
    args=p.parse_args();args.run(args)


if __name__=='__main__':main()
