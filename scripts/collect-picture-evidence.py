#!/usr/bin/env python3
"""Combine independently collected photo evidence into the versioned catalog."""
import argparse
import concurrent.futures
import hashlib
import importlib.util
import json
import os
import re
from pathlib import Path
import sqlite3
import subprocess
import time

ROOT=Path(__file__).resolve().parents[1]
spec=importlib.util.spec_from_file_location("pictures",ROOT/"worker/picture_enrichment.py")
pictures=importlib.util.module_from_spec(spec);spec.loader.exec_module(pictures)
FIELDS={
"metadata.raw":"object","metadata.time_candidates":"array","file.identity":"object","technical.container":"object","technical.streams":"array",
"capture.time":"object","capture.location":"object","capture.device":"object","capture.exposure":"object","capture.orientation":"object","capture.auxiliary":"object",
"visual.description":"string","visual.objects":"array","visual.scenes":"array","visual.actions":"array","visual.ocr":"array","visual.labels":"array",
"visual.saliency":"array","visual.spatial_relations":"array","visual.composition":"array","visual.uncertainties":"array","visual.quality":"object","visual.color":"object",
"audio.transcript":"string","audio.events":"array","audio.music":"object","audio.levels":"object","audio.speech_activity":"array","audio.transcript_detail":"object",
"capture.motion_samples":"array","person.face_detection":"object","person.embedded_regions":"array","person.body_pose":"array","person.cluster_membership":"object","summary.evidence":"string"}

def digest(obj):
 return hashlib.sha256(json.dumps(obj,ensure_ascii=False,sort_keys=True,separators=(",",":"),allow_nan=False).encode()).hexdigest()

def exif_group(meta, words):
 return {k:v for k,v in meta.items() if any(w.lower() in k.partition(":")[2].lower() for w in words) and not k.startswith(("System:","ExifTool:"))}

def properties(item, native, meta, gpu):
 rows={}
 def add(field,value=None,text="",kind="measured",status=None,tags=None):
  if status is None:status="present" if value is not None and value!=[] and value!={} else "not_present"
  rows[field]={"value":value if status in ("present","uncertain") else None,"text":text,"status":status,"evidenceKind":kind,"sourceTags":tags or []}
 for f in FIELDS:
  add(f,status="unsupported" if f.startswith("audio.") or f=="technical.streams" else "not_run",
      text="静态图片不适用音视频流分析" if f.startswith("audio.") or f=="technical.streams" else "尚未运行该提取器")
 add("file.identity",{k:item[k] for k in ("byteSize","modifiedAtMS","sampleDigest")},"首尾摘要及文件大小、修改时间绑定的原件版本")
 if meta:
  clean={k:v for k,v in meta.items() if not k.startswith(("System:","SourceFile"))}
  add("metadata.raw",clean,"ExifTool 原始内嵌元数据",kind="embedded",tags=["ExifTool"])
  container=exif_group(meta,["FileType","MIMEType","ImageWidth","ImageHeight","BitsPerSample","ColorSpace","ColorComponents","Compression","EncodingProcess"])
  add("technical.container",container,"图片封装、尺寸和颜色编码",kind="embedded")
  candidates=exif_group(meta,["DateTimeOriginal","CreateDate","OffsetTime","SubSecTime","GPSDate","GPSTime"])
  add("metadata.time_candidates",[{"tag":k,"raw":v} for k,v in candidates.items()],"内嵌拍摄时间候选",kind="embedded",tags=list(candidates))
  stamp=None;family="Original"
  for suffix in [":SubSecDateTimeOriginal",":DateTimeOriginal",":SubSecCreateDate",":CreateDate"]:
   stamp=next(((k,v) for k,v in candidates.items() if k.endswith(suffix) and not k.startswith("File:")),None)
   if stamp:
    family="Digitized" if "CreateDate" in suffix else "Original"
    break
  if stamp and isinstance(stamp[1],str):
   raw=stamp[1]
   subseconds=next((str(v) for k,v in candidates.items() if k.endswith(":SubSecTime"+family)),None)
   if subseconds and subseconds.isdigit() and not re.search(r":[0-9]{2}\.[0-9]",raw):
    raw=re.sub(r"(:[0-9]{2})([+-][0-9]{2}:[0-9]{2})?$",lambda m:m[1]+"."+subseconds+(m[2] or ""),raw)
   time_value={"raw":raw,"timezoneStatus":"unknown","precision":"subsecond" if re.search(r":[0-9]{2}\.[0-9]",raw) else "second"}
   match=re.search(r"([+-][0-9]{2}:[0-9]{2})$",raw)
   offset=match[1] if match else next((str(v) for k,v in candidates.items() if k.endswith(":OffsetTime"+family)),None)
   if offset and re.fullmatch(r"[+-][0-9]{2}:[0-9]{2}",offset):
    minutes=(int(offset[1:3])*60+int(offset[4:6]))*(1 if offset[0]=="+" else -1)
    if abs(minutes)<=840:time_value.update(timezoneStatus="known_offset",offsetMinutes=minutes)
   add("capture.time",time_value,raw,kind="embedded",tags=[stamp[0]])
  else:add("capture.time",text="未读到内嵌拍摄时间",kind="embedded")
  location={}
  for k,v in meta.items():
   if k.endswith(":GPSLatitude") and isinstance(v,(int,float)):location["latitude"]=v
   if k.endswith(":GPSLongitude") and isinstance(v,(int,float)):location["longitude"]=v
   if k.endswith(":GPSAltitude") and isinstance(v,(int,float)):location["altitudeM"]=v
  if "latitude" in location and "longitude" in location:
   if any(k.endswith(":GPSLatitudeRef") and v=="S" for k,v in meta.items()):location["latitude"]=-abs(location["latitude"])
   if any(k.endswith(":GPSLongitudeRef") and v=="W" for k,v in meta.items()):location["longitude"]=-abs(location["longitude"])
   add("capture.location",location,"内嵌 GPS 经纬度",kind="embedded")
  else:add("capture.location",text="未读到完整内嵌 GPS 坐标",kind="embedded")
  for field,words,label in [
   ("capture.device",["Make","Model","Lens","Software"],"拍摄设备与软件"),
   ("capture.exposure",["Exposure","ISO","FNumber","FocalLength","Aperture","Shutter","Flash","WhiteBalance"],"曝光与镜头参数"),
   ("capture.orientation",["Orientation","Rotation"],"显示方向"),
   ("capture.motion_samples",["Acceleration","Angular","Gyro"],"运动传感器标签"),
   ("person.embedded_regions",["RegionName","RegionType","RegionArea","PersonInImage"],"内嵌人物区域")]:
   value=exif_group(meta,words)
   if FIELDS[field]=="array":value=[{"tag":k,"value":v} for k,v in value.items()]
   add(field,value,label,kind="embedded")
 if native and native.get("status")=="completed":
  add("capture.auxiliary",native.get("auxiliary_resources"),"ImageIO 辅助资源探测，false 表示本次未返回资源",kind="embedded")
  for field,key,label in [("visual.ocr","ocr","图片文字"),("visual.labels","classification","图像分类候选"),("visual.saliency","saliency","注意力区域"),("person.body_pose","body_pose","人体姿态关键点")]:
   result=native.get(key,{})
   value=result.get("value")
   status=None if result.get("status")=="completed" and isinstance(value,list) else "failed"
   text=" ".join(str(x.get("text",x.get("label",""))) for x in (value if isinstance(value,list) else []) if isinstance(x,dict)) or label
   add(field,value,text,kind="inferred",status=status,tags=["Apple Vision "+str(result.get("revision",""))])
  faces=native.get("faces",{})
  if not isinstance(faces.get("value"),list):faces={**faces,"value":[],"status":"failed"}
  add("person.face_detection",{"faces":faces.get("value",[]),"count":len(faces.get("value",[]))},
      "检测到 "+str(len(faces.get("value",[])))+" 个候选人脸；身份未命名",kind="inferred",status=None if faces.get("status")=="completed" and isinstance(faces.get("value"),list) else "failed")
  add("visual.quality",{"faceCapture":native.get("face_capture_quality",{}),"decodedSize":native.get("decoded_size")},
      "人脸捕捉质量与解码尺寸；不代表全图主观画质",kind="inferred")
 elif native and native.get("status")!="completed":
  for field in ["visual.ocr","visual.labels","visual.saliency","person.body_pose","person.face_detection","visual.quality","capture.auxiliary"]:
   add(field,status="failed",text="本次 Apple Vision / ImageIO 提取失败",kind="inferred")
 if gpu and gpu.get("state")=="complete":
  if any(gpu.get("identity",{}).get(k)!=item[k] for k in ("versionID","byteSize","modifiedAtMS","sampleDigest")):raise ValueError("GPU result input identity mismatch")
  c=gpu["content"]
  for field,key in [("visual.description","description"),("visual.objects","objects"),("visual.actions","visible_actions"),
                    ("visual.scenes","scene_tags"),("visual.spatial_relations","spatial_relations"),("visual.composition","lighting_and_composition"),
                    ("visual.uncertainties","uncertainties")]:
   value=c[key];text=value if isinstance(value,str) else " ".join(value)
   add(field,value,text,kind="inferred",tags=[gpu["identity"]["model"],gpu["identity"]["recipe"]])
  add("visual.color",{"meanRGB":gpu["metadata"]["meanRGB"],"stddevRGB":gpu["metadata"]["stddevRGB"]},"解码后 RGB 色彩均值和标准差")
  add("summary.evidence",c["description"],c["description"],kind="inferred",tags=[gpu["identity"]["model"]])
 elif gpu and gpu.get("state")=="failed":
  for f in ["visual.description","visual.objects","visual.actions","visual.scenes","visual.spatial_relations","visual.composition","visual.uncertainties","summary.evidence"]:
   add(f,status="failed",text="本次图像模型未完成",kind="inferred")
 return rows

def envelope(item,library,rows,prior):
 evidence=[]
 for field,value in rows.items():
  stable={"field":field,"fieldVersion":1,**value}
  previous=prior.get(field,{})
  if previous and (value["status"]=="not_run" or all(previous.get(k)==v for k,v in stable.items())):continue
  identity="picture-"+digest({"version":item["versionID"],"property":stable,"supersedes":previous.get("id")})[:40]
  prop={"id":identity,"runID":"photo-"+item["versionID"],"scopeID":"asset-"+item["assetID"],
        "evidenceObservationIDs":[],**stable}
  if field in prior:prop["supersedesID"]=prior[field]["id"]
  evidence.append({"versionID":item["versionID"],"producer":"XMediaHub Photo Tools / Qwen3.5",
                   "recipeVersion":pictures.RECIPE,"property":prop})
 for e in evidence:
  if e["property"]["field"]=="summary.evidence" and e["property"]["status"]=="present":
   dependency=next((x["property"]["id"] for x in evidence if x["property"]["field"]=="visual.description"),prior.get("visual.description",{}).get("id"))
   if dependency:e["property"]["evidencePropertyIDs"]=[dependency]
 return {"format":"xmediahub.catalog-evidence.v1","libraryID":library,"evidence":evidence}

def policy(args):
 try:return json.loads(Path(args.catalog+".policy.json").read_text()).get("disabled",[])
 except FileNotFoundError:return []

def native_one(item,args):
 if getattr(args,"preserve_existing",False):return native_one_preserving(item,args)
 root=Path(args.native);root.mkdir(parents=True,exist_ok=True)
 path=Path(item["macRoot"])/item["relativePath"]
 if pictures.fingerprint(path)!={k:item[k] for k in ("byteSize","modifiedAtMS","sampleDigest")}:raise ValueError("Source changed before CPU extraction")
 vision=root/(item["versionID"]+".vision.json")
 exif=root/(item["versionID"]+".exif.json")
 try:
  saved=json.loads(exif.read_text())
  valid_exif=isinstance(saved,list) and len(saved)==1 and isinstance(saved[0],dict)
 except (OSError,ValueError):valid_exif=False
 if not valid_exif:
  value=subprocess.run([args.exiftool,"-j","-G1","-n","-a",str(path)],capture_output=True,check=True,timeout=90)
  parsed=json.loads(value.stdout)
  if not isinstance(parsed,list) or len(parsed)!=1 or not isinstance(parsed[0],dict):raise ValueError("Malformed EXIF result")
  pictures.write(exif,parsed)
 disabled=set(policy(args))
 request_fields={"ocr":"visual.ocr","classification":"visual.labels","saliency":"visual.saliency","body_pose":"person.body_pose","faces":"person.face_detection"}
 disabled_requests={k for k,v in request_fields.items() if v in disabled}
 if "person.face_detection" in disabled:disabled_requests.add("face_capture_quality")
 def vision_ok():
  if not vision.exists():return False
  try:value=json.loads(vision.read_text())
  except (ValueError,OSError):return False
  return value.get("input_fingerprint")==pictures.fingerprint(path,native=True) and value.get("status")=="completed" and all(value.get(k,{}).get("status")==("disabled" if k in disabled_requests else "completed") for k in ["ocr","faces","face_capture_quality","classification","body_pose","saliency"])
 if not vision_ok():
  for attempt in range(3):
   temp=root/(item["versionID"]+".attempt-"+str(attempt)+".json")
   if temp.exists():temp.unlink()
   subprocess.run([args.vision,str(path),str(temp)],check=True,timeout=120,env={**os.environ,"XMH_VISION_DISABLE":",".join(sorted(disabled_requests))})
   temp.replace(vision)
   if vision_ok():break
  if not vision_ok():raise RuntimeError("Native image extraction failed after 3 attempts")
 if pictures.fingerprint(path)!={k:item[k] for k in ("byteSize","modifiedAtMS","sampleDigest")}:raise ValueError("Source changed after CPU extraction")
 return item["versionID"]

def import_ready(manifest,args,heartbeat=None):
 if getattr(args,"preserve_existing",False):return import_ready_preserving(manifest,args,heartbeat)
 db=sqlite3.connect("file:"+str(Path(args.catalog))+"?mode=ro",uri=True);db.row_factory=sqlite3.Row
 output=Path(args.output);output.mkdir(parents=True,exist_ok=True)
 count=0;failed=0;stale=0
 for item in manifest["items"]:
  if heartbeat:heartbeat({"current":item["versionID"],"accepted":count,"failed":failed,"stale":stale})
  try:
   key=item["versionID"];native=Path(args.native)/(key+".vision.json");exif=Path(args.native)/(key+".exif.json")
   if not native.exists() or not exif.exists():continue
   gpu=Path(args.gpu)/(key+".json");result=json.loads(gpu.read_text()) if gpu.exists() else None
   meta=json.loads(exif.read_text())[0];vision=json.loads(native.read_text())
   previous={r["field"]:json.loads(r["payload"])["property"] for r in db.execute("""select e.id,e.field,e.payload from catalog_evidence e where e.version_id=?
    and not exists(select 1 from catalog_evidence n where n.supersedes=e.id)""",(key,))}
   rows={k:v for k,v in properties(item,vision,meta,result).items() if k not in policy(args)};env=envelope(item,manifest["libraryID"],rows,previous)
   error_file=output/(item["versionID"]+".import-error.json")
   if not env["evidence"]:
    if error_file.exists():error_file.unlink()
    continue
   if pictures.fingerprint(Path(item["macRoot"])/item["relativePath"])!={k:item[k] for k in ("byteSize","modifiedAtMS","sampleDigest")}:
    stale+=1
    raise ValueError("Indexed source has changed before evidence import")
   if vision.get("input_fingerprint")!=pictures.fingerprint(Path(item["macRoot"])/item["relativePath"],native=True):
    raise ValueError("Native evidence fingerprint does not match current source")
   target=output/(key+".json");pictures.write(target,env)
   done=subprocess.run([args.app,"--import-evidence",str(target),"--catalog",args.catalog],capture_output=True,text=True,timeout=40)
   if done.returncode:raise RuntimeError(done.stderr[-600:])
   count+=len(env["evidence"])
   if error_file.exists():error_file.unlink()
  except Exception as error:
   failed+=1
   pictures.write(output/(item["versionID"]+".import-error.json"),{"version":item["versionID"],"error":str(error)})
 db.close();return {"accepted":count,"failed":failed,"stale":stale}

# Explicit recovery mode: prior observations and identity decisions are immutable
# inputs. New extraction writes only to an independent output directory.
PRESERVED_STATUSES = {"present", "uncertain", "not_present", "unsupported"}
SAFE_REQUEST_FIELDS = {"ocr":"visual.ocr", "classification":"visual.labels", "saliency":"visual.saliency"}
NO_PERSON_REQUESTS = {"faces", "face_capture_quality", "body_pose"}
EXIF_FIELDS = {"metadata.raw", "metadata.time_candidates", "technical.container", "capture.time",
               "capture.location", "capture.device", "capture.exposure", "capture.orientation", "capture.motion_samples"}

def read_json(path):
 try:return json.loads(Path(path).read_text())
 except (OSError, ValueError):return None

def current_properties(db, version):
 rows={}
 for r in db.execute("""select e.field,e.payload from catalog_evidence e where e.version_id=?
  and not exists(select 1 from catalog_evidence n where n.supersedes=e.id)""",(version,)):
  value=json.loads(r[1])["property"]
  # A successful concurrent producer is never displaced by a failed producer.
  if rows.get(r[0],{}).get("status") not in PRESERVED_STATUSES:rows[r[0]]=value
 return rows

def missing_only(rows, prior, disabled=()):
 result={field:value for field,value in rows.items()
         if not field.startswith("person.") and field!="visual.quality" and field not in disabled
         and prior.get(field,{}).get("status") not in PRESERVED_STATUSES
         and value.get("status")!="not_run"}
 # A summary must cite the description that remains effective, rather than a
 # different cached description which recovery intentionally leaves unapplied.
 description=prior.get("visual.description",{})
 if "summary.evidence" in result and description.get("status") in ("present","uncertain"):
  value=description.get("value")
  if isinstance(value,str) and value.strip():
   result["summary.evidence"]={**result["summary.evidence"],"value":value,"text":value,
                               "status":description["status"],"sourceTags":[]}
  else:result.pop("summary.evidence")
 return result

def local_photo_path(item):
 root=Path(item["macRoot"]).resolve(strict=True)
 relative=Path(item["relativePath"])
 if item.get("kind")!="image" or relative.is_absolute() or ".." in relative.parts:
  raise ValueError("Invalid fixed photo input")
 path=root/relative
 if path.resolve(strict=True)!=path or not path.is_file():raise ValueError("Symlink or missing source")
 if pictures.fingerprint(path)!={k:item[k] for k in ("byteSize","modifiedAtMS","sampleDigest")}:
  raise ValueError("Fixed photo version changed")
 return path

def native_cached(item,args,fingerprint):
 merged=None;meta=None
 for root in [*getattr(args,"native_baselines",[]),args.native]:
  prefix=Path(root)/item["versionID"]
  value=read_json(str(prefix)+".vision.json")
  if isinstance(value,dict) and value.get("input_fingerprint")==fingerprint and value.get("status")=="completed":
   if merged is None:merged=dict(value)
   else:
    for key in SAFE_REQUEST_FIELDS:
     if merged.get(key,{}).get("status")!="completed" and value.get(key,{}).get("status")=="completed":
      merged[key]=value[key]
    if "auxiliary_resources" not in merged and "auxiliary_resources" in value:
     merged["auxiliary_resources"]=value["auxiliary_resources"]
  exif=read_json(str(prefix)+".exif.json")
  if meta is None and isinstance(exif,list) and len(exif)==1 and isinstance(exif[0],dict):meta=exif[0]
 return merged,meta

def native_one_preserving(item,args):
 path=local_photo_path(item);fingerprint=pictures.fingerprint(path,native=True)
 output=Path(args.native);output.mkdir(parents=True,exist_ok=True)
 if any(output.resolve()==Path(p).resolve() for p in getattr(args,"native_baselines",[])):
  raise ValueError("Recovery output must differ from original native cache")
 db=sqlite3.connect("file:"+str(Path(args.catalog))+"?mode=ro",uri=True)
 try:prior=current_properties(db,item["versionID"])
 finally:db.close()
 disabled=set(policy(args));vision,meta=native_cached(item,args,fingerprint)
 if meta is None and any(f not in disabled and prior.get(f,{}).get("status") not in PRESERVED_STATUSES for f in EXIF_FIELDS):
  value=subprocess.run([args.exiftool,"-j","-G1","-n","-a",str(path)],capture_output=True,check=True,timeout=90)
  parsed=json.loads(value.stdout)
  if not isinstance(parsed,list) or len(parsed)!=1 or not isinstance(parsed[0],dict):raise ValueError("Malformed EXIF result")
  pictures.write(output/(item["versionID"]+".exif.json"),parsed)
 wanted={request for request,field in SAFE_REQUEST_FIELDS.items()
         if field not in disabled and prior.get(field,{}).get("status") not in PRESERVED_STATUSES
         and (vision or {}).get(request,{}).get("status")!="completed"}
 auxiliary_needed=("capture.auxiliary" not in disabled and prior.get("capture.auxiliary",{}).get("status") not in PRESERVED_STATUSES
                   and "auxiliary_resources" not in (vision or {}))
 if wanted or auxiliary_needed:
  for attempt in range(3):
   target=output/(item["versionID"]+".recovery-"+str(time.time_ns())+".json")
   omitted=NO_PERSON_REQUESTS | (set(SAFE_REQUEST_FIELDS)-wanted)
   subprocess.run([args.vision,str(path),str(target)],check=True,timeout=120,
                  env={**os.environ,"XMH_VISION_DISABLE":",".join(sorted(omitted))})
   result=read_json(target)
   if not isinstance(result,dict) or result.get("input_fingerprint")!=fingerprint or result.get("status")!="completed":
    if attempt==2:raise RuntimeError("Native recovery failed after 3 attempts")
    continue
   # The independent cache combines successful prior requests without rerunning
   # or replacing their original files. Failed requests alone may be retried.
   combined={**(vision or {}),**result}
   for key in SAFE_REQUEST_FIELDS:
    if (vision or {}).get(key,{}).get("status")=="completed":combined[key]=vision[key]
   pictures.write(output/(item["versionID"]+".vision.json"),combined)
   vision=combined
   wanted={k for k in wanted if result.get(k,{}).get("status")!="completed"}
   if not wanted:break
  if wanted:raise RuntimeError("Native recovery requests failed: "+",".join(sorted(wanted)))
 local_photo_path(item)
 return item["versionID"]

def gpu_cached(item,library,args):
 failed=None
 for root in [*getattr(args,"gpu_baselines",[]),args.gpu]:
  value=read_json(Path(root)/(item["versionID"]+".json"))
  if not isinstance(value,dict):continue
  identity=value.get("identity",{})
  if identity.get("libraryID")!=library or any(identity.get(k)!=item[k] for k in ("assetID","versionID","byteSize","modifiedAtMS","sampleDigest")):continue
  if value.get("state")=="complete":return value
  if value.get("state")=="failed":failed=value
 return failed

def import_ready_preserving(manifest,args,heartbeat=None):
 db=sqlite3.connect("file:"+str(Path(args.catalog))+"?mode=ro",uri=True)
 output=Path(args.output);output.mkdir(parents=True,exist_ok=True)
 count=failed=stale=0
 try:
  library=db.execute("select library_id from workspace_catalog").fetchone()[0]
  if library!=manifest["libraryID"]:raise ValueError("Fixed manifest belongs to another library")
  for item in manifest["items"]:
   if heartbeat:heartbeat({"current":item["versionID"],"accepted":count,"failed":failed,"stale":stale})
   try:
    current=db.execute("select 1 from items i join sources s on i.source_id=s.id where i.id=? and i.version_id=? and i.present=1 and s.enabled=1",
                       (item["assetID"],item["versionID"])).fetchone()
    if not current:stale+=1;continue
    prior=current_properties(db,item["versionID"])
    # Read cached fingerprints here; verify source bytes only if there is a new
    # property to publish. Polling an unchanged library never rereads all media.
    candidates=[read_json(Path(root)/(item["versionID"]+".vision.json")) for root in [args.native,*getattr(args,"native_baselines",[])]]
    stamp=next((v.get("input_fingerprint") for v in candidates if isinstance(v,dict) and v.get("status")=="completed"),None)
    vision,meta=native_cached(item,args,stamp) if stamp else (None,None)
    if meta is None:
     for root in [*getattr(args,"native_baselines",[]),args.native]:
      value=read_json(Path(root)/(item["versionID"]+".exif.json"))
      if isinstance(value,list) and len(value)==1 and isinstance(value[0],dict):meta=value[0];break
    gpu=gpu_cached(item,library,args)
    if vision is None and meta is None and gpu is None:continue
    rows=missing_only(properties(item,vision,meta,gpu),prior,policy(args))
    env=envelope(item,library,rows,prior)
    error_file=output/(item["versionID"]+".import-error.json")
    if not env["evidence"]:
     if error_file.exists():error_file.unlink()
     continue
    path=local_photo_path(item)
    if vision and vision.get("input_fingerprint")!=pictures.fingerprint(path,native=True):
     raise ValueError("Native recovery cache does not match original")
    target=output/(item["versionID"]+".json");pictures.write(target,env)
    done=subprocess.run([args.app,"--import-evidence",str(target),"--catalog",args.catalog],capture_output=True,text=True,timeout=40)
    if done.returncode:raise RuntimeError(done.stderr[-600:])
    count+=len(env["evidence"])
    if error_file.exists():error_file.unlink()
   except Exception as error:
    failed+=1;pictures.write(output/(item["versionID"]+".import-error.json"),{"version":item["versionID"],"error":str(error)})
 finally:db.close()
 return {"accepted":count,"failed":failed,"stale":stale}

def main(args):
 manifest=json.loads(Path(args.manifest).read_text())
 if args.cpu:
  done=failed=0;started=time.time()
  with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
   future={pool.submit(native_one,item,args):item for item in manifest["items"]}
   for f in concurrent.futures.as_completed(future):
    try:f.result();done+=1
    except Exception as e:
     failed+=1;item=future[f]
     pictures.write(Path(args.native)/(item["versionID"]+".error.json"),{"error":str(e),"version":item["versionID"]})
    pictures.write(Path(args.output)/"cpu-progress.json",{"total":len(future),"done":done,"failed":failed,"seconds":time.time()-started})
    if (done+failed)%100==0:print(done,failed,flush=True)
 else:print(json.dumps(import_ready(manifest,args)))

if __name__=="__main__":
 p=argparse.ArgumentParser()
 for key in ["manifest","native","gpu","output","catalog","app","vision","exiftool"]:p.add_argument("--"+key,required=True)
 p.add_argument("--cpu",action="store_true");args=p.parse_args();Path(args.output).mkdir(parents=True,exist_ok=True);main(args)
