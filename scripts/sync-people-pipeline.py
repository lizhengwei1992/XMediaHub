#!/usr/bin/env python3
"""Receive only face JSON; previews are read by the Mac directly from NAS."""
import argparse
import fcntl
import importlib.util
import json
import os
from pathlib import Path
import shlex
import sqlite3
import subprocess
import time

spec = importlib.util.spec_from_file_location("collector", Path(__file__).with_name("collect-picture-evidence.py"))
collector = importlib.util.module_from_spec(spec); spec.loader.exec_module(collector)


def write(path, value):
    temporary = path.with_suffix(".tmp")
    temporary.write_text(json.dumps(value, ensure_ascii=False))
    os.chmod(temporary, 0o600)
    temporary.replace(path)


def membership_property(version, faces, recipe):
    candidate_ids = sorted({f.get("clusterID") or "single-" + f["id"] for f in faces})
    value = None
    if faces:
        value = {"memberships": [{"faceID": f["id"], "clusterID": f.get("clusterID")} for f in sorted(faces, key=lambda f:f["id"])],
                 "method": "yunet_sface_complete_link_same_image_cannot_link", "recipe": recipe,
                 "verified_identity": False}
    return {"person.cluster_membership": {"value": value, "status": "present" if faces else "not_present",
             "text": ("本图 " + str(len(faces)) + " 次人脸观测，" + str(len(candidate_ids)) + " 个人物候选；仅机器候选，不表示已确认身份。") if faces else "本次 YuNet 未检测到人脸；未形成候选，不表示确认无人。",
             "evidenceKind": "inferred", "sourceTags": ["OpenCV YuNet/SFace", recipe]}}


def import_membership(envelope, args, state):
    db = sqlite3.connect("file:" + args.catalog + "?mode=ro", uri=True); db.row_factory = sqlite3.Row
    versions = {r["version_id"]: r["id"] for r in db.execute("select id,version_id from items where present=1 and kind='image'")}
    by_version = {}
    for face in envelope["faces"]: by_version.setdefault(face["versionID"], []).append(face)
    accepted = 0; batch = []
    def flush():
        nonlocal accepted, batch
        if not batch: return
        target = state / "membership-import.json"
        write(target, {"format": "xmediahub.catalog-evidence.v1", "libraryID": envelope["libraryID"], "evidence": batch})
        result = subprocess.run([args.app, "--import-evidence", str(target), "--catalog", args.catalog],
                                capture_output=True, text=True, timeout=120)
        if result.returncode: raise RuntimeError("import-evidence exit " + str(result.returncode) + ": " + result.stdout[-500:] + result.stderr[-1500:])
        accepted += len(batch); batch = []
        write(state / "membership-progress.json", {"acceptedThisPass": accepted, "totalImages": len(envelope["processedVersionIDs"]), "at": time.time()})
    try:
        for version in envelope["processedVersionIDs"]:
            previous = {r["field"]: json.loads(r["payload"])["property"] for r in db.execute("""select e.field,e.payload from catalog_evidence e
                where e.version_id=? and e.field='person.cluster_membership' and not exists(select 1 from catalog_evidence n where n.supersedes=e.id)""", (version,))}
            item = {"versionID": version, "assetID": versions[version]}
            field = "person.cluster_membership"
            stable = {"field": field, "fieldVersion": 2, **membership_property(version, by_version.get(version, []), envelope["recipe"])[field]}
            old = previous.get(field, {})
            if old and all(old.get(k) == value for k, value in stable.items()): continue
            prop = {"id": "people-evidence-" + collector.digest({"version": version, "property": stable, "supersedes": old.get("id")})[:40],
                    "runID": envelope["runID"], "scopeID": "asset-" + item["assetID"], "evidenceObservationIDs": [], **stable}
            if old: prop["supersedesID"] = old["id"]
            batch.append({"versionID": version, "producer": "OpenCV YuNet/SFace", "recipeVersion": envelope["recipe"], "property": prop})
            if len(batch) >= 200: flush()
        flush()
    finally: db.close()
    return accepted


def run(args):
    state = Path(args.state); state.mkdir(parents=True, exist_ok=True)
    lock = (state / "sync.lock").open("a"); fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    connection = json.loads(Path(args.connection).read_text())
    ssh = ["ssh", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
           "-o", "UserKnownHostsFile=" + connection["knownHosts"]]
    while not (state / "stop").exists():
        try:
            subprocess.run(["rsync", "-az", "--include=people.json", "--include=progress.json",
                            "--include=recipe.json", "--exclude=*", "-e", shlex.join(ssh),
                            connection["sshTarget"] + ":" + args.remote_root.rstrip("/") + "/state/", str(state) + "/"],
                           check=True, timeout=120)
            progress = json.loads((state / "progress.json").read_text())
            write(state / "sync-progress.json", {"state": "watching", "at": time.time(), "remote": progress})
            if progress.get("state") == "awaiting_labels" and progress.get("expected") == args.expected:
                envelope = json.loads((state / "people.json").read_text())
                # Float32 dot products can exceed the mathematical cosine bound
                # by an ulp. Clamp only that rounding margin, never bad scores.
                for cluster in envelope["clusters"]:
                    value = cluster.get("minimumSimilarity")
                    if value is not None:
                        if not -1.000001 <= value <= 1.000001: raise ValueError("Invalid cluster cosine")
                        cluster["minimumSimilarity"] = min(1., max(-1., value))
                write(state / "people-import.json", envelope)
                result = subprocess.run([args.app, "--import-people", str(state / "people-import.json"), "--catalog", args.catalog],
                                        capture_output=True, text=True, timeout=240)
                if result.returncode: raise RuntimeError("import-people exit " + str(result.returncode) + ": " + result.stdout[-500:] + result.stderr[-1500:])
                write(state / "sync-progress.json", {"state": "people_imported", "at": time.time(), "runID": envelope["runID"],
                                                     "remote": progress, "import": result.stdout[-2000:]})
                while True:
                    try: native = json.loads((state / "native-phase-ready.json").read_text())
                    except (OSError, ValueError): native = {}
                    if native.get("runID") == envelope["runID"]: break
                    time.sleep(2)
                membership = import_membership(envelope, args, state)
                (state / "sync-error.json").unlink(missing_ok=True)
                write(state / "sync-progress.json", {"state": "awaiting_labels", "at": time.time(),
                      "runID": envelope["runID"], "remote": progress, "import": result.stdout[-2000:],
                      "membershipImportedThisPass": membership, "membershipVersions": len(envelope["processedVersionIDs"]), "descriptionTasksPaused": True})
                break
        except Exception as error:
            write(state / "sync-error.json", {"error": str(error), "at": time.time()})
        time.sleep(30)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    for key in ("connection", "state", "remote-root", "catalog", "app"):
        parser.add_argument("--" + key, required=True)
    parser.add_argument("--expected", type=int, required=True)
    run(parser.parse_args())
