import io
import json
import os
from pathlib import Path
import signal
import socket
import subprocess
import sys
import tempfile
import unittest
from types import SimpleNamespace
from unittest.mock import patch

import creation_comfy as comfy


FAKE_SERVER = r'''
import http.server,json,os,pathlib,sys,signal,time
args=sys.argv; port=int(args[args.index('--port')+1]); job=pathlib.Path(args[args.index('--output-directory')+1])
scenario=(pathlib.Path(__file__).parent/'scenario').read_text()
(job/'fake.pid').write_text(str(os.getpid()))
if scenario=='ignore_term':signal.signal(signal.SIGTERM,signal.SIG_IGN)
class Handler(http.server.BaseHTTPRequestHandler):
 def log_message(self,*args): pass
 def send(self,value,code=200):
  raw=json.dumps(value).encode();self.send_response(code);self.send_header('Content-Type','application/json');self.send_header('Content-Length',str(len(raw)));self.end_headers();self.wfile.write(raw)
 def do_GET(self):
  with (job/'requests.txt').open('a') as f:f.write(self.path+'\n')
  if self.path=='/system_stats':self.send({'system':{},'devices':[]});return
  if self.path=='/history/server-assigned-id':
   if scenario in ('not_done','ignore_term'):
    self.send({'server-assigned-id':{'outputs':{'9':{}},'status':{'status_str':'success','completed':False,'messages':[['executing',{'node':None}]]}}});return
   status={'status_str':'success','completed':True,'messages':[['execution_success',{}]]}
   if scenario=='error':status['messages']=[['execution_error',{'exception_message':'PRIVATE_SENTINEL'}]]
   self.send({'server-assigned-id':{'outputs':{'9':{'images':[{'filename':'frame.png','type':'output','subfolder':''}]}},'status':status}});return
  self.send({},404)
 def do_POST(self):
  value=json.loads(self.rfile.read(int(self.headers['Content-Length'])));(job/'submitted.json').write_text(json.dumps(value))
  if scenario=='slow_submit':time.sleep(.3)
  if scenario=='reject':self.send({'error':'PRIVATE_SENTINEL'},400);return
  if scenario=='redirect':
   self.send_response(302);self.send_header('Location','https://example.invalid/secret');self.end_headers();return
  self.send({'prompt_id':'server-assigned-id','number':0,'node_errors':{}})
  if scenario=='exit':os._exit(7)
http.server.HTTPServer(('127.0.0.1',port),Handler).serve_forever()
'''


class ComfyClientTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name).resolve()
        self.comfy = self.root/'comfy'; (self.comfy/'comfy').mkdir(parents=True)
        self.output = self.root/'output'; self.job = self.output/'jobs'/'fixture'; self.job.mkdir(parents=True)
        self.state = self.root/'state'; self.state.mkdir(mode=0o700)
        (self.comfy/'main.py').write_text(FAKE_SERVER)
        (self.comfy/'scenario').write_text('success')
        flags = comfy.FIXED_FLAGS + list(comfy.SAFE_EXTRA_FLAGS) + ['--listen','--port','--input-directory','--output-directory','--temp-directory','--user-directory','--extra-model-paths-config','--reserve-vram','--whitelist-custom-nodes']
        (self.comfy/'comfy/cli_args.py').write_text('\n'.join(flags))
        self.models = self.root/'models.yaml'; self.models.write_text('fixture: {}')
        with socket.socket() as sock:
            sock.bind(('127.0.0.1',0)); self.port = sock.getsockname()[1]
        self.config = {'comfy_python':sys.executable,'comfy_root':str(self.comfy),'comfy_model_paths':str(self.models),
                       'comfy_port':self.port,'state_root':str(self.state),'output_root':str(self.output),
                       'output_share':'//fixture/outputs','comfy_poll_interval':.03,'comfy_shutdown_timeout':.1}
        self.graph = {'1':{'class_type':'LoadImage','inputs':{'image':'frame.png'}},
                      '9':{'class_type':'SaveImage','inputs':{'filename_prefix':'result','images':['1',0]}}}
        self.mount = patch.object(comfy,'verify_job_mount');self.mount.start()
        self.local = patch.object(comfy,'verify_local_state');self.local.start()
        self.owner = patch.object(comfy,'listener_owned',return_value=True);self.owner.start()

    def tearDown(self):
        self.owner.stop();self.local.stop();self.mount.stop();self.temp.cleanup()

    def run_fake(self, scenario='success', timeout=2):
        (self.comfy/'scenario').write_text(scenario)
        return comfy.run_graph(self.config,self.graph,self.job,'test',timeout)

    def assert_stopped(self):
        pid=int((self.job/'fake.pid').read_text())
        with self.assertRaises(ProcessLookupError): os.kill(pid,0)
        with socket.socket() as sock:
            sock.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1)
            sock.bind(('127.0.0.1',self.port))

    def test_success_uses_server_id_never_fetches_media_and_reaps_process(self):
        result=self.run_fake()
        self.assertEqual(result['prompt_id'],'server-assigned-id')
        payload=json.loads((self.job/'submitted.json').read_text())
        self.assertNotIn('prompt_id',payload)
        self.assertEqual(payload['prompt'],self.graph)
        self.assertIn('/history/server-assigned-id',(self.job/'requests.txt').read_text())
        self.assertNotIn('/view',(self.job/'requests.txt').read_text())
        self.assert_stopped()

    def test_execution_error_wins_over_success_flag_and_stays_private(self):
        with self.assertRaises(comfy.ComfyError) as caught:self.run_fake('error')
        self.assertNotIn('PRIVATE_SENTINEL',str(caught.exception))
        self.assertIn('PRIVATE_SENTINEL',(self.job/'comfy-test.log').read_text())
        self.assert_stopped()

    def test_slow_nas_validation_uses_separate_submission_timeout(self):
        self.config.update(comfy_request_timeout=.1, comfy_submit_timeout=1)
        result=self.run_fake('slow_submit')
        self.assertEqual(result['prompt_id'],'server-assigned-id')
        self.assert_stopped()

    def test_transient_history_timeout_retries_reads_without_resubmitting(self):
        original=comfy.request_json
        calls=[]
        def delayed(port,path,*args,**kwargs):
            calls.append(path)
            if path.startswith('/history/') and calls.count(path)==1:
                raise TimeoutError()
            return original(port,path,*args,**kwargs)
        with patch.object(comfy,'request_json',side_effect=delayed):
            result=self.run_fake()
        self.assertEqual(result['prompt_id'],'server-assigned-id')
        self.assertEqual(calls.count('/prompt'),1)
        self.assertGreaterEqual(calls.count('/history/server-assigned-id'),2)
        self.assert_stopped()

    def test_executing_none_and_outputs_do_not_count_as_completion(self):
        with self.assertRaisesRegex(comfy.ComfyError,'timed out'):self.run_fake('not_done',.4)
        self.assert_stopped()

    def test_timeout_kills_owned_process_that_ignores_termination(self):
        with self.assertRaisesRegex(comfy.ComfyError,'timed out'):self.run_fake('ignore_term',.4)
        self.assert_stopped()

    def test_rejection_and_redirect_are_bounded_and_cleanup(self):
        for scenario in ('reject','redirect'):
            with self.subTest(scenario=scenario):
                with self.assertRaises(comfy.ComfyError) as caught:self.run_fake(scenario)
                self.assertNotIn('PRIVATE_SENTINEL',str(caught.exception))
                self.assert_stopped()

    def test_process_exit_cannot_be_mistaken_for_success(self):
        with self.assertRaises(comfy.ComfyError):self.run_fake('exit')
        self.assert_stopped()

    def test_keyboard_interrupt_stops_only_owned_group(self):
        original=comfy.request_json
        def interrupt(port,path,*args,**kwargs):
            if path.startswith('/history/'):raise KeyboardInterrupt()
            return original(port,path,*args,**kwargs)
        with patch.object(comfy,'request_json',side_effect=interrupt):
            with self.assertRaises(KeyboardInterrupt):self.run_fake()
        self.assert_stopped()

    def test_occupied_port_does_not_spawn_or_kill_existing_process(self):
        with socket.socket() as sock:
            sock.bind(('127.0.0.1',self.port));sock.listen()
            with patch.object(comfy.subprocess,'Popen') as spawn,patch.object(comfy.os,'killpg') as kill:
                with self.assertRaisesRegex(comfy.ComfyError,'occupied'):self.run_fake()
                spawn.assert_not_called();kill.assert_not_called()
            self.assertEqual(sock.getsockname()[1],self.port)

    def test_foreign_listener_race_refuses_requests(self):
        with patch.object(comfy,'listener_owned',return_value=False),patch.object(comfy,'request_json') as request:
            with self.assertRaisesRegex(comfy.ComfyError,'another process'):self.run_fake()
            request.assert_not_called()

    def test_paths_credentials_and_remote_payloads_are_rejected(self):
        for value in ('../outside.png','/etc/passwd','https://example.invalid/image.png','data:image/png;base64,abc'):
            graph={'1':{'class_type':'LoadImage','inputs':{'image':value}}}
            with self.subTest(value=value),self.assertRaises(comfy.ComfyError):comfy.validate_graph(graph,self.job)
        (self.job/'escape').symlink_to(self.root)
        with self.assertRaises(comfy.ComfyError):comfy.safe_job_path(self.job,'escape/private')
        with self.assertRaises(comfy.ComfyError):comfy.validate_graph({'1':{'class_type':'API','inputs':{'api_key':'private'}}},self.job)
        self.config['comfy_extra_args']=['--listen','0.0.0.0']
        with patch.object(comfy.subprocess,'Popen') as spawn:
            with self.assertRaises(comfy.ComfyError):self.run_fake()
            spawn.assert_not_called()

    def test_command_is_offline_loopback_and_only_allows_requested_custom_nodes(self):
        self.config['comfy_custom_nodes']=['ComfyUI-GGUF']
        command,root,port=comfy.build_command(self.config,self.job,self.state,self.job/'temporary')
        self.assertEqual(command[command.index('--listen')+1],'127.0.0.1')
        self.assertEqual(command[command.index('--reserve-vram')+1],'3')
        self.assertNotIn('--enable-manager',command)
        for flag in ('--offline','--disable-partner-nodes','--disable-assets','--disable-dynamic-vram','--disable-all-custom-nodes'):
            self.assertIn(flag,command)
        self.assertEqual(command[-2:],['--whitelist-custom-nodes','ComfyUI-GGUF'])
        self.config['comfy_custom_nodes']=['ComfyUI-Manager']
        with self.assertRaises(comfy.ComfyError):comfy.build_command(self.config,self.job,self.state,self.job/'temporary')

    def test_linux_socket_inode_belongs_to_exact_owned_main_process(self):
        # Test the actual ownership implementation, independently of fake HTTP.
        self.owner.stop()
        rows='header\n0: 0100007F:2272 00000000:0000 0A 0:0 0:0 0 1000 0 42\n'
        with patch.object(Path,'read_text',return_value=rows),patch.object(Path,'iterdir',return_value=[Path('/fixture/fd/3')]):
            with patch.object(comfy.os,'readlink',return_value='socket:[42]'):
                self.assertTrue(comfy.listener_owned(SimpleNamespace(pid=123),8818))
            with patch.object(comfy.os,'readlink',return_value='socket:[7]'):
                self.assertFalse(comfy.listener_owned(SimpleNamespace(pid=123),8818))
            self.assertIsNone(comfy.listener_owned(SimpleNamespace(pid=123),8819))

    def test_network_filesystem_is_not_accepted_for_private_user_state(self):
        self.local.stop()
        for filesystem in ('cifs','nfs4','9p','fuse.sshfs'):
            with self.subTest(filesystem=filesystem),patch.object(comfy.subprocess,'check_output',return_value=json.dumps({'filesystems':[{'fstype':filesystem}]})):
                with self.assertRaises(comfy.ComfyError):comfy.verify_local_state(self.state)


if __name__=='__main__':unittest.main()
