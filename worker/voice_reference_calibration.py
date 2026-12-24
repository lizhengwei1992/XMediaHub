"""Manual-reference-only, source-held-out calibration for the final voice scan.

The enrolled family is a tiny negative cohort, not an open-set benchmark.
Thresholds below are engineering acceptance rules, never probabilities. This
module cannot create a human review or admit a machine result as a reference.
"""
from collections import defaultdict
import hashlib
import json
import math
from pathlib import Path

from voice_recognition_batch import (
    evaluate_references as legacy_audit, overlaps, ranks as legacy_ranks,
    recognize as legacy_recognize, reference_eligibility,
)


RULES = dict(version='source-heldout-manual-v1', quantile=.20, quantileMethod='lower',
             scoreAggregation='max within source, mean of best two distinct sources',
             matchedThresholdPolicy='max(genuine lower quantile, known impostor maximum + safety margin)',
             matchedMargin=.12, minSupportingSources=2, minCalibrationSources=3,
             minAcceptedHeldoutSources=2, knownImpostorSafetyMargin=.05,
             defaultSuggestedScore=.60, defaultSuggestedMargin=.08,
             crossSourceSuggestedMargin=.12, suggestedMinSeconds=1.8)


def digest(value):
    return hashlib.sha256(json.dumps(value,sort_keys=True,separators=(',',':'),ensure_ascii=False,
                                     allow_nan=False).encode()).hexdigest()


def recipe_identity():
    return dict(moduleSHA256=hashlib.sha256(Path(__file__).read_bytes()).hexdigest(),
                rulesSHA256=digest(RULES),
                eligibilityModuleSHA256=hashlib.sha256(Path(__file__).with_name('voice_recognition_batch.py').read_bytes()).hexdigest())


def source_ranks(vector, references, *, excluded_source=None, candidate=None):
    """Each recording can contribute only one support, regardless of clip count."""
    groups=defaultdict(list)
    for ref in references:
        if ref['sourceID']==excluded_source:continue
        if candidate:
            if ref['sampleID']==candidate.get('sampleID',candidate.get('id')):continue
            if ref['sourceID']==candidate['sourceID'] and overlaps(ref['startMs'],ref['endMs'],candidate['startMs'],candidate['endMs']):continue
        score=float(vector @ ref['_vector'])
        if not math.isfinite(score):raise ValueError('Nonfinite speaker similarity')
        groups[ref['personID']].append((max(-1.,min(1.,score)),ref))
    ranked=[]
    for person,entries in groups.items():
        sources={}
        for score,ref in entries:
            previous=sources.get(ref['sourceID'])
            if previous is None or score>previous['score']:
                sources[ref['sourceID']]=dict(sourceID=ref['sourceID'],sampleID=ref['sampleID'],score=score)
        support=sorted(sources.values(),key=lambda x:(-x['score'],x['sourceID']))
        top=support[:2]
        ranked.append(dict(personID=person,personName=entries[0][1]['personName'],
                           score=sum(x['score'] for x in top)/len(top),sources=support,
                           referenceCount=len(entries)))
    return sorted(ranked,key=lambda x:(-x['score'],x['personID']))


def lower_quantile(values):
    ordered=sorted(values)
    return ordered[math.floor((len(ordered)-1)*RULES['quantile'])] if ordered else None


def target_result(ranked, person):
    own=next((r for r in ranked if r['personID']==person),None)
    others=[r['score'] for r in ranked if r['personID']!=person]
    if own is None:return None
    return dict(score=own['score'],secondSourceScore=own['sources'][1]['score'] if len(own['sources'])>=2 else None,
                strongestSourceScore=own['sources'][0]['score'],supportingSources=len(own['sources']),
                margin=own['score']-max(others) if others else 0.,correctTop=ranked[0]['personID']==person)


def profile(references, person):
    own=[r for r in references if r['personID']==person]
    if not own:return None
    genuine=[];negative=[]
    for query in references:
        is_own=query['personID']==person
        gallery=[r for r in references if r['sourceID']!=query['sourceID']] if is_own else references
        result=target_result(source_ranks(query['_vector'],gallery,candidate=query),person)
        row=dict(querySampleID=query['sampleID'],querySourceID=query['sourceID'],queryPersonID=query['personID'],
                 gallerySampleIDs=[r['sampleID'] for r in gallery],gallerySourceIDs=sorted({r['sourceID'] for r in gallery}),
                 evaluable=result is not None,**(result or {}))
        (genuine if is_own else negative).append(row)
    positives=[r for r in genuine if r['evaluable']]
    two_source=[r for r in positives if r['supportingSources']>=2]
    impostors=[r for r in negative if r['evaluable']]
    raw_score=lower_quantile([r['score'] for r in two_source]);raw_support=lower_quantile([r['secondSourceScore'] for r in two_source])
    negative_score=max((r['score'] for r in impostors),default=None)
    negative_support=max((r['strongestSourceScore'] for r in impostors),default=None)
    safety=RULES['knownImpostorSafetyMargin']
    score=max(raw_score,negative_score+safety) if raw_score is not None and negative_score is not None else None
    support=max(raw_support,negative_support+safety) if raw_support is not None and negative_support is not None else None
    separated=bool(score is not None and support is not None and score<1 and support<1
                   and score>=negative_score+safety and support>=negative_support+safety)
    sources=len({r['sourceID'] for r in own})
    # Inner fits measure genuine acoustic scores, not closed-set accuracy.
    # Winner/margin gates are evaluated on the fully excluded outer query.
    base_ready=bool(sources>=RULES['minCalibrationSources'] and len(two_source)==len(own) and separated)
    # Broader hints may use a one-source LOSO comparison. Never lower a hint
    # without a genuine/impostor gap or use unlabelled candidates to fit it.
    hint=RULES['defaultSuggestedScore'];hint_margin=RULES['defaultSuggestedMargin'];hint_lowered=False
    minimum=min((r['score'] for r in positives),default=None)
    hint_separated=bool(sources>=2 and len(positives)==len(own) and minimum is not None
                        and negative_score is not None and minimum>negative_score+safety
                        and all(r['correctTop'] and r['margin']>=RULES['crossSourceSuggestedMargin'] for r in positives))
    if hint_separated:
        hint=min(hint,minimum);hint_margin=RULES['crossSourceSuggestedMargin'];hint_lowered=hint<RULES['defaultSuggestedScore']
    if negative_score is not None:hint=max(hint,negative_score+safety)
    return dict(personID=person,personName=own[0]['personName'],usableReferences=len(own),distinctSources=sources,
                genuine=genuine,knownImpostors=negative,knownImpostorQueries=len(impostors),
                knownImpostorSources=len({r['querySourceID'] for r in impostors}),
                knownImpostorPeople=len({r['queryPersonID'] for r in impostors}),
                knownImpostorScoreMax=negative_score,knownImpostorSingleSourceMax=negative_support,
                genuineScoreQuantile=raw_score,genuineSupportQuantile=raw_support,
                matchedScore=score,sourceSupportScore=support,matchedMargin=RULES['matchedMargin'],
                thresholdGapSupported=separated,baseRuleEvaluable=base_ready,
                suggestedScore=hint,suggestedMargin=hint_margin,suggestedLoweredFromDefault=hint_lowered,
                automaticMatchEligible=False)


def accepts(result, calibration):
    return bool(result and calibration and calibration['baseRuleEvaluable'] and result['correctTop']
                and result['score']>=calibration['matchedScore']
                and result['supportingSources']>=RULES['minSupportingSources']
                and result['secondSourceScore']>=calibration['sourceSupportScore']
                and result['margin']>=RULES['matchedMargin'])


def build_calibration(references, reference_set_id, reference_snapshot_sha256):
    """Only preverified, human-labelled, dual-screened references are accepted."""
    if (not reference_set_id or len(reference_snapshot_sha256)!=64
        or any(c not in '0123456789abcdef' for c in reference_snapshot_sha256)):
        raise ValueError('A pinned manual reference snapshot is required')
    if not references or len({r['sampleID'] for r in references})!=len(references):raise ValueError('Missing or duplicate manual references')
    for ref in references:
        q=ref['quality']
        if reference_eligibility(ref) or q.get('singleSpeaker')!='supported' or q.get('overlap')!='not_detected':
            raise ValueError('Calibration accepts only screened eligible manual references')
    people={}
    for person in sorted({r['personID'] for r in references}):
        full=profile(references,person);trials=[]
        for query in references:
            # The entire query recording is absent from threshold fitting,
            # genuine/impostor calibration data and the recognition gallery.
            training=[r for r in references if r['sourceID']!=query['sourceID']]
            fold=profile(training,person)
            result=target_result(source_ranks(query['_vector'],training,candidate=query),person)
            trials.append(dict(querySampleID=query['sampleID'],querySourceID=query['sourceID'],queryPersonID=query['personID'],
                genuine=query['personID']==person,evaluable=bool(fold and fold['baseRuleEvaluable'] and result),
                accepted=accepts(result,fold),trainingSampleIDs=[r['sampleID'] for r in training],
                trainingSourceIDs=sorted({r['sourceID'] for r in training}),
                fittedScore=fold['matchedScore'] if fold else None,
                fittedSupport=fold['sourceSupportScore'] if fold else None,**(result or {})))
        own=[r for r in trials if r['genuine']];other=[r for r in trials if not r['genuine']]
        accepted_sources={r['querySourceID'] for r in own if r['evaluable'] and r['accepted']}
        complete=bool(own and other and all(r['evaluable'] for r in trials))
        full['nestedSourceHoldout']=dict(trials=trials,genuineQueries=len(own),genuineEvaluated=sum(r['evaluable'] for r in own),
            genuineAccepted=sum(r['evaluable'] and r['accepted'] for r in own),acceptedGenuineSources=len(accepted_sources),
            impostorQueries=len(other),impostorEvaluated=sum(r['evaluable'] for r in other),
            impostorAccepted=sum(r['evaluable'] and r['accepted'] for r in other),fullyEvaluable=complete)
        full['automaticMatchEligible']=bool(full['baseRuleEvaluable'] and complete
            and len(accepted_sources)>=RULES['minAcceptedHeldoutSources'] and not any(r['accepted'] for r in other))
        full['eligibilityReason']='有限人工参考的来源留出通过；仍非开放集准确率证明' if full['automaticMatchEligible'] else '独立来源、分离间隔或完整嵌套留出证据不足，只提供姓名建议'
        people[person]=full
    old=legacy_audit(references);old_rows=[]
    for query in references:
        gallery=[r for r in references if r['sourceID']!=query['sourceID']]
        ranked=legacy_ranks(query['_vector'],gallery,candidate=query)
        own=next((x for x in ranked if x['personID']==query['personID']),None)
        prediction=legacy_recognize(query['_vector'],query,gallery,old,reference_set_id)
        old_rows.append(dict(sampleID=query['sampleID'],personID=query['personID'],evaluable=own is not None,
            genuineScore=own['score'] if own else None,matched=prediction['status']=='matched' and prediction.get('personID')==query['personID']))
    audit=dict(format='xmediahub.voice-reference-calibration.v1',referenceSetID=reference_set_id,
        referenceSnapshotSHA256=reference_snapshot_sha256,referenceSampleIDs=sorted(r['sampleID'] for r in references),
        recipe=recipe_identity(),rules=RULES,people=people,
        legacy=dict(matchedScore=.78,sourceSupportScore=.70,sourceHeldout=old_rows,
                    evaluableGenuine=sum(r['evaluable'] for r in old_rows),acceptedGenuine=sum(r['matched'] for r in old_rows),
                    explanation='Legacy eligibility checked closed-set top-1 only, not actual threshold acceptance.'),
        limitations=['Calibration uses only screened human labels, not unlabelled candidate distributions.',
                     '20th-percentile thresholds and 0.05 known-impostor separation are engineering rules, not a calibrated false-accept rate.',
                     'The few enrolled relatives are a limited negative cohort; unseen speakers and recording conditions remain unvalidated.',
                     'Machine matches are fallible hypotheses and must never become human references automatically.'])
    audit['calibrationSHA256']=digest(audit)
    return audit


def recognize(vector, sample, references, audit, reference_set_id):
    if audit['referenceSetID']!=reference_set_id:raise ValueError('Calibration snapshot differs from recognition snapshot')
    if sorted(r['sampleID'] for r in references)!=audit['referenceSampleIDs']:raise ValueError('Recognition gallery differs from calibrated manual references')
    ranked=source_ranks(vector,references,candidate=sample)
    result=dict(status='unknown',score=0.,margin=0.,referenceCount=0,referenceSetID=reference_set_id,
        method='CAM++ distinct-source maxima, top-two mean; manual-only nested source-heldout calibration; cosine is not a probability',
        calibrationSHA256=audit['calibrationSHA256'],reasons=[])
    if not ranked:result['reasons']=['没有不重叠的人工参考'];return result
    top=ranked[0];person=top['personID'];calibration=audit['people'][person]
    target=target_result(ranked,person);q=sample['quality'];m=q['metrics']
    result.update(score=top['score'],margin=target['margin'],referenceCount=top['referenceCount'],
                  supportingSourceCount=len(top['sources']))
    single=q.get('singleSpeaker')=='supported' and q.get('overlap')=='not_detected'
    matched=single and not reference_eligibility(sample) and calibration['automaticMatchEligible'] and accepts(target,calibration)
    suggested=(m.get('durationSeconds',0)>=RULES['suggestedMinSeconds'] and q['tier']!='poor'
               and top['score']>=calibration['suggestedScore'] and target['margin']>=calibration['suggestedMargin'])
    if matched or suggested:
        result.update(status='matched' if matched else 'suggested',personID=person,personName=top['personName'])
        result['reasons']=['基于人工参考的有限本域声纹匹配，仍需试听；未写入人工标注' if matched else '与人工声音参考相似，仍需你试听确认']
        if not calibration['automaticMatchEligible']:result['reasons'].append(calibration['eligibilityReason'])
        if not single:result['reasons'].append('双模型单人证据不足，不作自动匹配')
        if reference_eligibility(sample):result['reasons'].append('音质或音色稳定性不足，保留为建议')
    else:result['reasons']=['人物间差距、参考来源或声音信息不足，保留未知供打标']
    return result
