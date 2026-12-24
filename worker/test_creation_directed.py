import json
import hashlib
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from creation import Busy, Creation
from creation_directed import control, inspect_input, sample_digest
from creation_source_workflow import SourceWorkflow


class DirectedTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.config = {"state_root": str(self.root/"state"), "output_root": str(self.root/"out"),
                       "tmux_session": "fixture", "output_share": "//fixture/outputs", "directed_sources": {}}
        config_path = self.root/"config.json"
        config_path.write_text(json.dumps(self.config))
        self.worker = Creation(config_path)
        self.items = []
        for number in range(2):
            key = str(number)
            base = self.root/key
            base.mkdir()
            path = base/"same.mov"
            path.write_bytes(bytes([number]) * 135890)
            self.config["directed_sources"][key] = {"source_root":str(base), "source_share":"//fixture/"+key}
            self.items.append({"sourceID":key, "assetID":"a"+key, "versionID":"v"+key,
                               "relativePath":"same.mov", "byteSize":path.stat().st_size,
                               "modifiedAtMS":path.stat().st_mtime_ns//1000000, "sampleDigest":sample_digest(path,path.stat().st_size),
                               "startMS":500, "endMS":3000})
        self.worker.config.update(self.config)
        self.req = {"protocolVersion":2,"workflowID":"children.scene-english",
                    "requestID":"DC03793A-4298-4228-A3B2-D30ED2D265A0","libraryID":"local",
                    "inputs": self.items[::-1], "outputFolder":""}

    @patch("creation.subprocess.run")
    @patch("creation.check_mount")
    @patch("creation_directed.check_mount")
    @patch("creation_directed.inspect_input")
    def test_idempotence_order_and_busy(self, inspect, _out, _mount, tmux):
        self.assertTrue(control(self.worker,"prepare_inputs",self.req)["prepared"])
        self.assertFalse(self.worker.latest.exists())
        self.assertEqual([call.args[1]["assetID"] for call in inspect.call_args_list], ["a1","a0"])
        first = control(self.worker,"submit_directed",self.req)
        self.assertEqual(first["id"], control(self.worker,"submit_directed",self.req)["id"])
        self.assertEqual(first["id"], control(self.worker,"lookup_request",{"requestID":self.req["requestID"]})["id"])
        with self.assertRaises(ValueError):
            control(self.worker,"submit_directed",dict(self.req,inputs=self.items))
        with self.assertRaises(Busy):
            control(self.worker,"submit_directed",dict(self.req,requestID="00000000-0000-0000-0000-000000000002"))
        tmux.assert_called_once()

    @patch("creation_directed.verify_mount")
    def test_check_changed_bytes_even_when_size_and_timestamp_match(self, _mount):
        item = dict(self.items[0],sampleDigest="0"*64)
        with self.assertRaisesRegex(ValueError,"版本已变化"):
            inspect_input(self.config, item)

    @patch("creation_source_workflow.verify_mount")
    @patch("creation_directed.verify_mount")
    def test_real_selected_ranges_produce_fixed_frame_controls(self, *_):
        self.worker.state = {"id":"1"*32}
        self.worker.job_path().parent.mkdir(parents=True)
        for index, color in enumerate(["red","blue"]):
            item = self.items[index]
            path = Path(self.config["directed_sources"][str(index)]["source_root"])/item["relativePath"]
            subprocess.run(["ffmpeg","-v","error","-y","-f","lavfi","-i","color="+color+":s=64x64:r=24",
                            "-t","4","-c:v","libx264",str(path)],check=True)
            item.update(byteSize=path.stat().st_size,modifiedAtMS=path.stat().st_mtime_ns//1000000,
                        sampleDigest=sample_digest(path,path.stat().st_size))
            conf,candidate = inspect_input(self.config,item)
            workflow=SourceWorkflow(self.worker)
            workflow.c=conf
            clip,control_file,checks = workflow.prepare_candidate(candidate,index,directed=True)
            self.assertEqual((clip["start_ms"],clip["end_ms"]), (500,3000))
            self.assertTrue(control_file.is_file())
            self.assertEqual(len(checks),5)

    @patch("creation.check_mount")
    @patch("creation_source_workflow.verify_mount")
    @patch("creation_directed.verify_mount")
    def test_ordered_two_source_composition_with_fixture_generated_shots(self, *_):
        """Only model/voice stages are substituted. Read, trim, compose and publish real frames."""
        from unittest.mock import Mock
        from creation import DIRECTED_TEMPLATE
        from creation_directed import execute_directed, validate_request
        from shutil import which
        if not which("ffmpeg") or not which("ffprobe"):
            self.skipTest("ffmpeg and ffprobe required")
        req = dict(self.req, outputFolder="practice")
        for i, color in enumerate(("red", "blue")):
            item = self.items[i]
            path = Path(self.config["directed_sources"][str(i)]["source_root"])/item["relativePath"]
            subprocess.run(["ffmpeg","-v","error","-y","-f","lavfi","-i","color="+color+":s=128x72:r=24",
                            "-t","4","-c:v","libx264",str(path)],check=True)
            item.update(byteSize=path.stat().st_size, modifiedAtMS=path.stat().st_mtime_ns//1000000,
                        sampleDigest=sample_digest(path,path.stat().st_size))
        self.worker.state={"id":"2"*32,"template_id":DIRECTED_TEMPLATE,"selection_mode":"directed",
                           "request_digest":validate_request(req),"directed_request":req}
        self.worker.job_path().parent.mkdir(parents=True)
        fonts = (Path("/System/Library/Fonts/Supplemental/Arial.ttf"),Path("/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf"))
        self.worker.config["font_file"]=str(next(f for f in fonts if f.exists()))
        def plan(workflow,candidate,_verdict):
            workflow.w.save(shots=[{"title":"Practice","english":"Look!","chinese":"看","prompt":"A fixture"}],
                            video_prompt="A fixture")
        def generate(workflow):
            shot=workflow.w.state["shots"][0]
            shot["video_relative_path"]=workflow.relative(workflow.directory/"source-control.mp4")
            shot["image_relative_path"]=workflow.relative(workflow.directory/"source-frame.png")
            workflow.w.save()
        verdict={"accepted":True,"reason":"fixture","coverage_note":"fixture"}
        with patch.object(SourceWorkflow,"review",return_value=verdict), patch.object(SourceWorkflow,"plan",plan), \
             patch.object(SourceWorkflow,"generate",generate), patch.object(SourceWorkflow,"voice_and_compose",lambda w:w.w.compose()):
            lease=Mock(spec=["assert_idle","acquire","suspended"], suspended=False)
            execute_directed(self.worker,lease)
            lease.acquire.assert_called_once()
        record=self.worker.state
        final=self.worker.output/record["final_video_relative_path"]
        self.assertEqual(final.parent.name,"practice")
        self.assertEqual(record["final_video_sha256"],hashlib.sha256(final.read_bytes()).hexdigest())
        self.assertEqual([s["asset_id"] for s in record["sources"]],["a1","a0"])
        self.assertEqual(record["shots"][0]["output_end_frame"],record["shots"][1]["output_start_frame"])
        def pixel(t):
            return subprocess.check_output(["ffmpeg","-v","error","-ss",str(t),"-i",str(final),"-frames:v","1",
                                 "-vf","crop=2:2:100:100,scale=1:1","-f","rawvideo","-pix_fmt","rgb24","-"])
        first=pixel(1); second=pixel(4)
        self.assertGreater(first[2],first[0]+100)
        self.assertGreater(second[0],second[2]+100)
