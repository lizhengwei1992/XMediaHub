# Optional compute workers

XMediaHub's macOS client can browse and play media without a worker. Media analysis and experimental creation use separately configured Python processes on Linux / WSL. These integrations are under development; the repository does not provide an installer for all runtimes or model weights.

## Entry points

| Entry point | Purpose | Deployment status |
| --- | --- | --- |
| `photo_batch.py` | Explicit, bounded photo-description jobs with `check`, `start`, `status` and `stop` commands | Used by the workbench's photo-analysis flow; requires private source and model bindings |
| `full_analysis.py` | Resumable video observations, full-audio transcription and summaries | Standalone batch; `scripts/launch-library-analysis.py` deploys it into an independent tmux window |
| `picture_enrichment.py`, `face_*`, `voice_*` | Metadata, visual evidence, person candidates and voice-review pipelines | Independently configured analysis tools; identity suggestions require human confirmation |
| `creation.py` and `creation_*` | Experimental source-based creation workflows | Requires separately installed inference runtimes, models and private task configuration |
| `server.py` | Original HTTP worker with catalog, jobs, evidence and search endpoints | Legacy MVP protocol; its deployment example does not configure all current workbench integrations |

Start with the code and configuration contract for the entry point you intend to use. A configured connection does not install models or establish that a node is online. Provider configuration examples are in [`docs/config/`](../docs/config/); these describe enrichment routing, not a complete compute-node deployment.

## Runtime and data boundaries

Use Python 3.10+ and independently installed dependencies for the selected pipeline. FFmpeg / ffprobe are required by media-processing paths. Vision, speech, face and generation backends have different dependencies and hardware requirements; model weights are not included. See [THIRD_PARTY.md](../THIRD_PARTY.md) for upstream terms and integration notes.

- Verify the SSH host key and hostname before deploying. Keep credentials and machine-specific settings in ignored `.local/` files or private runtime directories.
- Mount source media read-only. Shared derived media belongs in an isolated NAS output directory; local task state belongs to the compute node.
- Mac and WSL exchange commands, IDs, text and status. Both read media independently from NAS; do not send media through the control API or SSH channel.
- Run long tasks in an owned tmux window, with an independent task namespace and logs. Do not restart another deployment's services.
- Optional external analysis Providers require separate configuration and data-flow review. A text-only chat configuration is distinct from a Provider permitted to receive images.

The full-duration analysis batch defaults to four sampled frames per 20-second window and a separate full-audio ASR pass with VAD. Completion records the requested coverage; it does not mean every frame was understood or the transcript was manually corrected. Checkpoints bind results to the source version and analysis recipe. The `--repair-summary` option on the launch script retries the summary stage while retaining completed observations.

## Legacy HTTP worker

The original HTTP worker reuses an existing local vision endpoint and a local faster-whisper model. It does not install or restart those services. The following example is specifically for `server.py`.

From the repository root, copy [`deployment.example.json`](deployment.example.json) into a private settings file and replace the placeholders with verified host, mount, model and path values:

```sh
mkdir -p .local
cp worker/deployment.example.json .local/deployment-settings.json
chmod 600 .local/deployment-settings.json
# Edit the private settings before deploying.
python3 scripts/deploy-worker.py --settings .local/deployment-settings.json
```

Deployment creates an immutable code release, independent local state, a tmux window and an SSH control tunnel. Private client configuration is written to `.local/config.json` with mode `0600`. Use `--restart-idle` only to update this worker: the script checks that all jobs are terminal and the tmux pane belongs to this worker's release before stopping it.

The service listens on loopback and authenticates requests with `Authorization: Bearer <private token>`. `/health`, `/catalog`, `/evidence`, `/jobs`, `/jobs/<id>/cancel` and `/search` exchange JSON. Catalog paths are relative to the configured source; thumbnail paths are relative to the output root. The Mac reads NAS media directly.

This legacy protocol scans the immediate source directory and analyzes at most the first 60 seconds of each selected video or audio file. Visual observations use two sampled frames per 12-second window. Its semantic search is bounded to 40 saved evidence records and 7,000 serialized characters, with searched/total counts and a truncation flag. These limits differ from the full-duration batch and current workbench catalog.

Only successfully published results matching the source version and result SHA are reused. Source versions combine size, modification time and first/last 64 KiB hashes; they are change detectors, not full-file hashes. Mount validation checks the actual opened CIFS directory and does not fall back to an unmounted local path. Cancellation waits for an in-flight model or ASR call to finish; interrupted jobs become visibly failed and can be resubmitted. Keep one worker per state and output namespace.

## Tests

From the repository root, use a dedicated Python environment with NumPy for the base test suite:

```sh
python3 -m venv .local/test-env
.local/test-env/bin/python -m pip install 'numpy>=1.26,<3'
.local/test-env/bin/python scripts/check.py --suite python
```

Install FFmpeg / ffprobe for the local video-fixture checks. The shared local/CI runner clears private integration opt-ins and skips tests that synthesize audio fixtures. Optional decoder, tensor and media-runtime tests may be skipped when their dependencies are unavailable. Unit and contract tests do not prove inference quality or real-device compatibility; report those checks separately with their observed coverage.
