import unittest
from creation_infinitetalk_graphs import build_infinitetalk_graph, window_output_frames


class InfiniteTalkGraphTests(unittest.TestCase):
    def graph(self, **kwargs):
        models={k:k+'.safetensors' for k in ['wan_vae','talk_base','talk_lora','talk_wav2vec','talk_clip_vision']}
        models['talk_module']='Wan2_1-InfiniTetalk-Single_fp16.safetensors'
        return build_infinitetalk_graph(models, conditioning_file='text.safetensors', reference_image='first.png',
            audio_file='voice.wav', output_video='raw.mp4', **kwargs)

    def test_overlapping_windows_do_not_duplicate_timeline(self):
        self.assertEqual([window_output_frames(n) for n in [81,100,125,137,150,250]], [81,137,137,137,193,305])

    def test_real_audio_frame_count_and_windowed_output_are_distinct(self):
        graph=self.graph(frames=150)
        self.assertEqual(graph['6']['inputs']['num_frames'],150)
        self.assertEqual(graph['16']['inputs']['expected_frames'],193)
        self.assertEqual(graph['10']['inputs']['mode'],'infinitetalk')
        self.assertEqual(graph['16']['inputs']['samples'],['15',0])
        self.assertFalse(any(n['class_type'] in ['SaveLatent','WanVideoDecode'] for n in graph.values()))

    def test_distilled_recipe_and_audio_condition_connected(self):
        g=self.graph(frames=125)
        self.assertEqual(g['15']['inputs']['steps'],4)
        self.assertEqual(g['15']['inputs']['multitalk_embeds'],['6',0])
        self.assertEqual(g['14']['inputs']['lora'],['13',0])
        self.assertTrue(g['10']['inputs']['force_offload'])

    def test_paths_and_memory_bounds_rejected(self):
        for kwargs in [{'frames':251},{'frames':250,'width':1280,'height':720},{'frames':125,'audio_cfg':float('nan')}]:
            with self.subTest(kwargs=kwargs),self.assertRaises(ValueError): self.graph(**kwargs)


if __name__=='__main__':unittest.main()
