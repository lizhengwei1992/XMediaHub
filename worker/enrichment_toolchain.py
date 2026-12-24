"""Configuration-only preparation plus explicitly gated read-only tool adapters.

Planning never enumerates media directories, reads model weights or contacts a node.
The CLI has no execution switch. Builtin adapters are separately callable by a future
executor and require BOTH executionEnabled and an explicit invocation grant.
"""
import hashlib
import importlib.metadata
import json
import math
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import subprocess
import sys
try:
    from .enrichment_providers import validate_profile
except ImportError:
    from enrichment_providers import validate_profile

FORMAT = 'xmediahub.enrichment-settings.v1'
STAGES = [
    ('metadata', [], 'cpu', 'integrated', ['metadata.raw','capture.time','capture.location','capture.device','capture.auxiliary']),
    ('streams', [], 'cpu', 'integrated', ['technical.container','technical.streams']),
    ('renditions', ['metadata','streams'], 'cpu', 'standalone_adapter', ['derived_artifacts']),
    ('vision', ['renditions'], 'mac_vision', 'standalone_adapter', ['visual.ocr','person.face_detection','person.body_pose','visual.labels']),
    ('faces', ['renditions'], 'cpu', 'standalone_adapter', ['person.face_detection','person.cluster_membership']),
    ('speech', ['streams'], 'cpu', 'standalone_adapter', ['audio.levels','audio.speech_activity','audio.transcript_detail']),
    ('description', ['renditions'], 'provider:vision', 'provider_adapter', ['visual.description','visual.objects','visual.scenes','visual.actions']),
    ('summary', ['metadata','vision','speech','description'], 'provider:text', 'provider_adapter', ['summary.evidence']),
    ('text_embedding', ['summary'], 'provider:embedding', 'provider_adapter', ['derived_artifacts']),
    ('scene_boundaries', ['streams'], 'cpu', 'planned', []),
    ('scene_clusters', ['text_embedding'], 'cpu', 'planned', []),
    ('display_projection', ['metadata','renditions','scene_clusters'], 'cpu', 'planned', []),
]


def digest(value):
    return hashlib.sha256(json.dumps(value,sort_keys=True,ensure_ascii=False,allow_nan=False,separators=(',',':')).encode()).hexdigest()


def absolute(value):
    if not isinstance(value,str) or not value.startswith('/') or value=='/' or '..' in PurePosixPath(value).parts or any(ord(c)<32 for c in value):
        raise ValueError('Expected a non-root absolute path without traversal')
    return str(PurePosixPath(value))


def is_inside(path, root):
    path,root=PurePosixPath(path),PurePosixPath(root)
    return path == root or root in path.parents


def validate_settings(settings):
    if settings.get('format') != FORMAT: raise ValueError('Unknown enrichment settings format')
    ids=set();roots={'macRoot':[],'workerRoot':[]}
    for source in settings.get('sources',[]):
        sid=source.get('id')
        if not isinstance(sid,str) or not sid or sid in ids: raise ValueError('Duplicate or absent source ID')
        ids.add(sid)
        if not isinstance(source.get('enabled'),bool): raise ValueError('Source enabled must be boolean')
        for key in roots:
            value=source.get(key)
            if not value and key=='workerRoot':continue
            path=absolute(value)
            if any(is_inside(path,old) or is_inside(old,path) for old in roots[key]): raise ValueError('Overlapping source roots')
            roots[key].append(PurePosixPath(path))
    profiles={}
    for profile in settings.get('profiles',[]):
        validate_profile(profile) # Pure validation: no env access, network or model load.
        pid=profile.get('id')
        if not isinstance(pid,str) or not pid or pid in profiles:raise ValueError('Duplicate or absent provider ID')
        if any(key.lower() in {'apikey','api_key','token','secret','password'} for key in profile):raise ValueError('Store credential environment references, never secret values')
        if profile.get('locality') not in {'local','cloud'} or profile.get('adapter') not in {'openai_compatible','gemini'}:raise ValueError('Unsupported provider')
        if not isinstance(profile.get('model'),str) or not profile['model'].strip():raise ValueError('Model must be explicitly configured')
        if not isinstance(profile.get('allowMediaUpload',False),bool):raise ValueError('Upload switch must be boolean')
        if profile.get('credentialEnv') and not re.fullmatch(r'[A-Za-z_][A-Za-z0-9_]*',profile['credentialEnv']):raise ValueError('Invalid credential environment reference')
        caps=profile.get('capabilities',[])
        if not isinstance(caps,list) or any(x not in {'vision','text','embedding'} for x in caps):raise ValueError('Unknown provider capability')
        profiles[pid]=profile
    for capability,pid in settings.get('routes',{}).items():
        if capability not in {'vision','text','embedding'} or pid not in profiles or capability not in profiles[pid]['capabilities']:raise ValueError('Provider route capability mismatch')
    runtime=settings.get('runtime',{})
    if not isinstance(runtime.get('executionEnabled',False),bool):raise ValueError('Execution switch must be boolean')
    if type(runtime.get('gpuConcurrency',1)) is not int or runtime.get('gpuConcurrency',1)!=1:raise ValueError('This integration supports a single leased GPU consumer')
    for key in ['derivedRoot','sharedLeasePath']:
        if runtime.get(key):absolute(runtime[key])
    for key in ['personSimilarity','sceneSimilarity']:
        value=settings.get('clustering',{}).get(key,.6)
        if isinstance(value,bool) or not isinstance(value,(int,float)) or not math.isfinite(value) or not 0<=value<=1:raise ValueError('Clustering similarity must be finite in [0,1]')
    return settings


def prepare_plan(settings, inventory=None, node='mac'):
    validate_settings(settings)
    if node not in {'mac','worker'}:raise ValueError('Unknown execution node')
    key='macRoot' if node=='mac' else 'workerRoot'
    sources={s['id']:s for s in settings.get('sources',[]) if s['enabled']}
    profiles={p['id']:p for p in settings.get('profiles',[])}
    output=settings.get('runtime',{}).get('derivedRoot')
    if output:
        out=PurePosixPath(absolute(output))
        for source in settings.get('sources',[]):
            if source.get(key):
                root=PurePosixPath(absolute(source[key]))
                if is_inside(out,root) or is_inside(root,out):raise ValueError('Derived output and originals must be separate')
    stages=[]
    for sid,deps,compute,integration,fields in STAGES:
        blockers=[]
        provider=None
        if compute.startswith('provider:'):
            cap=compute.split(':')[1];provider=profiles.get(settings.get('routes',{}).get(cap))
            if not provider:blockers.append('provider_not_configured')
            elif cap=='vision' and provider['locality']=='cloud' and not provider.get('allowMediaUpload'):blockers.append('cloud_media_upload_disabled')
            elif provider['locality']=='local' and not settings.get('runtime',{}).get('sharedLeasePath'):blockers.append('local_provider_requires_shared_compute_lease')
        if compute=='mac_vision' and node!='mac':blockers.append('requires_independent_mac_stage')
        if sid=='vision' and not settings.get('tools',{}).get('visionExecutable'):blockers.append('vision_executable_not_configured')
        if sid=='faces' and not settings.get('tools',{}).get('faceModelDir'):blockers.append('face_models_not_configured')
        if sid=='speech' and not settings.get('tools',{}).get('speechModelDir'):blockers.append('speech_model_not_configured')
        if sid in {'renditions','speech'} and not output:blockers.append('derived_output_not_configured')
        if integration=='planned':blockers.append('executor_not_implemented')
        stages.append({'id':sid,'dependsOn':deps,'dependencyPolicy':'await_terminal_evidence_and_keep_missing_explicit','compute':compute,'integration':integration,'fields':fields,'blockers':blockers,'providerID':provider['id'] if provider else None,'dispatch':False})
    assets=[];seen=set()
    for asset in (inventory or {}).get('assets',[]):
        aid=asset.get('id');source=sources.get(asset.get('sourceID'))
        if not isinstance(aid,str) or not aid or aid in seen:raise ValueError('Duplicate or absent asset ID')
        seen.add(aid)
        if source is None:raise ValueError('Asset references disabled or unknown source')
        relative=asset.get('relativePath','');path=PurePosixPath(relative)
        if not relative or path.is_absolute() or '..' in path.parts or any(ord(c)<32 for c in relative):raise ValueError('Unsafe relative media path')
        if not asset.get('versionFingerprint'):raise ValueError('Inventory requires version fingerprints from a separate explicit scan')
        kind=asset.get('kind')
        if kind not in {'image','video','audio'}:raise ValueError('Unsupported media kind')
        applicable=[s['id'] for s in stages if not (kind=='image' and s['id'] in {'speech','scene_boundaries'}) and not (kind=='audio' and s['id'] in {'vision','faces','description','scene_boundaries'})]
        assets.append({'id':aid,'sourceID':source['id'],'relativePath':relative,'versionFingerprint':asset['versionFingerprint'],'stages':applicable,'blocked':not bool(source.get(key)),'reason':'source_mapping_missing' if not source.get(key) else None})
    return {'format':'xmediahub.enrichment-preparation.v1','configurationDigest':digest(settings),'node':node,'mode':'plan_only','executionEnabled':False,'mediaOpened':False,'modelsLoaded':False,'networkRequests':0,'sources':[{'id':s['id'],'name':s['name'],'mappingConfigured':bool(s.get(key))} for s in sources.values()],'stages':stages,'assets':assets,'limitations':['Standalone audits are reusable adapters, not a complete resumable v3 library executor.','Planning does not prove paths mounted, tools usable, model capability or quota.','No directory enumeration, model download, inference, database mutation or cloud transmission occurs.']}


def check_tools(settings):
    """Explicit local availability check. Does not execute binaries or touch weights."""
    result=[]
    for name,default in [('exiftool','exiftool'),('ffmpeg','ffmpeg'),('ffprobe','ffprobe'),('visionExecutable','')]:
        value=settings.get('tools',{}).get(name,default)
        if not value:status='unconfigured'
        elif '/' in value:status='explicit_path_not_probed'
        else:status='found_on_path' if shutil.which(value) else 'missing_from_path'
        result.append({'tool':name,'status':status,'executed':False})
    for name in ['faster-whisper','opencv-python-headless','pillow-heif','scenedetect','umap-learn','hdbscan']:
        try:version=importlib.metadata.version(name)
        except importlib.metadata.PackageNotFoundError:version=None
        result.append({'package':name,'version':version,'status':'installed_metadata_only' if version else 'not_installed','imported':False})
    return result


class BuiltinExtractors:
    def __init__(self, settings, node='mac', runner=subprocess.run):
        if node not in {'mac','worker'}:raise ValueError('Unknown execution node')
        self.settings=validate_settings(settings);self.node=node;self.runner=runner

    def extract(self, capability, source_id, relative_path, *, invocation_granted=False):
        if not invocation_granted or not self.settings.get('runtime',{}).get('executionEnabled',False):raise PermissionError('Extraction is disabled; preparation does not authorize execution')
        if capability not in {'metadata','streams'}:raise ValueError('Unsupported builtin capability')
        source=next((s for s in self.settings.get('sources',[]) if s['id']==source_id and s['enabled']),None)
        if source is None:raise ValueError('Unknown enabled source')
        root=Path(absolute(source.get('macRoot' if self.node=='mac' else 'workerRoot')))
        relative=PurePosixPath(relative_path)
        if not relative_path or relative.is_absolute() or '..' in relative.parts:raise ValueError('Invalid relative path')
        path=root/relative_path
        for part in [path,*path.parents]:
            if part.is_symlink():raise ValueError('Symlink input refused')
        resolved=path.resolve(strict=True)
        if root.resolve() not in resolved.parents or not resolved.is_file():raise ValueError('Input outside source')
        before=resolved.stat()
        executable=self.settings.get('tools',{}).get('exiftool' if capability=='metadata' else 'ffprobe', 'exiftool' if capability=='metadata' else 'ffprobe')
        command=[executable,'-json','-G1:4','-a','-s','-n','-struct','-api','QuickTimeUTC=0',str(resolved)] if capability=='metadata' else [executable,'-v','error','-show_format','-show_streams','-show_chapters','-of','json',str(resolved)]
        run=self.runner(command,stdin=subprocess.DEVNULL,capture_output=True,text=True,timeout=90)
        after=resolved.stat()
        if (before.st_size,before.st_mtime_ns)!=(after.st_size,after.st_mtime_ns):raise ValueError('Input changed during extraction')
        if run.returncode:raise RuntimeError('Extractor failed; private stderr omitted')
        value=json.loads(run.stdout)
        return {'status':'complete','capability':capability,'sourceID':source_id,'relativePath':relative_path,'evidenceKind':'embedded' if capability=='metadata' else 'measured','value':value,'inputStatUnchanged':True,'fullContentIntegrityVerified':False,'commandRecipe':command[:-1],'integrationBoundary':'raw adapter result; normalize and bind immutable version before v3 import'}
