# Vast.ai SeedVR2 provisioning

Provision a Vast.ai ComfyUI instance with the SeedVR2 video upscaler,
VideoHelperSuite, a selected SeedVR2 model, and an example upscaling workflow.

## Vast.ai template setup

Set `PROVISIONING_SCRIPT` to the raw URL for
`install-seedvr2-v5-vast-provisioning.sh`. Use a full Git commit SHA rather
than a branch name so every new instance receives the reviewed version of the
provisioning script:

```text
https://raw.githubusercontent.com/OWNER/vast-provisioning/FULL_COMMIT_SHA/install-seedvr2-v5-vast-provisioning.sh
```

The script defaults to the 3B FP16 model. Override it with the optional Vast.ai
template environment variable `SEEDVR_MODEL`:

| Value | Model |
| --- | --- |
| `3b_fp16` | SeedVR2 3B FP16 (default) |
| `3b_fp8` | SeedVR2 3B FP8 |
| `7b_fp8` | SeedVR2 7B FP8 |
| `7b_fp16` | SeedVR2 7B FP16 |
| `7b_sharp_fp16` | SeedVR2 7B Sharp FP16 |

## What the script does

- Waits for the Vast.ai ComfyUI template to initialize.
- Installs missing `git`, `curl`, and `ffmpeg` packages.
- Installs the SeedVR2 custom node without replacing the template's CUDA
  PyTorch packages.
- Applies the known Flash Attention fallback compatibility fix.
- Installs VideoHelperSuite.
- Downloads and validates the selected SeedVR2 model and VAE.
- Installs an example workflow configured for the selected model.
- Tests the custom-node import and restarts the Supervisor-managed ComfyUI
  service when available.
- Writes a completion marker beneath `/workspace/.provisioning-state`.

## Reproducibility

Pinning the raw URL to a full commit SHA fixes the version of this repository's
script. The script currently clones the latest default branch of the upstream
SeedVR2 and VideoHelperSuite repositories and installs their current dependency
sets, so those upstream components are not yet fully pinned.

## Security and repository policy

This repository is intended to be public and must remain secret-free. Never
commit API keys, access tokens, private download URLs, `.env` files, model
weights, generated videos, or other large binaries. Supply credentials through
Vast.ai template secrets or environment variables instead.

The model weights are downloaded directly from Hugging Face during
provisioning and are deliberately excluded from Git.
