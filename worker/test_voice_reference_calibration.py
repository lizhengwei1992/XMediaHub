import copy
import unittest
from unittest.mock import patch

from voice_reference_calibration import build_calibration, profile, recognize, source_ranks


class Vector:
    def __init__(self, matrix, index):self.matrix,self.index=matrix,index
    def __matmul__(self, other):return self.matrix[self.index][other.index]


def quality():
    return dict(tier='review',singleSpeaker='supported',overlap='not_detected',
        metrics=dict(durationSeconds=4,dnsOvr=3,dnsSig=3.5,halfSimilarity=.7,
                     halfReliability=1,clipFraction=0,rmsDBFS=-20))


def references(counts=(4,4), same=.7, different=.1):
    refs=[]
    for person,n in enumerate(counts):
        for source in range(n):
            refs.append(dict(sampleID=f'{person}-{source}',personID=str(person),personName=f'person {person}',
                sourceID=f'source-{person}-{source}',startMs=0,endMs=4000,quality=quality()))
    matrix=[[1. if a is b else same if a['personID']==b['personID'] else different for b in refs] for a in refs]
    for i,ref in enumerate(refs):ref['_vector']=Vector(matrix,i)
    return refs


def audit(refs):return build_calibration(refs,'manual-snapshot','a'*64)


class CalibrationTests(unittest.TestCase):
    def test_one_recording_cannot_supply_both_top_supports(self):
        refs=references((3,1));refs[1]['sourceID']=refs[0]['sourceID']
        class Query:
            def __matmul__(self, other):return [.95,.94,.45,.1][other.index]
        top=source_ranks(Query(),refs)[0]
        self.assertAlmostEqual(top['score'],.70)
        self.assertEqual(len(top['sources']),2)
        self.assertEqual(top['referenceCount'],3)

    def test_self_and_overlapping_audio_are_never_reference_support(self):
        refs=references((3,1));refs[1]['sourceID']=refs[0]['sourceID']
        candidate=dict(id=refs[0]['sampleID'],sourceID=refs[0]['sourceID'],startMs=1000,endMs=3000)
        top=source_ranks(refs[0]['_vector'],refs,candidate=candidate)[0]
        self.assertEqual(top['referenceCount'],1)
        self.assertEqual(top['sources'][0]['sampleID'],refs[2]['sampleID'])

    def test_two_sources_or_one_source_can_only_suggest(self):
        for count in [1,2]:
            refs=references((count,4));cal=audit(refs);person=cal['people']['0']
            self.assertFalse(person['automaticMatchEligible'])
            sample=dict(sourceID='unseen',startMs=0,endMs=4000,quality=quality())
            result=recognize(refs[0]['_vector'],sample,refs,cal,'manual-snapshot')
            self.assertEqual(result['status'],'suggested')
            self.assertEqual(person['suggestedScore'],.6)

    def test_gray_zone_requires_positive_negative_gap(self):
        separated=profile(references((2,4),same=.45,different=.1),'0')
        self.assertEqual(separated['suggestedScore'],.45)
        self.assertTrue(separated['suggestedLoweredFromDefault'])
        crowded=profile(references((2,4),same=.50,different=.45),'0')
        self.assertFalse(crowded['suggestedLoweredFromDefault'])
        self.assertGreaterEqual(crowded['suggestedScore'],.6)
        hostile=profile(references((4,4),same=.50,different=.8),'0')
        self.assertGreaterEqual(hostile['suggestedScore'],.85)
        self.assertGreaterEqual(hostile['matchedScore'],.85)
        self.assertFalse(audit(references((4,4),same=.50,different=.8))['people']['0']['automaticMatchEligible'])

    def test_nested_fit_and_gallery_exclude_the_query_recording(self):
        refs=references();cal=audit(refs);by_id={r['sampleID']:r for r in refs}
        person=cal['people']['0'];self.assertTrue(person['automaticMatchEligible'])
        self.assertEqual(person['nestedSourceHoldout']['genuineAccepted'],4)
        self.assertEqual(person['nestedSourceHoldout']['impostorAccepted'],0)
        for row in person['genuine']:
            self.assertNotIn(row['querySampleID'],row['gallerySampleIDs'])
            self.assertNotIn(row['querySourceID'],row['gallerySourceIDs'])
        for trial in person['nestedSourceHoldout']['trials']:
            self.assertNotIn(trial['querySourceID'],trial['trainingSourceIDs'])
            self.assertTrue(all(by_id[s]['sourceID']!=trial['querySourceID'] for s in trial['trainingSampleIDs']))
            fitted=profile([by_id[s] for s in trial['trainingSampleIDs']],'0')
            self.assertEqual(trial['fittedScore'],fitted['matchedScore'])
            self.assertEqual(trial['fittedSupport'],fitted['sourceSupportScore'])

    def test_three_sources_without_complete_nested_fit_are_not_eligible(self):
        cal=audit(references((3,4)))['people']['0']
        self.assertTrue(cal['baseRuleEvaluable'])
        self.assertFalse(cal['nestedSourceHoldout']['fullyEvaluable'])
        self.assertFalse(cal['automaticMatchEligible'])

    def test_matching_preserves_quality_single_speaker_and_snapshot_gates(self):
        refs=references();cal=audit(refs);sample=dict(sourceID='unseen',startMs=0,endMs=4000,quality=quality())
        result=recognize(refs[0]['_vector'],sample,refs,cal,'manual-snapshot')
        self.assertEqual(result['status'],'matched')
        self.assertEqual(result['calibrationSHA256'],cal['calibrationSHA256'])
        sample['quality']['singleSpeaker']='multiple'
        self.assertEqual(recognize(refs[0]['_vector'],sample,refs,cal,'manual-snapshot')['status'],'suggested')
        sample['quality']=quality();sample['quality']['metrics']['halfSimilarity']=.2
        self.assertEqual(recognize(refs[0]['_vector'],sample,refs,cal,'manual-snapshot')['status'],'suggested')
        with self.assertRaises(ValueError):recognize(refs[0]['_vector'],sample,refs,cal,'wrong-snapshot')

    def test_candidate_predictions_cannot_refit_thresholds_and_recipe_changes_cache_id(self):
        refs=references();cal=audit(refs);original=copy.deepcopy(cal)
        sample=dict(sourceID='unseen',startMs=0,endMs=4000,quality=quality())
        for ref in refs:recognize(ref['_vector'],sample,refs,cal,'manual-snapshot')
        self.assertEqual(cal,original)
        with patch('voice_reference_calibration.recipe_identity',return_value=dict(moduleSHA256='changed',rulesSHA256='changed')):
            self.assertNotEqual(audit(refs)['calibrationSHA256'],cal['calibrationSHA256'])

    def test_uncertain_or_duplicate_reference_is_rejected(self):
        refs=references();refs[0]['quality']['singleSpeaker']='unknown'
        with self.assertRaises(ValueError):audit(refs)
        refs=references();refs.append(refs[0])
        with self.assertRaises(ValueError):audit(refs)


if __name__=='__main__':unittest.main()
