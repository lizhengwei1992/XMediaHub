#!/usr/bin/env python3
"""Finish this human-labeling phase without waiting for paused descriptions.

Wait for the full people import, drain the bounded native queue, publish completed
native evidence, preserve pending versions, and release the Mac awake assertion.
"""
import argparse
import importlib.util
import json
from pathlib import Path
import subprocess
import time


def main(args):
    config = json.loads(Path(args.pipeline).read_text())
    state = Path(config["state"])
    spec = importlib.util.spec_from_file_location("collector", Path(__file__).with_name("collect-picture-evidence.py"))
    collector = importlib.util.module_from_spec(spec); spec.loader.exec_module(collector)
    people = Path(args.people_state)
    while True:
        try: progress = json.loads((people / "sync-progress.json").read_text())
        except (OSError, ValueError): progress = {}
        if progress.get("state") in ("people_imported", "awaiting_labels") and progress.get("remote", {}).get("expected") == config["expectedImages"]:
            break
        time.sleep(15)
    (state / "stop").touch()
    while True:
        command = subprocess.run(["ps", "-p", str(args.supervisor_pid), "-o", "command="], capture_output=True, text=True).stdout
        if "run-picture-pipeline.py" not in command: break
        collector.pictures.write(people / "phase-progress.json", {"state": "draining_native", "at": time.time()})
        time.sleep(2)
    manifest = json.loads((state / "full.json").read_text())
    collection_args = argparse.Namespace(**config)
    imported = collector.import_ready(manifest, collection_args)
    remaining = []
    complete = 0
    for item in manifest["items"]:
        path = Path(config["native"]) / (item["versionID"] + ".vision.json")
        error = path.with_name(item["versionID"] + ".error.json")
        try: value = json.loads(path.read_text())
        except (OSError, ValueError): value = {}
        if value.get("status") == "completed" and not error.exists(): complete += 1
        else: remaining.append(item["versionID"])
    collector.pictures.write(state / "native-pending.json", {"libraryID": manifest["libraryID"],
        "remainingVersionIDs": remaining, "nativeComplete": complete, "descriptionTasksPaused": True})
    awake = subprocess.run(["pgrep", "-f", "^/usr/bin/caffeinate -i -w " + str(args.supervisor_pid) + "$"],
                           capture_output=True, text=True).returncode == 0
    result = {"state": "awaiting_labels", "at": time.time(), "indexed": len(manifest["items"]),
              "nativeComplete": complete, "nativePending": len(remaining), "finalImport": imported,
              "macAwakeReleased": not awake, "people": progress["remote"], "descriptionTasksPaused": True}
    collector.pictures.write(people / "native-phase-ready.json", {"runID": progress.get("runID"), **result})
    while True:
        synced = json.loads((people / "sync-progress.json").read_text())
        if synced.get("state") == "awaiting_labels" and synced.get("runID") == progress.get("runID"): break
        collector.pictures.write(people / "phase-progress.json", {"state": "importing_membership", "at": time.time(), "nativeComplete": complete})
        time.sleep(2)
    result["at"] = time.time()
    collector.pictures.write(state / "supervisor-progress.json", result)
    collector.pictures.write(people / "phase-progress.json", result)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--pipeline", required=True)
    parser.add_argument("--people-state", required=True)
    parser.add_argument("--supervisor-pid", type=int, required=True)
    main(parser.parse_args())
