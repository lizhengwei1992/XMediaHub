"""Process-separated Wan2.2 Fun InP graphs for independently authored shots.

The non-accelerated Comfy-Org template is the sampling baseline: Euler/simple,
20 total steps, CFG 3.5, SD3 flow shift 8, expert switch at step 10. No Animate,
motion-driving video, acceleration LoRA, or speech synchronization is implied.
Source: Comfy-Org/workflow_templates/templates/video_wan2_2_14B_fun_inpaint.json.

Run text encoding, high-noise sampling, low-noise sampling, and VAE decoding in
FOUR separate processes. Native SaveLatent appends a counter and '.latent'; use
the history's outputs[node]['latents'] filename as the next stage's input.
The same job directory must be Comfy's input and output root. Only use freshly
produced, trusted latent files from this job; caller verifies their provenance.

Node contracts checked against deployed ComfyUI revision
07ba321a68cefffcdbfd7874bd2b18d41990c515 and ComfyUI-GGUF. Graph checks are not a
GPU compatibility or quality benchmark. The worker must retain the same
conditioning, images, geometry and sampling options across both expert stages.
"""

from collections.abc import Mapping
from pathlib import PurePosixPath

from creation_comfy_graphs import Graph, _integer, _model, _node, _number, _prompt, _relative


def _artifact(value: str, name: str, suffix: str | None = None) -> str:
    value = _relative(value, name)
    if PurePosixPath(value).name != value or "[" in value or "]" in value:
        raise ValueError(f"{name} must be a plain filename in the job directory")
    if suffix and not value.endswith(suffix):
        raise ValueError(f"{name} must end in {suffix}")
    return value


def build_wan_text_encode_graph(
    models: Mapping[str, str], *, prompt: str, negative_prompt: str,
    conditioning_file: str,
) -> Graph:
    """Encode using wan_clip (UMT5); persist complete conditioning metadata."""
    return {
        "1": _node("CLIPLoader", clip_name=_model(models, "wan_clip"),
                   type="wan", device="default"),
        "2": _node("CLIPTextEncode", clip=["1", 0], text=_prompt(prompt, "prompt")),
        "3": _node("CLIPTextEncode", clip=["1", 0],
                   text=_prompt(negative_prompt, "negative_prompt", empty=True)),
        "4": _node("XMHSaveConditioning", positive=["2", 0], negative=["3", 0],
                   filename=_artifact(conditioning_file, "conditioning_file", ".safetensors")),
    }


def _shot_graph(
    models: Mapping[str, str], *, expert: str, conditioning_file: str,
    reference_image: str, end_image: str | None, width: int, height: int,
    frames: int, seed: int, steps: int, split_step: int, cfg: float, shift: float,
    latent_prefix: str, input_latent: str | None,
) -> Graph:
    _integer(width, "width", 256, 1536)
    _integer(height, "height", 256, 1536)
    _integer(frames, "frames", 5, 257)
    if width % 16 or height % 16:
        raise ValueError("Wan width and height must be multiples of 16")
    if (frames - 1) % 4:
        raise ValueError("Wan frames must be 4n+1")
    # The local video saver enforces this bound; fail before expensive sampling.
    if width * height * frames > 64_000_000:
        raise ValueError("Shot exceeds the bounded video artifact pixel budget")
    _integer(seed, "seed", 0, 2**64 - 1)
    _integer(steps, "steps", 2, 1000)
    _integer(split_step, "split_step", 1, steps - 1)
    cfg = _number(cfg, "cfg", 0, 20)
    shift = _number(shift, "shift", 0.01, 100)
    if expert not in ("high", "low"):
        raise ValueError("Invalid Wan expert")
    high = expert == "high"
    if high and input_latent is not None or not high and input_latent is None:
        raise ValueError("Only the low-noise stage accepts and requires a high-noise latent")
    model_key = "wan_high_unet" if high else "wan_low_unet"
    model_name = _model(models, model_key)
    if model_name.endswith(".gguf"):
        loader = _node("UnetLoaderGGUF", unet_name=model_name)
    elif model_name.endswith(".safetensors"):
        loader = _node("UNETLoader", unet_name=model_name, weight_dtype="default")
    else:
        raise ValueError("Wan diffusion model must be GGUF or safetensors")
    graph = {
        "1": _node("XMHLoadConditioning", filename=_artifact(
            conditioning_file, "conditioning_file", ".safetensors")),
        "2": _node("VAELoader", vae_name=_model(models, "wan_vae")),
        "3": _node("LoadImage", image=_artifact(reference_image, "reference_image")),
    }
    inputs = dict(positive=["1", 0], negative=["1", 1], vae=["2", 0],
                  width=width, height=height, length=frames, batch_size=1,
                  start_image=["3", 0])
    if end_image is not None:
        graph["4"] = _node("LoadImage", image=_artifact(end_image, "end_image"))
        inputs["end_image"] = ["4", 0]
    graph["5"] = _node("WanFunInpaintToVideo", **inputs)
    graph["6"] = loader
    graph["7"] = _node("ModelSamplingSD3", model=["6", 0], shift=shift)
    latent = ["5", 2]
    if not high:
        graph["8"] = _node("LoadLatent", latent=_artifact(input_latent, "input_latent", ".latent"))
        latent = ["8", 0]
    graph["9"] = _node(
        "KSamplerAdvanced", model=["7", 0], positive=["5", 0], negative=["5", 1],
        latent_image=latent, add_noise="enable" if high else "disable",
        noise_seed=seed, steps=steps, cfg=cfg, sampler_name="euler", scheduler="simple",
        start_at_step=0 if high else split_step,
        end_at_step=split_step if high else steps,
        return_with_leftover_noise="enable" if high else "disable",
    )
    graph["10"] = _node("SaveLatent", samples=["9", 0],
                        filename_prefix=_artifact(latent_prefix, "latent_prefix"))
    return graph


def build_wan_high_noise_graph(
    models: Mapping[str, str], *, conditioning_file: str, reference_image: str,
    latent_prefix: str, width: int, height: int, frames: int,
    end_image: str | None = None, seed: int = 0, steps: int = 20,
    split_step: int = 10, cfg: float = 3.5, shift: float = 8.0,
) -> Graph:
    """Sample the high expert; save its still-noisy latent without decoding."""
    return _shot_graph(
        models, expert="high", conditioning_file=conditioning_file,
        reference_image=reference_image, end_image=end_image, width=width, height=height,
        frames=frames, seed=seed, steps=steps, split_step=split_step, cfg=cfg, shift=shift,
        latent_prefix=latent_prefix, input_latent=None,
    )


def build_wan_low_noise_graph(
    models: Mapping[str, str], *, conditioning_file: str, reference_image: str,
    input_latent: str, latent_prefix: str, width: int, height: int, frames: int,
    end_image: str | None = None, seed: int = 0, steps: int = 20,
    split_step: int = 10, cfg: float = 3.5, shift: float = 8.0,
) -> Graph:
    """Continue the matching high-noise latent; add no second random noise."""
    return _shot_graph(
        models, expert="low", conditioning_file=conditioning_file,
        reference_image=reference_image, end_image=end_image, width=width, height=height,
        frames=frames, seed=seed, steps=steps, split_step=split_step, cfg=cfg, shift=shift,
        latent_prefix=latent_prefix, input_latent=input_latent,
    )


def build_wan_decode_graph(
    models: Mapping[str, str], *, input_latent: str, output_video: str,
    fps: float = 16, tile_size: int = 256, overlap: int = 64,
    temporal_size: int = 32, temporal_overlap: int = 8,
) -> Graph:
    """Decode in a fresh VAE-only process and save the actual native frame rate."""
    fps = _number(fps, "fps", 1, 60)
    _integer(tile_size, "tile_size", 64, 4096)
    _integer(overlap, "overlap", 0, 1024)
    _integer(temporal_size, "temporal_size", 8, 4096)
    _integer(temporal_overlap, "temporal_overlap", 4, 1024)
    if tile_size % 32 or overlap % 32 or overlap * 4 > tile_size:
        raise ValueError("Invalid spatial VAE tile geometry")
    if temporal_size % 4 or temporal_overlap % 4 or temporal_overlap * 2 > temporal_size:
        raise ValueError("Invalid temporal VAE tile geometry")
    return {
        "1": _node("LoadLatent", latent=_artifact(input_latent, "input_latent", ".latent")),
        "2": _node("VAELoader", vae_name=_model(models, "wan_vae")),
        "3": _node("VAEDecodeTiled", samples=["1", 0], vae=["2", 0],
                   tile_size=tile_size, overlap=overlap, temporal_size=temporal_size,
                   temporal_overlap=temporal_overlap),
        "4": _node("XMHSaveVideoFrames", images=["3", 0],
                   filename=_artifact(output_video, "output_video", ".mp4"), fps=fps),
    }
