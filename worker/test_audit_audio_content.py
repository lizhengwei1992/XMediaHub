import unittest
import array
from pathlib import Path
import tempfile
import wave
from audit_audio_content import choose_window, parse_loudness, pcm_metrics


class AudioAuditTests(unittest.TestCase):
    def test_stream_offset_is_preserved(self):
        window = choose_window({'start_time': '12', 'duration': '100'}, {'start_time': '2', 'duration': '110'}, 30)
        self.assertEqual(window['source_start_seconds'], 45)
        self.assertEqual(window['requested_duration_seconds'], 30)

    def test_short_audio_covers_full_stream(self):
        window = choose_window({'start_time': '0', 'duration': '3.04'}, {'start_time': '0'}, 30)
        self.assertEqual(window['source_start_seconds'], 0)
        self.assertEqual(window['requested_duration_seconds'], 3.04)

    def test_unknown_duration_is_not_treated_as_silence(self):
        with self.assertRaises(ValueError):
            choose_window({}, {}, 30)

    def test_ebur128_floor_and_last_summary(self):
        values = parse_loudness('I: -70.0 LUFS\nLRA: 0.0 LU\nI: -19.2 LUFS\nLRA: 2.3 LU\nPeak: -1.2 dBFS')
        self.assertEqual(values['integrated_lufs'], -19.2)
        self.assertEqual(values['true_peak_dbfs'], -1.2)
        self.assertFalse(values['integrated_loudness_is_floor'])
        self.assertTrue(parse_loudness('I: -70.0 LUFS')['integrated_loudness_is_floor'])

    def pcm_fixture(self, sample_pair):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)/'test.wav'
            with wave.open(str(path), 'wb') as writer:
                writer.setnchannels(2)
                writer.setsampwidth(2)
                writer.setframerate(16000)
                writer.writeframes(array.array('h', sample_pair * 16000).tobytes())
            return pcm_metrics(path)

    def test_opposite_phase_channels_are_not_falsely_silent(self):
        result = self.pcm_fixture([4000, -4000])
        self.assertEqual(result['silence']['total_seconds'], 0)
        self.assertFalse(result['all_pcm_samples_zero'])

    def test_zero_audio_retains_silence_instead_of_infinite_json_values(self):
        result = self.pcm_fixture([0, 0])
        self.assertEqual(result['silence']['total_seconds'], 1)
        self.assertTrue(result['all_pcm_samples_zero'])
        self.assertIsNone(result['per_channel'][0]['rms_dbfs'])


if __name__ == '__main__':
    unittest.main()
