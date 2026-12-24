#!/usr/bin/env python3
"""Durable Mac-side photo extraction and text-only import supervisor.

The private config identifies existing verified SSH and source-root bindings.
This process keeps its own bounded CPU queue and wakes to collect remote JSON.
"""
import argparse, concurrent.futures, importlib.util, json, os, pathlib, shlex, sqlite3, subprocess, time, signal, threading
HERE=pathlib.Path(__file__).resolve().parent
spec=importlib.util.spec_from_file_location("collector",HERE/"collect-picture-evidence.py")
collector=importlib.util.module_from_spec(spec);spec.loader.exec_module(collector)

def confirmed_contexts(db,versions):
 tables={r[0] for r in db.execute("select name from sqlite_master where type='table'")}
 contexts={}
 if {'people_faces','people_reviews','people_entities'}.issubset(tables):
  ignored_filter = " and not exists(select 1 from people_ignored g where g.face_id=f.id)" if "people_ignored" in tables else ""
  for r in db.execute("""select f.version_id,f.bbox,p.id,p.name from people_faces f
    join people_reviews r on r.face_id=f.id join people_entities p on p.id=r.person_id
    where f.active=1 and p.merged_into is null""" + ignored_filter + " order by f.version_id,f.id"):

   if r[0] not in versions:continue
   contexts.setdefault(r[0],{}).setdefault('people',[]).append({'personID':r[2],'name':r[3],'bbox':json.loads(r[1])})
 if {'catalog_place_bindings','catalog_place_cache'}.issubset(tables):
  for r in db.execute("""select b.version_id,c.payload from catalog_place_bindings b
    join catalog_place_cache c on c.cell_id=b.cell_id where c.status='resolved'"""):
   if r[0] not in versions:continue
   value=json.loads(r[1]);names=[]
   for key in ['country','administrativeArea','locality','subAdministrativeArea']:
    name=(value.get(key) or '').strip()
    if name and name not in names:names.append(name)
   if names:contexts.setdefault(r[0],{})['place']={'displayName':' · '.join(names),'precision':value['precision']}
 return contexts

def inventory(config):
 db=sqlite3.connect("file:"+config["catalog"]+"?mode=ro",uri=True);db.row_factory=sqlite3.Row
 rows=[dict(r) for r in db.execute("""select i.id assetID,i.version_id versionID,i.source_id sourceID,i.path relativePath,i.kind,
 v.bytes byteSize,v.modified_ms modifiedAtMS,v.digest sampleDigest,s.root macRoot
 from items i join versions v on i.version_id=v.id join sources s on i.source_id=s.id
 where i.kind='image' and i.present=1 and s.enabled=1""")]
 library=db.execute("select library_id from workspace_catalog").fetchone()[0]
 contexts=confirmed_contexts(db,{r['versionID'] for r in rows})
 for row in rows:row['context']=contexts.get(row['versionID'],{})
 db.close()
 try:disabled=json.loads(pathlib.Path(config["catalog"]+".policy.json").read_text()).get("disabled",[])
 except FileNotFoundError:disabled=[]
 return {"libraryID":library,"roots":config["roots"],"items":rows,"disabledFields":disabled}

def main(config):
 state=pathlib.Path(config["state"]);state.mkdir(parents=True,exist_ok=True)
 import fcntl
 lock=(state/"supervisor.lock").open("a")
 fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
 lease=subprocess.Popen(["/usr/bin/caffeinate","-i","-w",str(os.getpid())])
 connection=json.loads(pathlib.Path(config["connection"]).read_text())
 ssh=["ssh","-o","BatchMode=yes","-o","StrictHostKeyChecking=yes","-o","UserKnownHostsFile="+connection["knownHosts"]]
 args=argparse.Namespace(**config);args.manifest=str(state/"full.json")
 pathlib.Path(args.output).mkdir(parents=True,exist_ok=True);pathlib.Path(args.gpu).mkdir(parents=True,exist_ok=True)
 completed=set();failures={};attempts={};retry_at={};lastsync=0;sent=None;start=time.time();active={}
 pulse={"phase":"starting","pid":os.getpid()};stopped=threading.Event()
 def heartbeat():
  while not stopped.is_set():
   collector.pictures.write(state/"heartbeat.json",{**pulse,"at":time.time()})
   stopped.wait(5)
 threading.Thread(target=heartbeat,daemon=True).start()
 try:
  with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
   while not (state/"stop").exists():
    pulse.update(phase="scheduling")
    manifest=inventory(config)
    for item in manifest["items"]:
     key=item["versionID"]
     if key not in completed and key not in active and len(active)<8 and time.time()>=retry_at.get(key,0):
      active[key]=(pool.submit(collector.native_one,item,args),item)
    for key,(future,item) in list(active.items()):
     if not future.done():continue
     try:
      future.result();completed.add(key);failures.pop(key,None);retry_at.pop(key,None)
      error_file=pathlib.Path(args.native)/(key+".error.json")
      if error_file.exists():error_file.unlink()
     except Exception as error:
      attempts[key]=attempts.get(key,0)+1
      failures[key]=str(error)
      retry_at[key]=time.time()+60*2**(attempts[key]-1)
      if attempts[key]>=3:completed.add(key)
      collector.pictures.write(pathlib.Path(args.native)/(key+".error.json"),{"version":key,"error":str(error),"attempts":attempts[key],"retryAt":retry_at[key] if attempts[key]<3 else None})
     del active[key]
    if time.time()-lastsync>60 or sent is None:
     pulse.update(phase="syncing")
     collector.pictures.write(state/"full.json",manifest)
     try:
      # Source pixels never appear in these paths. Only the manifest and JSON evidence cross SSH.
      manifest_stamp=collector.digest({"versions":sorted((x["versionID"],x["sampleDigest"],collector.digest(x.get('context',{}))) for x in manifest["items"]),"disabled":manifest["disabledFields"]})
      if sent!=manifest_stamp:
       subprocess.run(["scp","-q","-o","BatchMode=yes","-o","StrictHostKeyChecking=yes","-o","UserKnownHostsFile="+connection["knownHosts"],
         str(state/"full.json"),connection["sshTarget"]+":"+config["remoteRoot"]+"/full.json.next"],check=True,timeout=45)
       subprocess.run(ssh+[connection["sshTarget"],"mv -- "+shlex.quote(config["remoteRoot"]+"/full.json.next")+" "+shlex.quote(config["remoteRoot"]+"/full.json")],check=True,timeout=20)
       sent=manifest_stamp
      subprocess.run(["rsync","-az","--include=*.json","--exclude=*","-e",shlex.join(ssh),
        connection["sshTarget"]+":"+config["remoteRoot"]+"/results/",args.gpu+"/"],check=True,timeout=60)
      pulse.update(phase="importing")
      accepted=collector.import_ready(manifest,args,lambda value:pulse.update(value))
      collector.pictures.write(state/"import-progress.json",{"indexed":len(manifest["items"]),**accepted,"at":time.time()})
     except Exception as error:
      collector.pictures.write(state/"sync-error.json",{"error":str(error),"at":time.time()})
     lastsync=time.time()
    progress={"state":"running","indexed":len(manifest["items"]),"expected":config["expectedImages"],
              "disabledFields":manifest["disabledFields"],"cpuChecked":len(completed),"cpuFailures":len(failures),"cpuInFlight":len(active),"elapsed":time.time()-start}
    collector.pictures.write(state/"supervisor-progress.json",progress)
    remote=pathlib.Path(args.gpu)/"progress.json"
    gpu=json.loads(remote.read_text()) if remote.exists() else {}
    if len(manifest["items"])==config["expectedImages"] and len(completed)==len(manifest["items"]) and gpu.get("state") in ("complete","partial") and gpu.get("retryable",0)==0 and gpu.get("total")==len(manifest["items"]):
     final_import=collector.import_ready(manifest,args)
     progress["import"]=final_import
     progress["state"]="complete" if not failures and gpu.get("failed")==0 and final_import["failed"]==0 else "partial"
     collector.pictures.write(state/"supervisor-progress.json",progress);break
    time.sleep(1)
 finally:
  stopped.set();lease.terminate()

if __name__=="__main__":
 p=argparse.ArgumentParser();p.add_argument("--config",required=True);a=p.parse_args()
 main(json.loads(pathlib.Path(a.config).read_text()))
