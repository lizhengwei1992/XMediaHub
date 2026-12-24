"""Local generation stages. Each heavyweight model lives in its own process.

Only derived artifacts are written to the NAS job directory. No remote-code
model loaders, automatic downloads, or cloud image/video requests are used.
"""
import argparse
import gc
import json
import os
from pathlib import Path
import resource
import subprocess
import sys
import time


def atomic(path, value):
    tmp = path.with_suffix('.tmp.json')
    tmp.write_text(json.dumps(value, ensure_ascii=False, indent=2))
    tmp.replace(path)


def resolve(root, relative):
    path = (root / relative).resolve()
    if not path.is_relative_to(root.resolve()):
        raise ValueError('Artifact path outside output root')
    return path


def metrics(torch, started):
    return {'seconds': round(time.monotonic()-started, 2),
            'cuda_peak_allocated_mib': round(torch.cuda.max_memory_allocated()/1024**2),
            'process_peak_rss_mib': round(resource.getrusage(resource.RUSAGE_SELF).ru_maxrss/1024)}


def images(cfg, job, job_path):
    import torch
    from diffusers import StableDiffusionXLPipeline, StableDiffusionXLImg2ImgPipeline
    t = time.monotonic()
    pipe = StableDiffusionXLPipeline.from_pretrained(
        cfg['image_model'], torch_dtype=torch.float16, variant='fp16',
        use_safetensors=True, local_files_only=True, add_watermarker=False).to('cuda')
    pipe.enable_vae_slicing()
    # Share the same weights; later shots refer to the first keyframe rather
    # than independently reinventing the character and visual style.
    variation = StableDiffusionXLImg2ImgPipeline.from_pipe(pipe)
    reference = None
    root = Path(cfg['output_root'])
    for i, shot in enumerate(job['shots']):
        prompt = ('Claymation, 3D animated film still, soft studio lighting, pastel colors, '
                  'one character in a single full-frame scene. ' + shot['prompt'])
        # Silent CLIP truncation can remove the action or learning prop entirely.
        for tokenizer in (pipe.tokenizer, pipe.tokenizer_2):
            if len(tokenizer(prompt).input_ids) > tokenizer.model_max_length:
                raise ValueError('Storyboard visual prompt exceeds the image model token limit; shorten it before generating')
        params = dict(prompt=prompt, negative_prompt='comic, collage, grid, panels, split screen, illustration, drawing, 2d, vector, photograph, text, watermark, letters, scary, deformed, blurry, extra limbs, multiple characters, duplicate character',
                      guidance_scale=6, generator=torch.Generator('cuda').manual_seed(1703))
        if reference is None:
            image = pipe(**params, width=768, height=512, num_inference_steps=25).images[0]
            reference = image
        else:
            image = variation(**params, image=reference, strength=.45, num_inference_steps=30).images[0]
        path = job_path.parent / f'shot-{i+1:02d}.png'
        image.save(path)
        shot['image_relative_path'] = str(path.relative_to(root))
        atomic(job_path, job)
        print(f'Image {i+1}/{len(job["shots"])} saved', flush=True)
    job.setdefault('inference_metrics', {})['images'] = metrics(torch, t)
    atomic(job_path, job)


def encode(cfg, job, job_path):
    import torch
    from transformers import T5EncoderModel, T5Tokenizer
    from safetensors.torch import save_file
    t = time.monotonic()
    root = Path(cfg['video_model'])
    tokenizer = T5Tokenizer.from_pretrained(root/'tokenizer', local_files_only=True)
    encoder = T5EncoderModel.from_pretrained(root/'text_encoder', torch_dtype=torch.bfloat16,
                                           low_cpu_mem_usage=True, local_files_only=True).to('cuda').eval()
    with torch.inference_mode():
        for i, shot in enumerate(job['shots']):
            prompt = ('A warm claymation animated film for children. '+shot['prompt']+
                      ' Gentle natural character movement, subtle blinking, steady camera, consistent characters, no text.')
            tokens = tokenizer(prompt, padding='max_length', max_length=256, truncation=True,
                               add_special_tokens=True, return_tensors='pt')
            mask = tokens.attention_mask.bool().to('cuda')
            embeds = encoder(tokens.input_ids.to('cuda'), attention_mask=mask)[0]
            save_file({'prompt_embeds':embeds.cpu().contiguous(), 'prompt_attention_mask':mask.cpu().contiguous()},
                      str(job_path.parent/f'prompt-{i+1:02d}.safetensors'))
    job.setdefault('inference_metrics', {})['text_encoding'] = metrics(torch, t)
    atomic(job_path, job)


def video(cfg, job, job_path):
    # This separate process exits before video weights are loaded, including
    # its CPU allocator and CUDA context. DeepSeek is not a video text encoder.
    subprocess.run([sys.executable, __file__, 'encode', '--config', cfg['_config'], '--job', str(job_path)], check=True)
    job = json.loads(job_path.read_text())
    import torch
    from PIL import Image, ImageOps
    from safetensors.torch import load_file
    from diffusers import LTXConditionPipeline, LTXVideoTransformer3DModel, AutoencoderKLLTXVideo, FlowMatchEulerDiscreteScheduler
    from diffusers.utils import export_to_video
    t = time.monotonic()
    root = Path(cfg['video_model']); output = Path(cfg['output_root'])
    checkpoint = str(root/'ltxv-2b-0.9.8-distilled.safetensors')
    config = str(root/'diffusers-config')
    transformer = LTXVideoTransformer3DModel.from_single_file(checkpoint, config=config, subfolder='transformer',
        torch_dtype=torch.bfloat16, local_files_only=True)
    vae = AutoencoderKLLTXVideo.from_single_file(checkpoint, config=config, subfolder='vae',
        torch_dtype=torch.bfloat16, local_files_only=True)
    scheduler = FlowMatchEulerDiscreteScheduler.from_pretrained(config, subfolder='scheduler', local_files_only=True)
    pipe = LTXConditionPipeline(transformer=transformer, vae=vae, scheduler=scheduler, text_encoder=None, tokenizer=None).to('cuda')
    pipe.vae.enable_tiling()
    with torch.inference_mode():
        for i, shot in enumerate(job['shots']):
            condition = load_file(str(job_path.parent/f'prompt-{i+1:02d}.safetensors'))
            image = ImageOps.fit(Image.open(resolve(output,shot['image_relative_path'])).convert('RGB'), (512,320))
            frames = pipe(image=image, prompt_embeds=condition['prompt_embeds'].to('cuda'),
                prompt_attention_mask=condition['prompt_attention_mask'].to('cuda'), width=512, height=320,
                num_frames=73, frame_rate=24, guidance_scale=1,
                timesteps=[1000,993.7,987.5,981.2,975,909.4,725,421.9],
                decode_timestep=.05, decode_noise_scale=.025, image_cond_noise_scale=.025,
                generator=torch.Generator('cuda').manual_seed(2701+i)).frames[0]
            path = job_path.parent/f'shot-{i+1:02d}.mp4'
            export_to_video(frames, str(path), fps=24)
            shot['video_relative_path'] = str(path.relative_to(output))
            atomic(job_path, job)
            print(f'Video {i+1}/{len(job["shots"])} saved', flush=True)
    job.setdefault('inference_metrics', {})['video'] = metrics(torch, t)
    del pipe, transformer, vae
    gc.collect(); torch.cuda.empty_cache()
    if cfg.get('tts_model'):
        import wave
        from piper import PiperVoice, SynthesisConfig
        voice = PiperVoice.load(cfg['tts_model'], use_cuda=False)
        for i, shot in enumerate(job['shots']):
            path = job_path.parent/f'shot-{i+1:02d}.wav'
            with wave.open(str(path),'wb') as wav:
                voice.synthesize_wav(shot['english'], wav, syn_config=SynthesisConfig(length_scale=1.12))
            shot['audio_relative_path'] = str(path.relative_to(output))
        job['voice_note'] = 'Local synthetic English narration; no voice cloning or lip synchronization.'
    atomic(job_path, job)


def main():
    p=argparse.ArgumentParser();p.add_argument('stage',choices=['images','encode','video']);p.add_argument('--config',required=True);p.add_argument('--job',required=True)
    args=p.parse_args(); cfg=json.loads(Path(args.config).read_text());cfg['_config']=args.config
    root=Path(cfg['output_root']).resolve(); job_path=Path(args.job).resolve()
    if not job_path.is_relative_to(root) or job_path.name!='job.json': raise ValueError('Invalid job path')
    mount=json.loads(subprocess.check_output(['findmnt','-J','-T',str(job_path.parent),'-o','FSTYPE,SOURCE']))['filesystems'][0]
    if mount['fstype']!='cifs' or mount['source']!=cfg['output_share']: raise RuntimeError('Expected NAS mount missing')
    os.environ['HF_HUB_OFFLINE']='1';os.environ['TRANSFORMERS_OFFLINE']='1';os.environ['TOKENIZERS_PARALLELISM']='false'
    globals()[args.stage](cfg,json.loads(job_path.read_text()),job_path)


if __name__=='__main__': main()
