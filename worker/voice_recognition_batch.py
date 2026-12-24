#!/usr/bin/env python3
"""CPU-only voice discovery with explicitly reviewed reference voices.

Machine matches never become manual reviews or training references. Unknown voices
remain anonymous; cosine scores are not probabilities. No overlap separator runs.
"""
import argparse
from collections import defaultdict, Counter
from datetime import datetime, timezone
import hashlib
import importlib.metadata
import json
import math
from pathlib import Path
import time
import wave

from voice_seed_batch import command, complete_link_groups, fingerprint, quality_tier, sha, write_json

RECIPE = 'voice-recognition-campp-dnsmos-v1'
RULES = dict(referenceMinSeconds=1.8, referenceMinOvr=2.2, referenceMinSig=3., referenceMinConsistency=.50,
             matchedScore=.78, matchedMargin=.12, supportSimilarity=.70, minSupportingReferences=2,
             suggestedScore=.60, suggestedMargin=.08)


def overlaps(a, b, c, d):
    return a < d and c < b


def fresh_windows(duration_ms, exclusions, max_windows=2, length_ms=60000):
    """Whole new windows, never re-label previously analyzed time as new coverage."""
    chosen = []
    length = min(duration_ms, length_ms)
    if length < 8000:
        return []
    for fraction in (.10, .35, .65, .90, .03, .25, .75):
        start = max(0, min(duration_ms-length, round(duration_ms*fraction-length/2)))
        end = start + length
        if all(not overlaps(start, end, a, b) for a, b in exclusions + chosen):
            chosen.append((start, end))
        if len(chosen) == max_windows:
            break
    return chosen


def reference_eligibility(reference):
    q = reference['quality']; m = q['metrics']; reasons = []
    if m.get('durationSeconds', 0) < RULES['referenceMinSeconds']:
        reasons.append('参考片段过短')
    if m.get('dnsOvr', 0) < RULES['referenceMinOvr'] or m.get('dnsSig', 0) < RULES['referenceMinSig']:
        reasons.append('参考音质估计不足')
    if not m.get('halfReliability', 0) or m.get('halfSimilarity', 0) < RULES['referenceMinConsistency']:
        reasons.append('前后声音一致性不足或未评估')
    if m.get('clipFraction', 1) > .001 or m.get('rmsDBFS', -100) < -38:
        reasons.append('削波或响度不足')
    if q.get('overlap') == 'detected' or q.get('tier') == 'poor':
        reasons.append('已检测到重叠或低质量')
    return reasons


def ranks(vector, references, skip_sample=None, skip_source=None, candidate=None):
    by_person = defaultdict(list)
    for r in references:
        if r['sampleID'] == skip_sample or r['sourceID'] == skip_source:
            continue
        if candidate and r['sourceID'] == candidate['sourceID'] and overlaps(
                r['startMs'],r['endMs'],candidate['startMs'],candidate['endMs']):
            continue
        by_person[r['personID']].append((float(vector @ r['_vector']), r))
    result = []
    for person_id, entries in by_person.items():
        entries.sort(key=lambda x:x[0], reverse=True)
        top = entries[:2]
        result.append(dict(personID=person_id,personName=entries[0][1]['personName'],
                           score=sum(x[0] for x in top)/len(top), entries=entries))
    return sorted(result,key=lambda x:x['score'],reverse=True)


def evaluate_references(references):
    rows = []
    for r in references:
        for method in ('leave_one_clip_out','leave_one_source_out'):
            ranked = ranks(r['_vector'],references,skip_sample=r['sampleID'],
                           skip_source=r['sourceID'] if method.endswith('source_out') else None,candidate=r)
            same_present = any(x['personID']==r['personID'] for x in ranked)
            row = dict(sampleID=r['sampleID'],personID=r['personID'],personName=r['personName'],method=method,
                       evaluable=same_present, correct=same_present and bool(ranked) and ranked[0]['personID']==r['personID'])
            if ranked:
                row.update(score=ranked[0]['score'], predictedPersonID=ranked[0]['personID'],
                           margin=ranked[0]['score']-(ranked[1]['score'] if len(ranked)>1 else ranked[0]['score']))
            rows.append(row)
    people = {}
    for person_id in sorted({r['personID'] for r in references}):
        own = [r for r in references if r['personID']==person_id]
        tests = [r for r in rows if r['personID']==person_id]
        loo = [r for r in tests if r['method']=='leave_one_clip_out' and r['evaluable']]
        loso = [r for r in tests if r['method']=='leave_one_source_out' and r['evaluable']]
        passed = len(own)>=3 and len({r['sourceID'] for r in own})>=2 and bool(loo) and bool(loso) and all(r['correct'] for r in loo+loso)
        people[person_id] = dict(personName=own[0]['personName'],usableReferences=len(own),
            distinctSources=len({r['sourceID'] for r in own}),looEvaluated=len(loo),looCorrect=sum(r['correct'] for r in loo),
            losoEvaluated=len(loso),losoCorrect=sum(r['correct'] for r in loso),automaticMatchEligible=passed)
    return dict(people=people,tests=rows,
                note='Reference-only held-out diagnostics, not accuracy measured on unseen videos. Each query excludes itself; source hold-out excludes all same-source references.')


def recognize(vector, sample, references, audit, reference_set_id):
    ranked = ranks(vector,references,candidate=sample)
    result = dict(status='unknown',score=0.,margin=0.,referenceCount=0,referenceSetID=reference_set_id,
                  method='CAM++ top-two reference mean cosine; quality/held-out/source-support gates; cosine is not a probability', reasons=[])
    if not ranked:
        result['reasons']=['没有足够的已确认参考']; return result
    top = ranked[0]; runner = ranked[1]['score'] if len(ranked)>1 else top['score']
    margin = top['score']-runner
    result.update(score=top['score'],margin=margin,referenceCount=len(top['entries']))
    q=sample['quality']; m=q['metrics']
    sufficient = not reference_eligibility(sample)
    support = [r for score,r in top['entries'] if score >= RULES['supportSimilarity']]
    matched = (sufficient and audit['people'][top['personID']]['automaticMatchEligible']
               and top['score']>=RULES['matchedScore'] and margin>=RULES['matchedMargin']
               and len(support)>=RULES['minSupportingReferences'] and len({r['sourceID'] for r in support})>=2)
    suggested = (m.get('durationSeconds',0)>=1.8 and q['tier']!='poor'
                 and top['score']>=RULES['suggestedScore'] and margin>=RULES['suggestedMargin'])
    if matched or suggested:
        result.update(status='matched' if matched else 'suggested',personID=top['personID'],personName=top['personName'])
        result['reasons']=['多参考声学匹配，仅为机器判断；未写入人工标注' if matched else '与已标注声音相似，仍需你试听确认']
        if not audit['people'][top['personID']]['automaticMatchEligible']:
            result['reasons'].append('该人物的跨来源参考或留出验证不足，不能自动确认')
        if not sufficient:
            result['reasons'].append('片段音质或前后音色稳定性不足，降为建议')
    else:
        result['reasons']=['相似度、人物间差距或片段信息不足，保留未知供打标']
    return result


class AudioModels:
    def __init__(self, models, sensevoice):
        import numpy as np
        import sherpa_onnx
        import onnxruntime as ort
        self.np = np
        self.extractor = sherpa_onnx.SpeakerEmbeddingExtractor(sherpa_onnx.SpeakerEmbeddingExtractorConfig(
            model=str(models/'3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx'),num_threads=2,provider='cpu'))
        opts=ort.SessionOptions(); opts.intra_op_num_threads=2;opts.inter_op_num_threads=1
        self.dns=ort.InferenceSession(str(models/'dnsmos.onnx'),opts,providers=['CPUExecutionProvider'])
        self.asr=sherpa_onnx.OfflineRecognizer.from_sense_voice(model=str(sensevoice/'model.int8.onnx'),
            tokens=str(sensevoice/'tokens.txt'),num_threads=2,use_itn=True,language='zh',provider='cpu')

    def decode(self,path):
        return self.np.frombuffer(command(['ffmpeg','-v','error','-threads','1','-i',str(path),'-f','f32le','-ac','1','-ar','16000','pipe:1']),dtype='<f4')

    def embedding(self,audio):
        s=self.extractor.create_stream();s.accept_waveform(16000,self.np.ascontiguousarray(audio));s.input_finished()
        if not self.extractor.is_ready(s): raise ValueError('Insufficient audio')
        v=self.np.asarray(self.extractor.compute(s),dtype=self.np.float32); norm=self.np.linalg.norm(v)
        if not self.np.all(self.np.isfinite(v)) or norm<1e-8: raise ValueError('Invalid embedding')
        return v/norm

    def quality(self,audio):
        np=self.np;duration=len(audio)/16000
        x=np.tile(audio,math.ceil(144160/len(audio)))[:144160]
        sig,bak,ovr=self.dns.run(None,{self.dns.get_inputs()[0].name:x[None].astype(np.float32)})[0][0]
        reliable=int(duration>=1.8)
        consistency=float(self.embedding(audio[:len(audio)//2]) @ self.embedding(audio[len(audio)//2:])) if reliable else 0.
        m=dict(durationSeconds=duration,clipFraction=float(np.mean(np.abs(audio)>=32767/32768)),
          rmsDBFS=float(20*np.log10(max(float(np.sqrt(np.mean(audio**2))),1e-8))),
          dnsSig=float(np.polyval([-.08397278,1.22083953,.0052439],sig)),
          dnsBak=float(np.polyval([-.13166888,1.60915514,-.39604546],bak)),
          dnsOvr=float(np.polyval([-.06766283,1.11546468,.04602535],ovr)),
          halfSimilarity=consistency,halfReliability=reliable)
        tier,reasons=quality_tier(m)
        return dict(tier=tier,reasons=reasons,metrics=m,overlap='unknown',
                    method='DNSMOS P.835 + 16kHz analysis PCM + CAM++ consistency; no overlap detector or source separation')

    def transcribe(self,audio):
        s=self.asr.create_stream();s.accept_waveform(16000,audio);self.asr.decode_stream(s);return s.result.text


def select_candidates(candidates, vectors, maximum):
    """Balance named hypotheses and unknowns, preserve different source recordings."""
    known=defaultdict(list);unknown=[]
    for i,s in enumerate(candidates):
        if s['quality']['tier']=='poor': continue
        r=s['recognition']
        if r['status'] in ('matched','suggested'): known[r['personID']].append(i)
        else: unknown.append(i)
    def key(i):
        s=candidates[i];m=s['quality']['metrics']
        return (s['recognition']['status']=='matched',m['durationSeconds']>=1.8,m['dnsOvr'],s['recognition']['score'])
    for indices in known.values(): indices.sort(key=key,reverse=True)
    unknown.sort(key=key,reverse=True)
    selected=[]; known_budget=maximum-min(24,len(unknown))
    while any(known.values()) and len(selected)<known_budget:
        for person_id in sorted(known):
            if known[person_id] and len(selected)<known_budget: selected.append(known[person_id].pop(0))
    remaining_unknown=list(unknown)
    # Spread the initial unknown tranche across sources; no identity inference here.
    for i in unknown:
        if len(selected)>=maximum: break
        if not any(candidates[i]['sourceID']==candidates[j]['sourceID'] and candidates[j]['recognition']['status']=='unknown' for j in selected):
            selected.append(i);remaining_unknown.remove(i)
    remaining=[i for bucket in known.values() for i in bucket]+remaining_unknown
    remaining.sort(key=key,reverse=True)
    selected.extend(remaining[:max(0,maximum-len(selected))])
    return selected


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--source-root',type=Path,required=True)
    parser.add_argument('--previous-root',type=Path,required=True)
    parser.add_argument('--references',type=Path,required=True)
    parser.add_argument('--output',type=Path,required=True)
    parser.add_argument('--models',type=Path,required=True)
    parser.add_argument('--sensevoice',type=Path,required=True)
    parser.add_argument('--batch-id',required=True)
    parser.add_argument('--new-folder',default='20260912')
    parser.add_argument('--new-videos',type=int,default=12)
    parser.add_argument('--target-samples',type=int,default=80)
    parser.add_argument('--audit-only',action='store_true')
    args=parser.parse_args()
    if not 1<=args.new_videos<=30 or not 1<=args.target_samples<=150: parser.error('bounded batch required')
    import numpy as np
    from faster_whisper.vad import get_speech_timestamps,VadOptions
    start_time=time.monotonic();root=args.source_root.resolve(strict=True)
    if (args.output/'manifest.json').exists(): raise ValueError('Published batch is immutable')
    args.output.mkdir(parents=True,exist_ok=True)
    for sub in ('analysis','samples'): (args.output/sub).mkdir(exist_ok=True)
    snapshot=json.loads(args.references.read_text()); snapshot_hash=sha(args.references)
    models=AudioModels(args.models,args.sensevoice)
    refs=[];reference_report=[]
    for r in snapshot['references']:
        p=Path(r['audioPath']).resolve(strict=True)
        if not p.is_relative_to(args.previous_root.resolve(strict=True)): raise ValueError('Reference path outside approved derived root')
        if sha(p)!=r['audioSHA256']: raise ValueError('Reference hash mismatch')
        reasons=reference_eligibility(r)
        reference_report.append(dict(sampleID=r['sampleID'],personID=r['personID'],personName=r['personName'],eligible=not reasons,reasons=reasons))
        if not reasons:
            refs.append(dict(r,_vector=models.embedding(models.decode(p))))
    if not refs: raise ValueError('No reference is eligible for matching')
    audit=evaluate_references(refs)
    audit.update(referenceSetID=snapshot['referenceSetID'],referenceSnapshotSHA256=snapshot_hash,
                 rules=RULES,references=reference_report)
    write_json(args.output/'reference-audit.json',audit)
    print('REFERENCE_AUDIT',json.dumps(audit['people'],ensure_ascii=False),flush=True)
    if args.audit_only: return
    exclusions=defaultdict(list)
    for x in snapshot['excludedIntervals']: exclusions[x['relativePath']].append((x['startMs'],x['endMs']))
    # Include every prior analyzed time window, including exploratory unpublished-to-UI batches.
    prior_manifests=sorted(args.previous_root.glob('*/manifest.json'))
    for manifest_path in prior_manifests:
        manifest=json.loads(manifest_path.read_text()); mapping={s['id']:s['relativePath'] for s in manifest['sources']}
        provenance_path=manifest_path.parent/'provenance.json'
        if provenance_path.exists():
            for w in json.loads(provenance_path.read_text()).get('windows',[]):
                if w['sourceID'] in mapping: exclusions[mapping[w['sourceID']]].append((w['startMs'],w['endMs']))
        for s in manifest['samples']:
            exclusions[mapping[s['sourceID']]].append((s['startMs'],s['endMs']))
    new_root=(root/args.new_folder).resolve(strict=True)
    if not new_root.is_relative_to(root): raise ValueError('New folder escaped source root')
    new_all=sorted(p for p in new_root.glob('*.MP4'))
    chosen_new=[new_all[i] for i in sorted({round(i*(len(new_all)-1)/max(1,min(args.new_videos,len(new_all))-1)) for i in range(min(args.new_videos,len(new_all)))})] if new_all else []
    paths=sorted((root/'20260830').glob('*.MP4'))+chosen_new
    sources=[];records=[];windows=[];candidates=[];vectors=[]
    for path in paths:
        if not path.resolve(strict=True).is_relative_to(root): raise ValueError('Source escaped root')
        relative=path.relative_to(root).as_posix();before=fingerprint(path)
        probe=json.loads(command(['ffprobe','-v','error','-show_format','-show_streams','-of','json',str(path)]))
        audio=[x for x in probe['streams'] if x['codec_type']=='audio']
        if not audio: continue
        duration_ms=round(float(probe['format']['duration'])*1000)
        selected_windows=fresh_windows(duration_ms,exclusions[relative])
        if not selected_windows: continue
        source_id=hashlib.sha256((relative+before['edgeSHA256']).encode()).hexdigest()[:20]
        sources.append(dict(id=source_id,relativePath=relative,fileSize=before['size'],durationMs=duration_ms))
        records.append(dict(id=source_id,path=str(path),before=before,formatStart=probe['format'].get('start_time'),audio=audio[0]))
        for wi,(a,b) in enumerate(selected_windows):
            analysis_path=args.output/'analysis'/f'{source_id}-{wi}.wav'
            command(['ffmpeg','-v','error','-nostdin','-y','-threads','1','-ss',f'{a/1000:.3f}','-i',str(path),
                     '-t',f'{(b-a)/1000:.3f}','-map','0:a:0','-vn','-ac','1','-ar','16000','-c:a','pcm_s16le',str(analysis_path)])
            with wave.open(str(analysis_path)) as wav: pcm=np.frombuffer(wav.readframes(wav.getnframes()),dtype='<i2').astype(np.float32)/32768
            vad=get_speech_timestamps(pcm,VadOptions(threshold=.65,min_speech_duration_ms=250,min_silence_duration_ms=180,
                            speech_pad_ms=100,max_speech_duration_s=6.),sampling_rate=16000)
            windows.append(dict(sourceID=source_id,startMs=a,endMs=a+round(len(pcm)/16),vadCount=len(vad)))
            long=[x for x in vad if 1.8<=(x['end']-x['start'])/16000<=6.5]
            short=[x for x in vad if .8<=(x['end']-x['start'])/16000<1.8]
            for turn in long[:20]+short[:2]:
                start_ms=a+round(turn['start']/16);end_ms=min(duration_ms,a+round(turn['end']/16))
                if end_ms<=start_ms or any(overlaps(start_ms,end_ms,c,d) for c,d in exclusions[relative]): continue
                segment=pcm[turn['start']:turn['end']]
                try:
                    vector=models.embedding(segment);quality=models.quality(segment)
                except Exception as error:
                    print('candidate_error',source_id,str(error),flush=True);continue
                sid=hashlib.sha256(f'{source_id}:{start_ms}:{end_ms}:{RECIPE}:{snapshot["referenceSetID"]}'.encode()).hexdigest()[:24]
                sample=dict(id=sid,sourceID=source_id,startMs=start_ms,endMs=end_ms,audioRelativePath=f'samples/{sid}.wav',quality=quality)
                sample['recognition']=recognize(vector,sample,refs,audit,snapshot['referenceSetID'])
                candidates.append(sample);vectors.append(vector)
            print('WINDOW',len(sources),len(windows),'candidates',len(candidates),flush=True)
            write_json(args.output/'progress.json',dict(state='analyzing',sources=len(sources),windows=len(windows),candidates=len(candidates)))
        records[-1]['after']=fingerprint(path)
        if records[-1]['after']!=before: raise ValueError('Source changed during analysis')
    if not candidates: raise ValueError('No new speech candidates')
    np.save(args.output/'analysis'/'embeddings.npy',np.asarray(vectors))
    np.save(args.output/'analysis'/'reference-embeddings.npy',np.asarray([r['_vector'] for r in refs]))
    write_json(args.output/'analysis'/'reference-order.json',[{k:v for k,v in r.items() if k!='_vector'} for r in refs])
    write_json(args.output/'analysis'/'candidates.json',candidates)
    indices=select_candidates(candidates,vectors,args.target_samples)
    selected=[]
    recognition_evidence=[]
    for i in indices:
        sample=candidates[i];source=next(x for x in sources if x['id']==sample['sourceID'])
        p=args.output/sample['audioRelativePath']
        command(['ffmpeg','-v','error','-nostdin','-y','-threads','1','-ss',f'{sample["startMs"]/1000:.3f}',
                 '-i',str(root/source['relativePath']),'-t',f'{(sample["endMs"]-sample["startMs"])/1000:.3f}',
                 '-map','0:a:0','-vn','-c:a','pcm_s16le',str(p)])
        sample['transcript']=models.transcribe(models.decode(p));sample['audioSHA256']=sha(p);selected.append(sample)
        ranked=ranks(vectors[i],refs,candidate=sample)
        recognition_evidence.append(dict(sampleID=sample['id'],qualityEligible=not reference_eligibility(sample),
            rankings=[dict(personID=r['personID'],score=r['score'],references=[dict(sampleID=ref['sampleID'],
                sourceID=ref['sourceID'],startMs=ref['startMs'],endMs=ref['endMs'],score=score,
                supports=score>=RULES['supportSimilarity']) for score,ref in r['entries']]) for r in ranked]))
        print('EXPORT',len(selected),sample['recognition']['status'],flush=True)
    # Named hypotheses are grouped by their machine status, never written as manual identity.
    named=defaultdict(list);unknown=[]
    for i in indices:
        r=candidates[i]['recognition']
        if r['status']=='unknown':unknown.append(i)
        else:named[(r['status'],r['personID'])].append(i)
    grouped=list(named.values())
    if unknown:
        grouped.extend([[unknown[j] for j in g] for g in complete_link_groups([vectors[i] for i in unknown],.60)])
    groups=[]
    for group in grouped:
        for start in range(0,len(group),8):
            ids=[candidates[i]['id'] for i in group[start:start+8]]
            gid=hashlib.sha256(('|'.join(sorted(ids))+RECIPE).encode()).hexdigest()[:20]
            groups.append(dict(id=gid,sampleIDs=ids))
    for record in records:
        record['afterExport']=fingerprint(Path(record['path']))
        if record['afterExport']!=record['before']:raise ValueError('Source changed before publication')
    if sha(args.references)!=snapshot_hash:raise ValueError('Reference snapshot changed while computing')
    for r in refs:
        if sha(Path(r['audioPath']))!=r['audioSHA256']:raise ValueError('Reference audio changed')
    manifest=dict(format='xmediahub.voice-seeds.v1',batchID=args.batch_id,createdAt=datetime.now(timezone.utc).isoformat(timespec='seconds'),
        title='媒体资料库 · 已标注声音的扩展识别',sourceLabel='媒体资料库',method=RECIPE+'; CPU CAM++ reference matching; no confirmed machine identities',
        coverage=dict(videoCount=len(sources),analyzedSeconds=sum((w['endMs']-w['startMs'])/1000 for w in windows),
          description=f'新增抽样 {len(sources)} 个视频、{len(windows)} 个未分析窗口；识别为机器建议，未知保留，非全库识别；重叠未检测。'),
        sources=sources,groups=groups,samples=selected)
    provenance=dict(batchID=args.batch_id,recipeVersion=RECIPE,scriptSHA256=sha(Path(__file__)),sharedWorkerSHA256=sha(Path(__file__).with_name('voice_seed_batch.py')),
        device='cpu',threads=2,models=json.loads((args.models/'download-manifest.json').read_text()),sources=records,windows=windows,
        priorBatches=[p.parent.name for p in prior_manifests],exclusions=dict(exclusions),referenceSnapshotSHA256=snapshot_hash,
        referenceSetID=snapshot['referenceSetID'],libraryID=snapshot['libraryID'],rules=RULES,referenceAudit=audit,
        candidateCount=len(candidates),exportedGroups=len(groups),statusCounts=dict(Counter(s['recognition']['status'] for s in selected)),
        elapsedSeconds=time.monotonic()-start_time,sampleHashes={s['audioRelativePath']:s['audioSHA256'] for s in selected},
        extraction='Original audio stream decoded to PCM s16le at original sample rate/channels; no denoising, gain or time stretch',
        limits=['No overlap detector/separator; mixed/rapid-turn speech can survive VAD.','Reference hold-out is not independent real-world accuracy.'])
    write_json(args.output/'provenance.json',provenance)
    write_json(args.output/'recognition-evidence.json',recognition_evidence)
    write_json(args.output/'manifest.pending.json',manifest)
    write_json(args.output/'progress.json',dict(state='awaiting_reference_revalidation',samples=len(selected),groups=len(groups),statusCounts=provenance['statusCounts']))
    print('READY_FOR_REVALIDATION',json.dumps(provenance['statusCounts']),time.monotonic()-start_time,flush=True)


if __name__=='__main__':main()
