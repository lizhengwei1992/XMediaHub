#!/usr/bin/env python3
"""Run the local/CI test baseline without private integration opt-ins.

Usage:
    python3 scripts/check.py --suite swift
    python3 scripts/check.py --suite python

Swift requires macOS and the Swift 6 toolchain. Python checks use Python 3.10+
and NumPy; FFmpeg/ffprobe are needed for the local video fixture checks.
Optional tensor and image-decoder checks report skips when unavailable.
Tests that synthesize audio fixtures are outside this baseline.
"""

import argparse
import os
from pathlib import Path
import subprocess
import sys
import unittest


ROOT = Path(__file__).resolve().parents[1]
SWIFT_AUDIO_TESTS = (
    "CatalogDatabaseTests.testEvidenceIntervalsTypeValidationReplayAndRevision",
    "SchemaImportIntegrationTests.testRealMediaRegistrationDoesNotChangeSourcesOrInventAnalysis",
    "WorkbenchExportTests.testRestorePinnedClipsAndStreamCopyWithoutEncoding",
    "VoiceCloningTests.testMutedAuditionEndsReplaysAndUnloadsOnFailure",
)
PYTHON_AUDIO_TESTS = frozenset({
    "test_audit_audio_content.AudioAuditTests.test_opposite_phase_channels_are_not_falsely_silent",
    "test_audit_audio_content.AudioAuditTests.test_zero_audio_retains_silence_instead_of_infinite_json_values",
    "test_creation.WorkerTests.test_real_compose_encodes_audio_once_and_preserves_long_spoken_line",
    "test_creation_directed.DirectedTests.test_ordered_two_source_composition_with_fixture_generated_shots",
    "test_creation_scene_compose.SceneComposeTests.test_last_shot_audio_is_checked_before_any_intermediate_is_written",
    "test_creation_scene_compose.SceneComposeTests.test_three_and_four_shot_timelines_keep_all_shots_and_explicit_notes",
    "test_creation_scene_compose.SceneComposeTests.test_v2_uses_25fps_and_rejects_extending_short_video",
    "test_creation_scene_compose.SceneComposeTests.test_five_shot_output_has_exact_cfr_timing_and_the_fifth_picture",
    "test_creation_source_workflow.SourceWorkflowTests.test_source_replay_preserves_all_121_frames_three_times_with_short_audio",
    "test_creation_source_workflow.SourceWorkflowTests.test_native_source_replay_keeps_1024_by_576_and_all_121_frames",
    "test_creation_source_workflow.SourceWorkflowTests.test_source_replay_has_constant_pts_for_all_219_frames",
    "test_creation_source_workflow.SourceWorkflowTests.test_source_replay_rounds_up_for_spoken_audio_and_its_full_headroom",
    "test_voice_full_scan.FullScanTests.test_interrupted_export_cannot_be_accepted_by_its_header",
    "test_verify_voice_seeds.VoiceSeedContractTests.test_full_decode_and_source_pcm_comparison_detect_wrong_audio",
})
AUDIO_SKIP_REASON = "Audio fixture generation is outside the default local/CI check suite"


def clear_private_opt_ins():
    for key in tuple(os.environ):
        if key.startswith(("XMH_", "XMEDIAHUB_")):
            del os.environ[key]


def run_swift():
    if sys.platform != "darwin":
        print("Swift checks require macOS 15 or newer.", file=sys.stderr)
        return 2
    print(f"Excluding {len(SWIFT_AUDIO_TESTS)} audio-fixture tests; private integration opt-ins are disabled.", flush=True)
    return subprocess.run(
        ["swift", "test", "--skip", "|".join(SWIFT_AUDIO_TESTS)], cwd=ROOT
    ).returncode


def test_cases(suite):
    for test in suite:
        if isinstance(test, unittest.TestSuite):
            yield from test_cases(test)
        else:
            yield test


def run_python():
    suite = unittest.TestSuite()
    for directory in ("worker", "scripts"):
        path = str(ROOT / directory)
        suite.addTests(unittest.TestLoader().discover(path, pattern="test_*.py", top_level_dir=path))

    found = set()
    for test in test_cases(suite):
        if test.id() in PYTHON_AUDIO_TESTS:
            found.add(test.id())
            method = getattr(type(test), test._testMethodName)
            method.__unittest_skip__ = True
            method.__unittest_skip_why__ = AUDIO_SKIP_REASON

    result = unittest.TextTestRunner(stream=sys.stdout, verbosity=2).run(suite)
    missing = PYTHON_AUDIO_TESTS - found
    if missing:
        print("Update the audio-fixture exclusion list; these tests were not discovered:", file=sys.stderr)
        for name in sorted(missing):
            print(f"  {name}", file=sys.stderr)
    return 0 if result.wasSuccessful() and not missing else 1


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--suite", choices=("swift", "python"), required=True)
    args = parser.parse_args()
    clear_private_opt_ins()
    os.chdir(ROOT)
    return run_swift() if args.suite == "swift" else run_python()


if __name__ == "__main__":
    raise SystemExit(main())
