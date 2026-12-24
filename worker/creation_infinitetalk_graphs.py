"""Audio-driven single-speaker InfiniteTalk, using its windowed sampling loop.

Contracts follow WanVideoWrapper a7439db30bed0c5b5fa437d77ae8a7bb220dfd00.
The sampler returns decoded [-1, 1] video in samples['video'], not a latent
that may be passed to SaveLatent. The private bounded saver consumes it per
frame; the runner later trims only the trailing window surplus. Audio starts
at frame zero: the old singing workflow's four-frame crop is not assumed.
"""
from collections.abc import Mapping

from creation_comfy_graphs import _integer, _model, _node, _number
from creation_wan_graphs import _artifact


def window_output_frames(target_frames: int, window: int = 81, overlap: int = 25) -> int:
    _integer(target_frames, 'target_frames', 1, 250)
    _integer(window, 'window', 5, 121)
    _integer(overlap, 'overlap', 1, window - 1)
    if (window - 1) % 4 or (overlap - 1) % 4:
        raise ValueError('Window and overlap must be 4n+1')
    frames = window
    while frames < target_frames:
        frames += window - overlap
    return frames


def build_infinitetalk_graph(models: Mapping[str, str], *, conditioning_file: str,
                            reference_image: str, audio_file: str, output_video: str,
                            frames: int, width: int = 832, height: int = 480,
                            seed: int = 2304, audio_cfg: float = 1.0,
                            blocks_to_swap: int = 30) -> dict:
    _integer(frames, 'frames', 25, 250)
    _integer(width, 'width', 256, 1280)
    _integer(height, 'height', 256, 1280)
    _integer(seed, 'seed', 0, 2**64 - 1)
    _integer(blocks_to_swap, 'blocks_to_swap', 0, 40)
    audio_cfg = _number(audio_cfg, 'audio_cfg', 1, 5)
    if width % 16 or height % 16 or window_output_frames(frames) * width * height > 128_000_000:
        raise ValueError('Output exceeds bounded windowed video dimensions')
    for key in ('wan_vae', 'talk_base', 'talk_module', 'talk_lora', 'talk_wav2vec', 'talk_clip_vision'):
        if not _model(models, key).endswith('.safetensors'):
            raise ValueError('Expected a safetensors model')
    if 'infinite' not in _model(models, 'talk_module').lower():
        raise ValueError('InfiniteTalk adapter filename must identify its model type')
    return {
        '1': _node('XMHLoadConditioning', filename=_artifact(conditioning_file, 'conditioning_file', '.safetensors')),
        '2': _node('WanVideoTextEmbedBridge', positive=['1', 0], negative=['1', 1]),
        '3': _node('LoadImage', image=_artifact(reference_image, 'reference_image')),
        '4': _node('LoadAudio', audio=_artifact(audio_file, 'audio_file', '.wav')),
        '5': _node('Wav2VecModelLoader', model=_model(models, 'talk_wav2vec'), base_precision='fp16', load_device='offload_device'),
        '6': _node('MultiTalkWav2VecEmbeds', wav2vec_model=['5', 0], audio_1=['4', 0], normalize_loudness=True,
                   num_frames=frames, fps=25.0, audio_scale=1.0, audio_cfg_scale=audio_cfg,
                   multi_audio_type='para', add_noise_floor=False, smooth_transients=False),
        '7': _node('CLIPVisionLoader', clip_name=_model(models, 'talk_clip_vision')),
        '8': _node('WanVideoClipVisionEncode', clip_vision=['7', 0], image_1=['3', 0], strength_1=1.0,
                   strength_2=1.0, crop='center', combine_embeds='average', force_offload=True, tiles=0, ratio=0.5),
        '9': _node('WanVideoVAELoader', model_name=_model(models, 'wan_vae'), precision='bf16', use_cpu_cache=True, verbose=False),
        '10': _node('WanVideoImageToVideoMultiTalk', vae=['9', 0], width=width, height=height,
                    frame_window_size=81, motion_frame=25, force_offload=True, colormatch='mkl',
                    start_image=['3', 0], tiled_vae=True, clip_embeds=['8', 0], mode='infinitetalk'),
        '11': _node('MultiTalkModelLoader', model=_model(models, 'talk_module')),
        '12': _node('WanVideoBlockSwap', blocks_to_swap=blocks_to_swap, offload_img_emb=True,
                    offload_txt_emb=True, use_non_blocking=False, vace_blocks_to_swap=0, prefetch_blocks=0, block_swap_debug=False),
        '13': _node('WanVideoLoraSelect', lora=_model(models, 'talk_lora'), strength=1.0, low_mem_load=False, merge_loras=False),
        '14': _node('WanVideoModelLoader', model=_model(models, 'talk_base'), base_precision='fp16',
                    quantization='fp8_e4m3fn_scaled', load_device='offload_device', attention_mode='sdpa',
                    block_swap_args=['12', 0], multitalk_model=['11', 0], lora=['13', 0], rms_norm_function='default'),
        '15': _node('WanVideoSampler', model=['14', 0], image_embeds=['10', 0], text_embeds=['2', 0],
                    multitalk_embeds=['6', 0], steps=4, cfg=1.0, shift=11.0, seed=seed,
                    force_offload=True, scheduler='flowmatch_distill', riflex_freq_index=0,
                    denoise_strength=1.0, batched_cfg=False, rope_function='comfy', start_step=0,
                    end_step=-1, add_noise_to_samples=False),
        '16': _node('XMHSaveTalkSamples', samples=['15', 0], filename=_artifact(output_video, 'output_video', '.mp4'),
                    expected_frames=window_output_frames(frames)),
    }
