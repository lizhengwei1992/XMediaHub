import unittest
from voice_recognition_batch import fresh_windows, overlaps, ranks, reference_eligibility, recognize


class V:
    def __init__(self, values, index=0): self.values,self.index=values,index
    def __matmul__(self, other): return self.values[other.index]


def quality(**metrics):
    m=dict(durationSeconds=4,dnsOvr=3,dnsSig=3.5,halfSimilarity=.7,halfReliability=1,clipFraction=0,rmsDBFS=-20)
    m.update(metrics)
    return dict(tier='review',overlap='unknown',metrics=m)


def ref(identifier, person, source, index):
    return dict(sampleID=identifier,personID=person,personName=person,sourceID=source,
                startMs=0,endMs=4000,quality=quality(),_vector=V([],index))


class VoiceRecognitionTests(unittest.TestCase):
    def test_windows_exclude_prior_analysis_not_just_selected_samples(self):
        old=[(0,200000),(300000,500000)]
        windows=fresh_windows(900000,old)
        self.assertEqual(len(windows),2)
        for a,b in windows:
            self.assertTrue(all(not overlaps(a,b,c,d) for c,d in old))
        self.assertFalse(overlaps(1000,2000,2000,3000))

    def test_self_and_overlapping_reference_cannot_support_match(self):
        refs=[ref('self','p','s',0),ref('overlap','p','s',1),ref('other','p','t',2)]
        result=ranks(V([1,.99,.7]),refs,skip_sample='self',candidate=dict(sourceID='s',startMs=2000,endMs=5000))
        self.assertEqual([r['sampleID'] for _,r in result[0]['entries']],['other'])
        self.assertEqual(result[0]['score'],.7)

    def test_short_reference_is_not_eligible(self):
        r=ref('s','p','x',0);r['quality']=quality(durationSeconds=1.1,halfReliability=0,halfSimilarity=0)
        self.assertTrue(reference_eligibility(r))

    def test_two_references_in_one_source_are_only_a_suggestion(self):
        refs=[ref('a','p','same',0),ref('b','p','same',1),ref('c','q','other',2)]
        sample=dict(sourceID='new',startMs=0,endMs=4000,quality=quality())
        audit=dict(people={'p':{'automaticMatchEligible':True}})
        r=recognize(V([.95,.92,.2]),sample,refs,audit,'snapshot')
        self.assertEqual(r['status'],'suggested')

    def test_unknown_does_not_leak_a_person_binding(self):
        refs=[ref('a','p','s',0),ref('b','q','t',1)]
        sample=dict(sourceID='new',startMs=0,endMs=4000,quality=quality())
        audit=dict(people={'p':{'automaticMatchEligible':True}})
        r=recognize(V([.75,.73]),sample,refs,audit,'snapshot')
        self.assertEqual(r['status'],'unknown')
        self.assertNotIn('personID',r)
        self.assertNotIn('personName',r)

    def test_match_needs_quality_and_cross_source_support(self):
        refs=[ref('a','p','s',0),ref('b','p','t',1),ref('c','q','u',2)]
        sample=dict(sourceID='new',startMs=0,endMs=4000,quality=quality())
        audit=dict(people={'p':{'automaticMatchEligible':True}})
        self.assertEqual(recognize(V([.9,.85,.2]),sample,refs,audit,'snapshot')['status'],'matched')
        sample['quality']=quality(durationSeconds=1.2,halfReliability=0,halfSimilarity=0)
        result=recognize(V([.9,.85,.2]),sample,refs,audit,'snapshot')
        self.assertEqual(result['status'],'unknown')
        self.assertNotIn('personID',result)


if __name__=='__main__': unittest.main()
