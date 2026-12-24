"""Local ComfyUI API graphs for editing a real frame and animating its source clip.

These are API prompts, not frontend workflow JSON. Model values are filenames
registered with ComfyUI, possibly including a subdirectory, rather than absolute
NAS paths. Each stage runs in a separate ComfyUI process; in particular, the
Gemma encoder must exit before loading the LTX diffusion model.

Node schemas and connections were checked against these upstream sources:
* Comfy-Org/ComfyUI: comfy_extras/nodes_qwen.py, nodes_canny.py, nodes_lt.py,
  nodes_lt_audio.py, nodes_custom_sampler.py and nodes.py.
* https://github.com/Comfy-Org/workflow_templates (Qwen Image 2.1 image edit).
* https://github.com/Lightricks/ComfyUI-LTXVideo/blob/master/example_workflows/
  2.3/LTX-2.3_ICLoRA_Union_Control_Distilled.json
* https://github.com/city96/ComfyUI-GGUF/blob/main/nodes.py

The LTX graph uses the already-distilled 2.3 GGUF and its matching connectors/
VAEs, so it deliberately omits the example's additional distillation LoRA.
Union-Control ref0.5 gets its downscale factor from the LoRA metadata. It sees
edges from EVERY source frame, while the edited first frame anchors appearance.
No original media is written and no cloud model node is used.
"""

from collections.abc import Mapping
import math
from pathlib import PurePosixPath
from typing import Any


Graph = dict[str, dict[str, Any]]

LTX_DISTILLED_SIGMAS = "1.0, 0.99375, 0.9875, 0.98125, 0.975, 0.909375, 0.725, 0.421875, 0.0"


def _relative(value: str, name: str) -> str:
    """Reject paths that could escape a job or a registered model directory.

    Runtime nodes must additionally reject symlinks outside their configured
    root. Graph building cannot check the remote filesystem.
    """
    if not isinstance(value, str) or not value or value != value.strip():
        raise ValueError(f"{name} must be a nonempty relative filename")
    path = PurePosixPath(value)
    if (path.is_absolute() or any(p in ("", ".", "..") for p in value.split("/"))
            or any(c in value for c in ("\\", "\0", "\n", "\r", ":", "%"))):
        raise ValueError(f"{name} must stay within its configured directory")
    return value


def _model(models: Mapping[str, str], name: str) -> str:
    try:
        value = models[name]
    except KeyError:
        raise ValueError(f"missing model filename: {name}") from None
    return _relative(value, name)


def _integer(value: int, name: str, minimum: int, maximum: int) -> int:
    if isinstance(value, bool) or not isinstance(value, int) or not minimum <= value <= maximum:
        raise ValueError(f"{name} must be an integer between {minimum} and {maximum}")
    return value


def _number(value: float, name: str, minimum: float, maximum: float) -> float:
    if (isinstance(value, bool) or not isinstance(value, (int, float))
            or not math.isfinite(value) or not minimum <= value <= maximum):
        raise ValueError(f"{name} must be between {minimum} and {maximum}")
    return float(value)


def _prompt(value: str, name: str, *, empty: bool = False) -> str:
    if not isinstance(value, str) or (not empty and not value.strip()):
        raise ValueError(f"{name} must be text" + ("" if empty else " and not empty"))
    return value


def _node(class_type: str, **inputs: Any) -> dict[str, Any]:
    return {"class_type": class_type, "inputs": inputs}


def build_qwen_image_edit_graph(
    models: Mapping[str, str], *, image: str, prompt: str, output_prefix: str,
    seed: int = 0, resolution: int = 0, steps: int = 25,
    negative_prompt: str = "", cache_device: str = "auto", cache_dtype: str = "default",
) -> Graph:
    """Cartoonize the actual first frame with Qwen Image 2.1 int8 ConvRot.

    Required model keys: qwen_unet, qwen_clip, qwen_vae. ``image`` is relative
    to the job's input root. ``output_prefix`` is relative to its output root;
    SaveImage adds a counter and extension. Read the actual PNG filename from
    ComfyUI history rather than assuming a fixed name.

    ``resolution=0`` preserves the supplied frame's size, rounded to 32. The
    encoder's own latent output is essential: an unrelated EmptyLatentImage
    can shift the image edit. Prompt enhancement is supplied upstream.
    """
    _integer(seed, "seed", 0, 2**64 - 1)
    _integer(steps, "steps", 1, 10000)
    _integer(resolution, "resolution", 0, 4096)
    if resolution % 32:
        raise ValueError("resolution must be zero or a multiple of 32")
    if cache_device not in ("auto", "gpu", "cpu", "off"):
        raise ValueError("invalid Qwen cache device")
    if cache_dtype not in ("default", "int8", "int4"):
        raise ValueError("invalid Qwen cache dtype")
    return {
        "1": _node("LoadImage", image=_relative(image, "image")),
        "2": _node("CLIPLoader", clip_name=_model(models, "qwen_clip"),
                   type="qwen_image", device="default"),
        "3": _node("VAELoader", vae_name=_model(models, "qwen_vae")),
        "4": _node("TextEncodeQwenImage21", **{
            "clip": ["2", 0], "vae": ["3", 0], "images.image_1": ["1", 0],
            "prompt": _prompt(prompt, "prompt"),
            "negative_prompt": _prompt(negative_prompt, "negative_prompt", empty=True),
            "resolution": resolution,
        }),
        "5": _node("UNETLoader", unet_name=_model(models, "qwen_unet"), weight_dtype="default"),
        "6": _node("QwenImage21Cache", model=["5", 0], device=cache_device, dtype=cache_dtype),
        "7": _node("KSampler", model=["6", 0], positive=["4", 0], negative=["4", 1],
                   latent_image=["4", 2], seed=seed, steps=steps, cfg=1.0,
                   sampler_name="euler", scheduler="simple", denoise=1.0),
        "8": _node("VAEDecode", samples=["7", 0], vae=["3", 0]),
        "9": _node("SaveImage", images=["8", 0], filename_prefix=_relative(output_prefix, "output_prefix")),
    }


def build_ltx_text_encode_graph(
    models: Mapping[str, str], *, prompt: str, negative_prompt: str,
    conditioning_file: str,
) -> Graph:
    """Encode once, then exit the process before running video diffusion.

    Required model keys: ltx_clip (Gemma 3 12B GGUF), ltx_connector (matching
    LTX 2.3 distilled embedding connectors). No Gemma vision mmproj is needed.
    XMHSaveConditioning must preserve the COMPLETE conditioning structure,
    including tensor metadata such as attention_mask and pooled_output.
    """
    return {
        "1": _node("DualCLIPLoaderGGUF", clip_name1=_model(models, "ltx_clip"),
                   clip_name2=_model(models, "ltx_connector"), type="ltxv"),
        "2": _node("CLIPTextEncode", clip=["1", 0], text=_prompt(prompt, "prompt")),
        "3": _node("CLIPTextEncode", clip=["1", 0],
                   text=_prompt(negative_prompt, "negative_prompt", empty=True)),
        "4": _node("XMHSaveConditioning", positive=["2", 0], negative=["3", 0],
                   filename=_relative(conditioning_file, "conditioning_file")),
    }


def build_ltx_video_graph(
    models: Mapping[str, str], *, conditioning_file: str, reference_image: str,
    source_video: str, output_video: str, width: int, height: int, frames: int,
    fps: float = 24, seed: int = 0, guide_strength: float = 1.0,
    reference_strength: float = 1.0, lora_strength: float = 1.0,
    canny_low: float = 0.2, canny_high: float = 0.4,
) -> Graph:
    """Animate the source clip with both its motion and an edited first frame.

    Required model keys: ltx_unet (distilled GGUF), ltx_video_vae,
    ltx_audio_vae, ltx_union_lora (2.3 ref0.5 Union-Control). No text encoder is
    loaded in this graph. The caller prepares source_video with exactly
    ``frames`` RGB frames at width/height/fps; XMHLoadVideoFrames must preserve
    that order and count. It should fail on an empty/incorrect clip.

    Width/height are multiples of 64 because the ref0.5 guide is encoded at
    half resolution. Frame counts are 8n+1. Start with 512x320 / 49 frames,
    increasing only after measuring available VRAM and RAM on the machine.

    Audio latents are part of LTX 2.3's joint model even though the generated
    audio is discarded; the caller adds its separately authored English voice.
    Conditioning saved in the previous output root must be made available in
    this stage's input root before submission (both can be the same jobdir).
    """
    _integer(width, "width", 256, 16384)
    _integer(height, "height", 256, 16384)
    _integer(frames, "frames", 9, 1000)
    if width % 64 or height % 64:
        raise ValueError("width and height must be multiples of 64 for the ref0.5 guide")
    if (frames - 1) % 8:
        raise ValueError("frames must be 8n+1")
    _integer(seed, "seed", 0, 2**64 - 1)
    fps = _number(fps, "fps", 1, 1000)
    guide_strength = _number(guide_strength, "guide_strength", 0, 1)
    reference_strength = _number(reference_strength, "reference_strength", 0, 1)
    lora_strength = _number(lora_strength, "lora_strength", 0, 2)
    canny_low = _number(canny_low, "canny_low", 0.01, 0.99)
    canny_high = _number(canny_high, "canny_high", 0.01, 0.99)
    if canny_low >= canny_high:
        raise ValueError("canny_low must be below canny_high")
    return {
        "1": _node("XMHLoadConditioning", filename=_relative(conditioning_file, "conditioning_file")),
        "2": _node("LTXVConditioning", positive=["1", 0], negative=["1", 1], frame_rate=fps),
        "3": _node("VAELoader", vae_name=_model(models, "ltx_video_vae")),
        "4": _node("VAELoader", vae_name=_model(models, "ltx_audio_vae")),
        "5": _node("UnetLoaderGGUF", unet_name=_model(models, "ltx_unet")),
        "6": _node("LTXICLoRALoaderModelOnly", model=["5", 0],
                   lora_name=_model(models, "ltx_union_lora"), strength_model=lora_strength),
        "7": _node("EmptyLTXVLatentVideo", width=width, height=height, length=frames, batch_size=1),
        "8": _node("LoadImage", image=_relative(reference_image, "reference_image")),
        "9": _node("LTXVImgToVideoConditionOnly", vae=["3", 0], image=["8", 0],
                   latent=["7", 0], strength=reference_strength, bypass=False),
        "10": _node("XMHLoadVideoFrames", filename=_relative(source_video, "source_video")),
        # Core Canny operates on the full IMAGE batch, not just the first frame.
        "11": _node("Canny", image=["10", 0], low_threshold=canny_low, high_threshold=canny_high),
        "12": _node("LTXAddVideoICLoRAGuide", positive=["2", 0], negative=["2", 1],
                    vae=["3", 0], latent=["9", 0], image=["11", 0], frame_idx=0,
                    strength=guide_strength, latent_downscale_factor=["6", 1], crop="disabled",
                    use_tiled_encode=False, tile_size=256, tile_overlap=64),
        "13": _node("LTXVEmptyLatentAudio", audio_vae=["4", 0], frames_number=frames,
                    frame_rate=fps, batch_size=1),
        "14": _node("LTXVConcatAVLatent", video_latent=["12", 2], audio_latent=["13", 0]),
        "15": _node("CFGGuider", model=["6", 0], positive=["12", 0], negative=["12", 1], cfg=1.0),
        "16": _node("RandomNoise", noise_seed=seed),
        "17": _node("KSamplerSelect", sampler_name="euler_ancestral_cfg_pp"),
        "18": _node("ManualSigmas", sigmas=LTX_DISTILLED_SIGMAS),
        "19": _node("SamplerCustomAdvanced", noise=["16", 0], guider=["15", 0],
                    sampler=["17", 0], sigmas=["18", 0], latent_image=["14", 0]),
        "20": _node("LTXVSeparateAVLatent", av_latent=["19", 0]),
        "21": _node("LTXVCropGuides", positive=["12", 0], negative=["12", 1], latent=["20", 0]),
        # Accumulate decoded frames on CPU. Two tiles with four latent pixels
        # of overlap also work for the initial small 512x320 experiment.
        "22": _node("LTXVTiledVAEDecode", vae=["3", 0], latents=["21", 2],
                    horizontal_tiles=2, vertical_tiles=2, overlap=4, last_frame_fix=False,
                    working_device="cpu", working_dtype="float32"),
        "23": _node("XMHSaveVideoFrames", images=["22", 0],
                    filename=_relative(output_video, "output_video"), fps=fps),
    }
