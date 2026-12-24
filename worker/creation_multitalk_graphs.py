"""Short single-speaker MultiTalk graphs for an independently authored shot.

Contracts are pinned to ComfyUI-WanVideoWrapper revision
a7439db30bed0c5b5fa437d77ae8a7bb220dfd00. MultiTalk is a separate audio module
on a Wan2.1 I2V 480p base; its 2.7 GB checkpoint is NOT a complete video model.
Use a preceding build_wan_text_encode_graph process for UMT5 conditioning,
then sampling and decoding in separate processes. No acceleration LoRA is used.

The caller must supply a single visible speaker and a mono waveform padded to
at least frames / 25 seconds. Audio must be muxed unchanged after video decode;
these graphs save silent video. They do not imply tested lip-sync quality.
"""

from collections.abc import Mapping

from creation_comfy_graphs import Graph, _integer, _model, _node, _number
from creation_wan_graphs import _artifact


def build_multitalk_sample_graph(
    models: Mapping[str, str], *, conditioning_file: str, reference_image: str,
    audio_file: str, latent_prefix: str, width: int = 832, height: int = 480,
    frames: int = 81, seed: int = 0, steps: int = 40, cfg: float = 5.0,
    audio_cfg: float = 1.0, shift: float = 5.0, blocks_to_swap: int = 30,
) -> Graph:
    """Sample one speaker; persist only the standard no-extra-reference latent.

    Required keys: multitalk_base, multitalk_module, multitalk_wav2vec,
    multitalk_clip_vision, wan_vae. The base is a scaled FP8 Wan2.1 I2V 480p
    checkpoint. No UMT5 model is loaded by this process. Block swapping and
    ordinary SDPA avoid requiring an unverified attention extension.
    """
    _integer(width, "width", 256, 1280)
    _integer(height, "height", 256, 1280)
    _integer(frames, "frames", 5, 121)
    if width % 16 or height % 16 or (frames - 1) % 4:
        raise ValueError("MultiTalk requires dimensions divisible by 16 and 4n+1 frames")
    if width * height * frames > 64_000_000:
        raise ValueError("Shot exceeds the bounded video artifact pixel budget")
    _integer(seed, "seed", 0, 2**64 - 1)
    _integer(steps, "steps", 10, 100)
    _integer(blocks_to_swap, "blocks_to_swap", 0, 40)
    cfg = _number(cfg, "cfg", 1, 15)
    audio_cfg = _number(audio_cfg, "audio_cfg", 1, 15)
    shift = _number(shift, "shift", 0.01, 100)
    for key in ("multitalk_base", "multitalk_module", "multitalk_wav2vec",
                "multitalk_clip_vision", "wan_vae"):
        if not _model(models, key).endswith(".safetensors"):
            raise ValueError(f"{key} must be the selected safetensors checkpoint")
    return {
        "1": _node("XMHLoadConditioning", filename=_artifact(
            conditioning_file, "conditioning_file", ".safetensors")),
        "2": _node("WanVideoTextEmbedBridge", positive=["1", 0], negative=["1", 1]),
        "3": _node("LoadImage", image=_artifact(reference_image, "reference_image")),
        "4": _node("LoadAudio", audio=_artifact(audio_file, "audio_file", ".wav")),
        "5": _node("Wav2VecModelLoader", model=_model(models, "multitalk_wav2vec"),
                   base_precision="fp16", load_device="offload_device"),
        "6": _node("MultiTalkWav2VecEmbeds", wav2vec_model=["5", 0], audio_1=["4", 0],
                   normalize_loudness=False, num_frames=frames, fps=25.0,
                   audio_scale=1.0, audio_cfg_scale=audio_cfg, multi_audio_type="para",
                   add_noise_floor=False, smooth_transients=False),
        "7": _node("CLIPVisionLoader", clip_name=_model(models, "multitalk_clip_vision")),
        "8": _node("WanVideoClipVisionEncode", clip_vision=["7", 0], image_1=["3", 0],
                   strength_1=1.0, strength_2=1.0, crop="center", combine_embeds="average",
                   force_offload=True, tiles=0, ratio=0.5),
        "9": _node("WanVideoVAELoader", model_name=_model(models, "wan_vae"),
                   precision="bf16", use_cpu_cache=True, verbose=False),
        "10": _node("WanVideoImageToVideoEncode", width=width, height=height,
                    num_frames=frames, noise_aug_strength=0.0, start_latent_strength=1.0,
                    end_latent_strength=1.0, force_offload=True, vae=["9", 0],
                    clip_embeds=["8", 0], start_image=["3", 0],
                    fun_or_fl2v_model=False, tiled_vae=True),
        "11": _node("MultiTalkModelLoader", model=_model(models, "multitalk_module")),
        "12": _node("WanVideoBlockSwap", blocks_to_swap=blocks_to_swap,
                    offload_img_emb=True, offload_txt_emb=True, use_non_blocking=False,
                    vace_blocks_to_swap=0, prefetch_blocks=0, block_swap_debug=False),
        "13": _node("WanVideoModelLoader", model=_model(models, "multitalk_base"),
                    base_precision="bf16", quantization="fp8_e4m3fn_scaled",
                    load_device="offload_device", attention_mode="sdpa",
                    block_swap_args=["12", 0], multitalk_model=["11", 0],
                    rms_norm_function="default"),
        "14": _node("WanVideoSampler", model=["13", 0], image_embeds=["10", 0],
                    text_embeds=["2", 0], multitalk_embeds=["6", 0], steps=steps,
                    cfg=cfg, shift=shift, seed=seed, force_offload=True, scheduler="unipc",
                    riflex_freq_index=0, denoise_strength=1.0, batched_cfg=False,
                    rope_function="comfy", start_step=0, end_step=-1,
                    add_noise_to_samples=False),
        "15": _node("SaveLatent", samples=["14", 0],
                    filename_prefix=_artifact(latent_prefix, "latent_prefix")),
    }


def build_multitalk_decode_graph(
    models: Mapping[str, str], *, input_latent: str, output_video: str,
) -> Graph:
    """Decode the standard Wan2.1 latent using only its VAE, at native 25 fps."""
    return {
        "1": _node("WanVideoVAELoader", model_name=_model(models, "wan_vae"),
                   precision="bf16", use_cpu_cache=True, verbose=False),
        "2": _node("LoadLatent", latent=_artifact(input_latent, "input_latent", ".latent")),
        "3": _node("WanVideoDecode", vae=["1", 0], samples=["2", 0],
                   enable_vae_tiling=True, tile_x=320, tile_y=320,
                   tile_stride_x=160, tile_stride_y=160, normalization="default"),
        "4": _node("XMHSaveVideoFrames", images=["3", 0], fps=25.0,
                   filename=_artifact(output_video, "output_video", ".mp4")),
    }
