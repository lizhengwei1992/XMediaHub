#!/usr/bin/env python3
"""Resumable full audio coverage, conservative identities and single-speaker screening.

No identity is promoted to a human reference. Local Pyannote speaker channels
exist only within a ten-second window, never across chunks. No source is edited.
"""
import argparse
from collections import Counter, defaultdict
from datetime import datetime, timezone
import hashlib
import json
from pathlib import Path
import time
import wave
import uuid

from voice_seed_batch import command, fingerprint, sha, write_json
from voice_recognition_batch import AudioModels, evaluate_references, recognize, reference_eligibility, ranks

RECIPE = 'voice-full-pyannote-campp-v1'


def core_windows(duration_ms, size=60000):
    return [(a, min(a+size, duration_ms)) for a in range(0, duration_ms, size)]


def segmentation_decision(classes, overlap_probabilities, frame_seconds):
    """Powerset mapping: empty, S1, S2, S3, S1+S2, S1+S3, S2+S3.

    Reject even short secondary-speaker activity, and uncertain overlap posterior.
    'supported' means model evidence, not perfect real-world purity.
    """
    counts = Counter(int(v) for v in classes)
    active = sum(v for k, v in counts.items() if k)
    singles = [counts[k] for k in (1, 2, 3)]
    dominant = max(singles, default=0)
    secondary = sum(singles)-dominant
    overlap = sum(v for k, v in counts.items() if k>=4)
    suspicious = sum(float(p)>=.25 for p in overlap_probabilities)
    enough = active*frame_seconds>=.5 and active>=len(classes)*.4
    detected = overlap>0 or suspicious*frame_seconds>=.05
    multiple = detected or secondary*frame_seconds>=.05
    supported = enough and not multiple and dominant/max(1,active)>=.98
    return dict(singleSpeaker='supported' if supported else ('multiple' if multiple else 'unknown'),
        overlap='detected' if detected else 'not_detected',
        evidence=dict(activeSeconds=active*frame_seconds,overlapSeconds=overlap*frame_seconds,
          secondarySpeakerSeconds=secondary*frame_seconds,uncertainOverlapSeconds=suspicious*frame_seconds,
          dominantSpeakerFraction=dominant/max(1,active),localClassCounts=dict(counts)))


class SingleSpeakerModel:
    def __init__(self, path):
        import numpy as np
        import onnxruntime as ort
        self.np=np
        opts=ort.SessionOptions();opts.intra_op_num_threads=2;opts.inter_op_num_threads=1
        self.session=ort.InferenceSession(str(path),opts,providers=['CPUExecutionProvider'])
        self.meta=self.session.get_modelmeta().custom_metadata_map
        self.model_sha256=sha(path)
        assert [int(self.meta[k]) for k in ('sample_rate','window_size','num_speakers','powerset_max_classes','num_classes')]==[16000,160000,3,2,7]
        self.shift=int(self.meta['receptive_field_shift']);self.field=int(self.meta['receptive_field_size'])

    def screen(self, context, start, end):
        np=self.np
        assert 0<=start<end<=len(context) and end-start<=160000
        center=(start+end)//2
        origin=center-80000
        x=np.zeros(160000,dtype=np.float32)
        lo=max(0,origin);hi=min(len(context),origin+160000)
        x[lo-origin:hi-origin]=context[lo:hi]
        raw=self.session.run(None,{self.session.get_inputs()[0].name:x[None,None,:]})[0][0]
        probs=np.exp(raw-raw.max(axis=1,keepdims=True));probs/=probs.sum(axis=1,keepdims=True)
        centers=np.arange(len(raw))*self.shift+self.field/2+origin
        mask=(centers>=start)&(centers<end)
        result=segmentation_decision(raw[mask].argmax(axis=1).tolist(),probs[mask,4:].sum(axis=1).tolist(),self.shift/16000)
        result['evidence'].update(modelSHA256=self.model_sha256,
          contextSamples=160000,frameShiftSamples=self.shift,receptiveFieldSamples=self.field)
        return result


def apply_screen(quality, screen):
    q=dict(quality);q['metrics']=dict(q['metrics'])
    q['singleSpeaker']=screen['singleSpeaker'];q['overlap']=screen['overlap']
    for k,v in screen['evidence'].items():
        if isinstance(v,(int,float)):q['metrics']['segmentation'+k[0].upper()+k[1:]]=v
    q['method']='DNSMOS P.835; CAM++ consistency; Pyannote segmentation3.0 10s local powerset overlap/speaker-change screening; no enhancement/separation'
    q['reasons']=[x for x in q['reasons'] if '重叠仍需' not in x]
    if q['singleSpeaker']!='supported' and q['tier']=='good':q['tier']='review'
    q['reasons'].append('单人/重叠为神经模型估计，非纯净性保证；需试听' if q['singleSpeaker']=='supported' else '检测到多人、重叠或单人证据不足，不作克隆参考')
    return q


def reference_screen(args, models, segmenter, snapshot):
    import numpy as np
    refs=[];report=[]
    for r in snapshot['references']:
        p=Path(r['audioPath']);assert p.resolve().is_relative_to(args.previous_root.resolve())
        assert sha(p)==r['audioSHA256']
        audio=models.decode(p)
        # Reference clips fit one local model window; never infer across windows.
        screen=segmenter.screen(audio,0,len(audio)) if len(audio)<=160000 else dict(singleSpeaker='unknown',overlap='unknown',evidence={})
        q=apply_screen(models.quality(audio),screen)
        item=dict(r,quality=q,segmentationEvidence=screen['evidence'])
        why=reference_eligibility(item)
        if q['singleSpeaker']!='supported':why.append('single-speaker screening not supported')
        item['recognitionReferenceEligible']=not why;item['rejectionReasons']=why
        item['transcript']=models.transcribe(audio)
        report.append(item)
        if not why:refs.append(dict(item,_vector=models.embedding(audio)))
    if not refs:raise ValueError('No manually labeled single-speaker references remain')
    audit=evaluate_references(refs)
    previous=args.output/'reference-screening.json'
    if previous.exists():
        archive=args.output/('reference-screening-'+sha(previous)[:16]+'.json')
        if not archive.exists():archive.write_bytes(previous.read_bytes())
    write_json(previous,dict(referenceSetID=snapshot['referenceSetID'],references=report,audit=audit))
    np.save(args.output/'reference-embeddings.npy',np.asarray([r['_vector'] for r in refs]))
    write_json(args.output/'reference-order.json',[{k:v for k,v in r.items() if k!='_vector'} for r in refs])
    return refs,audit


def canary(args,models,segmenter,refs):
    import numpy as np
    chosen=[]
    for r in sorted(refs,key=lambda r:r['quality']['metrics']['dnsOvr'],reverse=True):
        if r['personID'] not in [x[0] for x in chosen]:chosen.append((r['personID'],models.decode(Path(r['audioPath']))))
        if len(chosen)==2:break
    assert len(chosen)==2
    a,b=[x[1][:64000] for x in chosen]
    n=min(len(a),len(b))
    waves=dict(silence=np.zeros(64000,dtype=np.float32),reference=a,reference_two=b,overlap=(a[:n]+b[:n])*.45,sequential=np.concatenate([a,b]))
    results={k:segmenter.screen(x,0,len(x)) for k,x in waves.items()}
    passed=(results['silence']['singleSpeaker']!='supported' and results['reference']['singleSpeaker']=='supported' and results['reference_two']['singleSpeaker']=='supported' and results['overlap']['overlap']=='detected' and results['sequential']['singleSpeaker']=='multiple')
    previous=args.output/'segmentation-canary.json'
    if previous.exists():
        archive=args.output/('segmentation-canary-'+sha(previous)[:16]+'.json')
        if not archive.exists():archive.write_bytes(previous.read_bytes())
    write_json(previous,dict(passed=passed,results=results,
      source='Synthetic silence, two different manually labeled and screening-supported references mixed simultaneously and concatenated; positive originals are not independent ground truth.',referencePeople=[x[0] for x in chosen],metadata=segmenter.meta))
    if not passed and not args.analysis_only:raise ValueError('Segmentation canary failed; do not claim clean speech')


def run_source(args,row,models,segmenter,refs,audit,snapshot):
    import numpy as np
    from faster_whisper.vad import get_speech_timestamps,VadOptions
    relative=row['relativePath'];path=args.source_root/relative
    assert path.resolve().is_relative_to(args.source_root.resolve())
    before=fingerprint(path);sid=hashlib.sha256((relative+before['edgeSHA256']).encode()).hexdigest()[:20]
    if before['size']!=row['fileSize'] or before['mtimeNS']!=row['mtimeNS']:raise ValueError('Source changed since inventory')
    record_path=args.output/'sources'/f'{sid}.json';vector_path=args.output/'sources'/f'{sid}.npy'
    compatible={sha(Path(__file__)),*args.compatible_script_sha}
    if record_path.exists():
        record=json.loads(record_path.read_text())
        if record['before']!=before:raise ValueError('Source changed since checkpoint')
        if record.get('state')=='complete' and not record.get('candidateErrors') and record['referenceSetID']==snapshot['referenceSetID'] and record.get('scriptSHA256') in compatible:return record
    duration=row['durationMs'];records=[];vectors=[];coverage=[];errors=[]
    partial=args.output/'sources'/f'{sid}.partial.json';partial_vectors=args.output/'sources'/f'{sid}.partial.npy'
    if partial.exists() and partial_vectors.exists():
        try:
            saved=json.loads(partial.read_text())
            saved_vectors=list(np.load(partial_vectors))
            if len(saved['candidates'])!=len(saved_vectors):raise ValueError('Checkpoint vector count mismatch')
            if saved.get('vectorsSHA256') and sha(partial_vectors)!=saved['vectorsSHA256']:raise ValueError('Checkpoint vector hash mismatch')
        except (OSError,EOFError,ValueError,KeyError):
            # Keep interrupted evidence; do not permanently wedge a source on
            # a vector/JSON pair interrupted between its two writes.
            suffix='.inconsistent-'+uuid.uuid4().hex[:8]
            partial.rename(partial.with_name(partial.name+suffix))
            partial_vectors.rename(partial_vectors.with_name(partial_vectors.name+suffix))
            saved=None;saved_vectors=[]
        if saved and saved['before']==before and saved['referenceSetID']==snapshot['referenceSetID'] and saved['scriptSHA256'] in compatible:
            records=saved['candidates'];coverage=saved['coverage'];errors=saved['candidateErrors'];vectors=saved_vectors
            if errors:
                # A decoded window is not fully analyzed if any model call failed.
                # Replay from the first failed core, preserving the earlier work.
                retry_core=min(int((x['startMs']+x['endMs'])/2)//60000*60000 for x in errors)
                retained=[(r,v) for r,v in zip(records,vectors) if (r['startMs']+r['endMs'])/2<retry_core]
                records=[r for r,v in retained];vectors=[v for r,v in retained]
                coverage=[w for w in coverage if w['endMs']<=retry_core];errors=[]
    for core_a,core_b in core_windows(duration):
        if coverage and core_b<=coverage[-1]['endMs']:continue
        core_started=time.monotonic()
        a=max(0,core_a-5000);b=min(duration,core_b+5000)
        pcm=np.frombuffer(command(['ffmpeg','-v','error','-nostdin','-threads','1','-ss',f'{a/1000:.3f}','-i',str(path),'-t',f'{(b-a)/1000:.3f}','-map','0:a:0','-vn','-f','f32le','-ac','1','-ar','16000','pipe:1']),dtype='<f4')
        if abs(len(pcm)/16-(b-a))>120:raise ValueError(f'Audio coverage duration mismatch: {relative} {a} {b} {len(pcm)/16}')
        turns=get_speech_timestamps(pcm,VadOptions(threshold=.65,min_speech_duration_ms=350,min_silence_duration_ms=180,speech_pad_ms=70,max_speech_duration_s=7.5),sampling_rate=16000)
        model_started=time.monotonic()
        coverage.append(dict(startMs=core_a,endMs=core_b,decodedStartMs=a,decodedEndMs=a+len(pcm)/16,vadCount=len(turns),decodeAndVADSeconds=model_started-core_started))
        for t in turns:
            start=a+round(t['start']/16);end=min(duration,a+round(t['end']/16));middle=(start+end)/2
            if not core_a<=middle<core_b or not 1000<=end-start<=9000:continue
            if records and start<records[-1]['endMs']:continue
            clip=pcm[t['start']:t['end']]
            try:
                v=models.embedding(clip);screen=segmenter.screen(pcm,t['start'],t['end']);q=apply_screen(models.quality(clip),screen)
                if args.analysis_only:
                    q['singleSpeaker']='unknown'
                    if q['tier']=='good':q['tier']='review'
                    q['reasons'].append('初步分析；等待第二分段模型交叉复核，暂不列为单人优选')
                sample_id=hashlib.sha256(f'{sid}:{start}:{end}:{RECIPE}'.encode()).hexdigest()[:24]
                sample=dict(id=sample_id,sourceID=sid,startMs=start,endMs=end,audioRelativePath=f'samples/{sample_id}.wav',quality=q)
                sample['segmentationEvidence']=screen
                analysis_path=args.output/'analysis-clips'/f'{sample_id}.wav'
                with wave.open(str(analysis_path),'wb') as f:
                    f.setnchannels(1);f.setsampwidth(2);f.setframerate(16000)
                    f.writeframes(np.clip(clip*32768,-32768,32767).astype('<i2').tobytes())
                sample['analysisAudioRelativePath']=str(analysis_path.relative_to(args.output))
                sample['recognition']=recognize(v,sample,refs,audit,snapshot['referenceSetID'])
                if q['singleSpeaker']!='supported' and sample['recognition']['status']=='matched':
                    sample['recognition']['status']='suggested';sample['recognition']['reasons'].append('单人证据不足，不能自动归类')
                sample['transcript']=models.transcribe(clip) if q['tier']!='poor' and screen['singleSpeaker']=='supported' else ''
                records.append(sample);vectors.append(v)
            except Exception as e:errors.append(dict(startMs=start,endMs=end,error=str(e)))
        coverage[-1]['modelSeconds']=time.monotonic()-model_started
        np.save(partial_vectors,np.asarray(vectors))
        write_json(partial,dict(before=before,referenceSetID=snapshot['referenceSetID'],scriptSHA256=sha(Path(__file__)),vectorsSHA256=sha(partial_vectors),candidates=records,coverage=coverage,candidateErrors=errors))
        write_json(args.output/f'progress-shard-{args.shard_index}.json',dict(state='analyzing',source=relative,sourcePositionMs=core_b,sourceDurationMs=duration,candidates=len(records)))
    after=fingerprint(path)
    if after!=before:raise ValueError('Source changed during analysis')
    np.save(vector_path,np.asarray(vectors))
    record=dict(state='complete',source=dict(id=sid,relativePath=relative,fileSize=before['size'],durationMs=duration),before=before,after=after,
      referenceSetID=snapshot['referenceSetID'],scriptSHA256=sha(Path(__file__)),coverage=coverage,candidates=records,candidateErrors=errors,audioStreams=row['audioStreams'])
    write_json(record_path,record)
    return record


def source_candidates_for_review(candidates):
    """Expose every clean unknown, all named hypotheses and a bounded noisy queue."""
    eligible=[x for x in candidates if x['quality']['tier']!='poor' and x['quality']['singleSpeaker']=='supported']
    named=[x for x in eligible if x['recognition']['status']!='unknown']
    unknown=[x for x in eligible if x['recognition']['status']=='unknown']
    clean_unknown=[x for x in unknown if x['quality']['tier']=='good']
    review_unknown=sorted([x for x in unknown if x['quality']['tier']!='good'],key=lambda x:x['quality']['metrics']['dnsOvr'],reverse=True)[:3]
    return named+clean_unknown+review_unknown


def valid_export(path, duration_ms, sample_rate, channels):
    """Reject truncated files left by a killed encoder before trusting a hash."""
    try:
        with wave.open(str(path),'rb') as f:
            if (f.getframerate(),f.getnchannels(),f.getsampwidth(),f.getcomptype())!=(sample_rate,channels,2,'NONE'):return False
            frames=f.getnframes()
            if abs(frames/sample_rate-duration_ms/1000)>.05:return False
            return len(f.readframes(frames))==frames*channels*2
    except (OSError,EOFError,wave.Error):return False


def publish_pending(args,records,snapshot,started):
    sources=[r['source'] for r in records];all_samples=[x for r in records for x in r['candidates']]
    # No clean single-speaker candidate is hidden merely for lacking a name.
    # Lower-quality unknowns are sampled for review; their full index is retained.
    chosen=[x for r in records for x in source_candidates_for_review(r['candidates'])]
    groups=defaultdict(list)
    streams={r['source']['id']:r['audioStreams'][0] for r in records}
    for i,s in enumerate(chosen):
        p=args.output/s['audioRelativePath'];source=next(x for x in sources if x['id']==s['sourceID'])
        stream=streams[s['sourceID']];rate=int(stream['sample_rate']);channels=stream['channels'];duration=s['endMs']-s['startMs']
        if not valid_export(p,duration,rate,channels):
            tmp=p.with_name(p.stem+'.incomplete-'+uuid.uuid4().hex[:8]+'.wav')
            command(['ffmpeg','-v','error','-nostdin','-y','-threads','1','-ss',f'{s["startMs"]/1000:.3f}','-i',str(args.source_root/source['relativePath']),'-t',f'{duration/1000:.3f}','-map','0:a:0','-vn','-c:a','pcm_s16le',str(tmp)])
            if not valid_export(tmp,duration,rate,channels):raise ValueError(f'Incomplete exported PCM: {tmp.name}')
            if p.exists():p.rename(p.with_name(p.stem+'.rejected-'+sha(p)[:12]+'.wav'))
            tmp.replace(p)
        s['audioSHA256']=sha(p)
        key=(s['recognition']['status'],s['recognition'].get('personID',s['id']))
        groups[key].append(s['id'])
        if i%100==0:print('EXPORT',i,len(chosen),flush=True)
    grouped=[]
    for ids in groups.values():
        for a in range(0,len(ids),12):
            chunk=ids[a:a+12];grouped.append(dict(id=hashlib.sha256('|'.join(chunk).encode()).hexdigest()[:20],sampleIDs=chunk))
    inventory=json.loads((args.output/'inventory.json').read_text())
    ledger=dict(videoCount=len(inventory['sources']),processedVideos=len(records),analyzedSeconds=sum(sum((w['endMs']-w['startMs'])/1000 for w in r['coverage']) for r in records),
      sourceStatuses=[dict(relativePath=r['relativePath'],status=r['status']) for r in inventory['sources']],
      candidateCount=len(all_samples),candidateErrorCount=sum(len(r['candidateErrors']) for r in records),candidateErrorsBySource={r['source']['id']:len(r['candidateErrors']) for r in records},exportedSamples=len(chosen),exportedStatusCounts=dict(Counter(x['recognition']['status'] for x in chosen)),elapsedSeconds=time.monotonic()-started)
    write_json(args.output/'coverage-ledger.json',ledger)
    write_json(args.output/'candidate-index.json',all_samples)
    for r in records:
        if fingerprint(args.source_root/r['source']['relativePath'])!=r['before']:raise ValueError('Source changed before publication')
    write_json(args.output/'provenance.json',dict(recipe=RECIPE,scriptSHA256=sha(Path(__file__)),
      sharedWorkerSHA256=sha(Path(__file__).with_name('voice_seed_batch.py')),recognitionWorkerSHA256=sha(Path(__file__).with_name('voice_recognition_batch.py')),
      referenceSetID=snapshot['referenceSetID'],referenceSnapshotSHA256=sha(args.references),segmentationModelSHA256=sha(args.segmentation),
      device='cpu',threads=2,coverage=ledger,modelManifest=json.loads((args.models/'download-manifest.json').read_text()),
      extraction='Original sample rate and channels, decoded PCM16. No enhancement or waveform speaker separation.',
      limitations=['Neural single-speaker/overlap screening is fallible, especially children and background speech.','Identity similarities are not calibrated probabilities.','All candidate features remain in sources/*.npy; UI includes all supported named hypotheses, every good-quality supported unknown and 3 additional review-quality unknowns per source.']))
    manifest=dict(format='xmediahub.voice-seeds.v1',batchID=args.batch_id,createdAt=datetime.now(timezone.utc).isoformat(timespec='seconds'),title='媒体资料库 · 全库声音分类',sourceLabel='媒体资料库',method=RECIPE,
      coverage=dict(videoCount=len(records),analyzedSeconds=ledger['analyzedSeconds'],description=f'完整音轨扫描 {len(records)} 个原视频；排除重复代理。声音纯净性与身份为模型评估，未自动写入人工标注。'),sources=sources,samples=chosen,groups=grouped,
      cloneDemoManifestRelativePath='clone-demo/manifest.json')
    write_json(args.output/'manifest.pending.json',manifest)
    write_json(args.output/'progress.json',dict(state='awaiting_reference_revalidation',**ledger))


def main():
    p=argparse.ArgumentParser();p.add_argument('--source-root',type=Path,required=True);p.add_argument('--previous-root',type=Path,required=True)
    p.add_argument('--references',type=Path,required=True);p.add_argument('--output',type=Path,required=True);p.add_argument('--models',type=Path,required=True)
    p.add_argument('--sensevoice',type=Path,required=True);p.add_argument('--segmentation',type=Path,required=True);p.add_argument('--batch-id',required=True)
    p.add_argument('--references-only',action='store_true');p.add_argument('--max-sources',type=int);p.add_argument('--analysis-only',action='store_true')
    p.add_argument('--shard-count',type=int,default=1);p.add_argument('--shard-index',type=int,default=0)
    p.add_argument('--compatible-script-sha',action='append',default=[]);p.add_argument('--use-screened-references',action='store_true')
    args=p.parse_args();started=time.monotonic();args.output.mkdir(parents=True,exist_ok=True)
    for d in ['sources','samples','analysis-clips','errors']:(args.output/d).mkdir(exist_ok=True)
    assert 0<=args.shard_index<args.shard_count<=4
    if (args.output/'manifest.json').exists():raise ValueError('Published batch is immutable')
    snapshot=json.loads(args.references.read_text());models=AudioModels(args.models,args.sensevoice);segmenter=SingleSpeakerModel(args.segmentation)
    if args.use_screened_references:
        import numpy as np
        report=json.loads((args.output/'reference-screening.json').read_text());assert report['referenceSetID']==snapshot['referenceSetID']
        refs=json.loads((args.output/'reference-order.json').read_text());vectors=np.load(args.output/'reference-embeddings.npy')
        refs=[dict(r,_vector=v) for r,v in zip(refs,vectors)];audit=report['audit']
    else:
        refs,audit=reference_screen(args,models,segmenter,snapshot)
        canary(args,models,segmenter,refs)
    print('REFERENCES_READY',json.dumps(audit['people'],ensure_ascii=False),flush=True)
    if args.references_only:return
    rows=json.loads((args.output/'inventory.json').read_text())['sources'];records=[]
    rows=rows[:args.max_sources] if args.max_sources else rows
    for i,row in enumerate(rows):
        if i%args.shard_count!=args.shard_index:continue
        if row['status']=='no_audio':continue
        if row['status']!='audio':raise ValueError('Inventory contains probe failure')
        if len(row['audioStreams'])!=1:raise ValueError('Multiple audio streams require explicit full coverage handling')
        try:
            record=run_source(args,row,models,segmenter,refs,audit,snapshot);records.append(record)
            print('SOURCE',i+1,len(rows),row['relativePath'],len(record['candidates']),round(time.monotonic()-started,1),flush=True)
        except Exception as e:
            write_json(args.output/'errors'/(hashlib.sha256(row['relativePath'].encode()).hexdigest()[:20]+'.json'),dict(source=row,error=str(e),createdAt=datetime.now(timezone.utc).isoformat()))
            print('SOURCE_ERROR',i+1,row['relativePath'],str(e),flush=True)
    if args.analysis_only:
        write_json(args.output/f'analysis-complete-shard-{args.shard_index}.json',dict(sources=len(records),shardCount=args.shard_count,shardIndex=args.shard_index,candidateCount=sum(len(r['candidates']) for r in records),candidateErrorCount=sum(len(r['candidateErrors']) for r in records),elapsedSeconds=time.monotonic()-started))
        print('ANALYSIS_COMPLETE',len(records),flush=True)
    else:publish_pending(args,records,snapshot,started)


if __name__=='__main__':main()
