#!/usr/bin/env python3
"""Finish a fully covered scan using two segmentation weight sets and fresh labels.

Reads retained candidate PCM/features; original videos are only re-read for the
selected source-rate exports. No guessed identity becomes a human reference.
"""
import argparse
from collections import Counter
import copy
import hashlib
import inspect
import json
from pathlib import Path
import time
import wave

from voice_full_scan import SingleSpeakerModel, segmentation_decision, apply_screen, publish_pending
from voice_recognition_batch import AudioModels, reference_eligibility
from voice_reference_calibration import build_calibration, digest, recognize
from voice_seed_batch import quality_tier, sha, write_json


def combine(primary, secondary):
    both=(primary['singleSpeaker']=='supported' and secondary['singleSpeaker']=='supported')
    multiple=any(x['singleSpeaker']=='multiple' for x in [primary,secondary])
    return dict(singleSpeaker='supported' if both else ('multiple' if multiple else 'unknown'),
      overlap='detected' if any(x['overlap']=='detected' for x in [primary,secondary]) else 'not_detected',
      evidence={})


def load_pcm(path):
    import numpy as np
    with wave.open(str(path)) as f:
        assert f.getframerate()==16000 and f.getnchannels()==1 and f.getsampwidth()==2
        frames=f.getnframes();raw=f.readframes(frames)
        if frames<=0 or len(raw)!=frames*2:raise ValueError(f'Truncated analysis PCM: {path.name}')
        return np.frombuffer(raw,dtype='<i2').astype(np.float32)/32768


def main():
    import numpy as np
    p=argparse.ArgumentParser();p.add_argument('--source-root',type=Path,required=True);p.add_argument('--previous-root',type=Path,required=True)
    p.add_argument('--references',type=Path,required=True);p.add_argument('--output',type=Path,required=True);p.add_argument('--models',type=Path,required=True)
    p.add_argument('--sensevoice',type=Path,required=True);p.add_argument('--segmentation',type=Path,required=True);p.add_argument('--second-segmentation',type=Path,required=True);p.add_argument('--batch-id',required=True)
    args=p.parse_args();started=time.monotonic();root=args.output
    if (root/'manifest.json').exists():raise ValueError('Published batch is immutable')
    inventory=json.loads((root/'inventory.json').read_text())
    completed=[json.loads(f.read_text()) for f in sorted((root/'sources').glob('*.json')) if not f.name.endswith('.partial.json')]
    expected={r['relativePath'] for r in inventory['sources'] if r['status']=='audio'}
    actual={r['source']['relativePath'] for r in completed if r['state']=='complete'}
    if expected!=actual:raise ValueError(f'Coverage incomplete: expected {len(expected)} complete {len(actual)} missing {len(expected-actual)}')
    if any(r['candidateErrors'] for r in completed):raise ValueError('Candidate model errors must be resolved or explicitly reviewed before finalization')
    snapshot=json.loads(args.references.read_text());models=AudioModels(args.models,args.sensevoice)
    first=SingleSpeakerModel(args.segmentation);second=SingleSpeakerModel(args.second_segmentation)
    refs=[];reference_report=[]
    for r in snapshot['references']:
        path=Path(r['audioPath']);assert path.resolve().is_relative_to(args.previous_root.resolve()) and sha(path)==r['audioSHA256']
        x=models.decode(path)
        if len(x)>160000:continue
        primary=first.screen(x,0,len(x));secondary=second.screen(x,0,len(x));screen=combine(primary,secondary)
        q=apply_screen(models.quality(x),screen);item=dict(r,quality=q,dualScreening=dict(primary=primary,secondary=secondary))
        why=reference_eligibility(item)
        if screen['singleSpeaker']!='supported':why.append('Two segmentation models do not support single-speaker audio')
        reference_report.append(dict(item,recognitionReferenceEligible=not why,rejectionReasons=why))
        if not why:refs.append(dict(item,_vector=models.embedding(x)))
    if not refs:raise ValueError('No eligible manual references after dual screening')
    audit=build_calibration(refs,snapshot['referenceSetID'],sha(args.references))
    write_json(root/'reference-calibration.json',audit)
    write_json(root/'final-reference-screening.json',dict(referenceSetID=snapshot['referenceSetID'],referenceSnapshotSHA256=sha(args.references),references=reference_report,audit=audit))
    np.save(root/'final-reference-embeddings.npy',np.asarray([r['_vector'] for r in refs]))
    write_json(root/'final-reference-order.json',[{k:v for k,v in r.items() if k!='_vector'} for r in refs])
    refined=root/'refined-sources';refined.mkdir(exist_ok=True)
    segmentation_cache=root/'segmentation-cache';segmentation_cache.mkdir(exist_ok=True)
    records=[];recipe_sha=sha(Path(__file__));model_sha=second.model_sha256
    segmentation_recipe=dict(firstModelSHA256=first.model_sha256,secondModelSHA256=model_sha,
        implementationSHA256=hashlib.sha256((inspect.getsource(SingleSpeakerModel)+inspect.getsource(segmentation_decision)+inspect.getsource(combine)).encode()).hexdigest())
    segmentation_key=digest(segmentation_recipe)
    for index,original in enumerate(completed):
        sid=original['source']['id'];cache=refined/(sid+'.json')
        audio_hashes={s['id']:sha(root/s['analysisAudioRelativePath']) for s in original['candidates']}
        source_key=digest(dict(recordSHA256=sha(root/'sources'/(sid+'.json')),vectorsSHA256=sha(root/'sources'/(sid+'.npy')),analysisAudioSHA256s=audio_hashes))
        if cache.exists():
            saved=json.loads(cache.read_text())
            if (saved.get('refinementScriptSHA256')==recipe_sha and saved.get('referenceSetID')==snapshot['referenceSetID']
                and saved.get('secondModelSHA256')==model_sha and saved.get('calibrationSHA256')==audit['calibrationSHA256']
                and saved.get('sourceInputSHA256')==source_key and saved.get('segmentationCacheKey')==segmentation_key):
                records.append(saved);continue
        segment_path=segmentation_cache/(sid+'.json');segments={}
        if segment_path.exists():
            saved_segments=json.loads(segment_path.read_text())
            if saved_segments.get('sourceInputSHA256')==source_key and saved_segments.get('segmentationCacheKey')==segmentation_key:
                segments=saved_segments['samples']
        record=copy.deepcopy(original);vectors=np.load(root/'sources'/(sid+'.npy'))
        assert len(vectors)==len(record['candidates'])
        for sample,vector in zip(record['candidates'],vectors):
            primary=sample['segmentationEvidence'];audio=None
            audio_path=root/sample['analysisAudioRelativePath'];audio_sha=audio_hashes[sample['id']]
            previous=segments.get(sample['id'])
            if previous and previous['analysisAudioSHA256']==audio_sha:
                secondary=previous['secondary']
            elif primary['singleSpeaker']=='supported':
                audio=load_pcm(audio_path);secondary=second.screen(audio,0,len(audio))
            else:secondary=dict(singleSpeaker='unknown',overlap='unknown',evidence={'skipped':'Already rejected by primary model'})
            segments[sample['id']]=dict(analysisAudioSHA256=audio_sha,secondary=secondary)
            screen=combine(primary,secondary)
            q=sample['quality'];q['tier'],q['reasons']=quality_tier(q['metrics']);q=apply_screen(q,screen)
            q['method']='DNSMOS P.835 + CAM++ consistency; Pyannote3.0 and Reverb V1 independently trained powerset models, both required for supported single speaker; no separation/enhancement'
            sample['quality']=q;sample['dualSegmentationEvidence']=dict(primary=primary,secondary=secondary)
            sample['recognition']=recognize(vector,sample,refs,audit,snapshot['referenceSetID'])
            if q['singleSpeaker']!='supported' and sample['recognition']['status']=='matched':
                sample['recognition']['status']='suggested';sample['recognition']['reasons'].append('双模型单人证据不足，降为待确认')
            if not sample.get('transcript') and q['singleSpeaker']=='supported' and q['tier']!='poor':
                if audio is None:audio=load_pcm(audio_path)
                sample['transcript']=models.transcribe(audio)
        write_json(segment_path,dict(sourceInputSHA256=source_key,segmentationCacheKey=segmentation_key,recipe=segmentation_recipe,samples=segments))
        record.update(referenceSetID=snapshot['referenceSetID'],refinementScriptSHA256=recipe_sha,secondModelSHA256=model_sha,
                      calibrationSHA256=audit['calibrationSHA256'],recognitionRecipe=audit['recipe'],
                      sourceInputSHA256=source_key,segmentationCacheKey=segmentation_key)
        write_json(cache,record);records.append(record)
        print('REFINED',index+1,len(completed),original['source']['relativePath'],flush=True)
        write_json(root/'refinement-progress.json',dict(state='refining',completed=index+1,total=len(completed)))
    publish_pending(args,records,snapshot,started)
    provenance=json.loads((root/'provenance.json').read_text());provenance.update(refinementScriptSHA256=recipe_sha,secondSegmentationModelSHA256=model_sha,
      scanScriptSHA256s=sorted({r['scriptSHA256'] for r in completed}),referenceAudit=audit,
      recognitionRecipe=audit['recipe'],calibrationSHA256=audit['calibrationSHA256'],segmentationRecipe=segmentation_recipe,
      dualSupportedSamples=sum(x['quality']['singleSpeaker']=='supported' for r in records for x in r['candidates']),
      knownSensitivity='Both models missed one original-level 1.896s mother+child mixture. The good quality gate requires >=2.5s. All three retained original-level 3.976–4.42s mixtures were rejected by primary and the combined gate; the secondary missed them. Tests are constructed diagnostics, not accuracy guarantees.')
    write_json(root/'provenance.json',provenance)
    print('FINAL_PENDING_READY',json.dumps(provenance['coverage']['exportedStatusCounts']),flush=True)


if __name__=='__main__':main()
