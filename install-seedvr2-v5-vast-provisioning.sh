#!/usr/bin/env bash
set -Eeuo pipefail
umask 022

# Vast.ai provisioning script for a ComfyUI template.
#
# Required template environment variable:
#   PROVISIONING_SCRIPT=https://raw.githubusercontent.com/<owner>/<repo>/<ref>/install-seedvr2-v5-vast-provisioning.sh
#
# Optional template environment variable:
#   SEEDVR_MODEL=3b_fp16
#
# Supported SEEDVR_MODEL values:
#   3b_fp16 (default), 3b_fp8, 7b_fp8, 7b_fp16, 7b_sharp_fp16

log() {
    printf '[seedvr2-provisioning] %s\n' "$*"
}

die() {
    log "ERROR: $*"
    exit 1
}

on_error() {
    local exit_code=$?
    log "FAILED at line ${BASH_LINENO[0]} with exit code ${exit_code}."
    exit "${exit_code}"
}

trap on_error ERR

START_EPOCH="$(date +%s)"

# Fixed Vast.ai ComfyUI template paths and behaviour.
WORKSPACE="/workspace"
COMFY_DIR="/workspace/ComfyUI"
PYTHON="/venv/main/bin/python"
COMFY_WAIT_SECONDS=300
COMFY_USER="default"
WORKFLOW_DIR="${COMFY_DIR}/user/${COMFY_USER}/workflows"
SEEDVR_MODEL="${SEEDVR_MODEL:-3b_fp16}"

log "Provisioning started at $(date -u +%Y-%m-%dT%H:%M:%SZ)."
log "Workspace: ${WORKSPACE}"
log "ComfyUI directory: ${COMFY_DIR}"
log "Python interpreter: ${PYTHON}"
log "Requested model: ${SEEDVR_MODEL}"
log "VideoHelperSuite installation: enabled"
log "Workflow installation: enabled"
log "ComfyUI restart: enabled"

# ------------------------------------------------------------
# Wait for the template entrypoint to create ComfyUI
# ------------------------------------------------------------

log "Waiting for ComfyUI to become available..."

deadline=$((SECONDS + COMFY_WAIT_SECONDS))
until [[ -f "${COMFY_DIR}/main.py" ]]; do
    if (( SECONDS >= deadline )); then
        die "Could not find ${COMFY_DIR}/main.py after ${COMFY_WAIT_SECONDS}s."
    fi
    sleep 2
done

log "ComfyUI is available."
log "Disk space before installation:"
df -h "${WORKSPACE}" "${COMFY_DIR}" 2>/dev/null || true

# Marker and lock live in persistent workspace storage.
STATE_DIR="${WORKSPACE}/.provisioning-state"
MARKER_FILE="${STATE_DIR}/seedvr2-complete"
LOCK_FILE="${STATE_DIR}/seedvr2.lock"
mkdir -p "${STATE_DIR}"

# Prevent duplicate concurrent provisioning attempts.
exec 9>"${LOCK_FILE}"
if command -v flock >/dev/null 2>&1; then
    flock 9
fi

# ------------------------------------------------------------
# Validate the Python environment used by the template
# ------------------------------------------------------------

[[ -x "${PYTHON}" ]] \
    || die "ComfyUI Python interpreter was not found at ${PYTHON}."

"${PYTHON}" --version
"${PYTHON}" -m pip --version

# ------------------------------------------------------------
# Basic operating-system packages
# ------------------------------------------------------------

MISSING_PACKAGES=()
command -v git >/dev/null 2>&1 || MISSING_PACKAGES+=(git)
command -v curl >/dev/null 2>&1 || MISSING_PACKAGES+=(curl)
command -v ffmpeg >/dev/null 2>&1 || MISSING_PACKAGES+=(ffmpeg)

if (( ${#MISSING_PACKAGES[@]} > 0 )); then
    command -v apt-get >/dev/null 2>&1 \
        || die "Missing packages (${MISSING_PACKAGES[*]}) and apt-get is unavailable."

    log "Installing OS packages: ${MISSING_PACKAGES[*]}"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-get install -y --no-install-recommends "${MISSING_PACKAGES[@]}"
    rm -rf /var/lib/apt/lists/*
fi

# ------------------------------------------------------------
# Install SeedVR2 custom node
#
# An existing checkout is retained so reruns do not conflict with
# the local compatibility patch. Fresh instances clone the latest
# repository state.
# ------------------------------------------------------------

mkdir -p "${COMFY_DIR}/custom_nodes"

SEEDVR_NODE="${COMFY_DIR}/custom_nodes/seedvr2_videoupscaler"

if [[ -d "${SEEDVR_NODE}/.git" ]]; then
    log "SeedVR2 repository already exists; keeping installed version."
else
    log "Cloning SeedVR2 custom node..."
    rm -rf "${SEEDVR_NODE}"
    git clone --depth 1 \
        https://github.com/numz/ComfyUI-SeedVR2_VideoUpscaler.git \
        "${SEEDVR_NODE}"
fi

[[ -f "${SEEDVR_NODE}/requirements.txt" ]] \
    || die "SeedVR2 requirements.txt was not found."

# ------------------------------------------------------------
# Install dependencies without replacing CUDA torch/torchvision
# ------------------------------------------------------------

grep -Ev \
    '^[[:space:]]*(torch|torchvision)([[:space:]<>=!~]|$)' \
    "${SEEDVR_NODE}/requirements.txt" \
    > /tmp/seedvr2-requirements.txt

log "Installing SeedVR2 Python dependencies..."
PIP_DISABLE_PIP_VERSION_CHECK=1 \
"${PYTHON}" -m pip install \
    --no-input \
    --upgrade-strategy only-if-needed \
    -r /tmp/seedvr2-requirements.txt

# ------------------------------------------------------------
# Patch the Flash Attention fallback issue encountered with the
# Vast.ai ComfyUI environment. Safe to run repeatedly.
# ------------------------------------------------------------

COMPAT_FILE="${SEEDVR_NODE}/src/optimization/compatibility.py"

if [[ -f "${COMPAT_FILE}" ]]; then
    "${PYTHON}" - "${COMPAT_FILE}" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text()

old = """    except (ImportError, OSError):
        # DLL broken or not installed - create stub with proper __spec__
        stub = types.ModuleType('flash_attn')
        stub.__spec__ = importlib.machinery.ModuleSpec('flash_attn', None)
        stub.__file__ = None
        stub.__path__ = []
        stub.__loader__ = None
        # Provide attributes that diffusers/transformers import
        stub.flash_attn_func = None
        stub.flash_attn_varlen_func = None
        sys.modules['flash_attn'] = stub
"""

new = """    except ModuleNotFoundError:
        # flash_attn is not installed. Leave it absent so xformers and
        # diffusers can fall back normally.
        return
    except (ImportError, OSError):
        # An installed flash_attn package is broken. Do not register an
        # incomplete fake package.
        sys.modules.pop('flash_attn', None)
        return
"""

if new in text:
    print("[seedvr2-provisioning] Flash Attention patch already applied.")
elif old in text:
    backup = path.with_suffix(path.suffix + ".bak")
    if not backup.exists():
        backup.write_text(text)
    path.write_text(text.replace(old, new))
    print(f"[seedvr2-provisioning] Patched: {path}")
else:
    print(
        "[seedvr2-provisioning] WARNING: Known compatibility block was not found; "
        "the final import test will determine whether the node works."
    )
PY
else
    log "WARNING: SeedVR2 compatibility file was not found; continuing to import test."
fi

# ------------------------------------------------------------
# Install VideoHelperSuite
# ------------------------------------------------------------

VHS_NODE="${COMFY_DIR}/custom_nodes/ComfyUI-VideoHelperSuite"

if [[ -d "${VHS_NODE}/.git" ]]; then
    log "VideoHelperSuite already exists; keeping installed version."
else
    log "Cloning VideoHelperSuite..."
    rm -rf "${VHS_NODE}"
    git clone --depth 1 \
        https://github.com/Kosinkadink/ComfyUI-VideoHelperSuite.git \
        "${VHS_NODE}"
fi

if [[ -f "${VHS_NODE}/requirements.txt" ]]; then
    log "Installing VideoHelperSuite dependencies..."
    PIP_DISABLE_PIP_VERSION_CHECK=1 \
    "${PYTHON}" -m pip install \
        --no-input \
        --upgrade-strategy only-if-needed \
        -r "${VHS_NODE}/requirements.txt"
fi

# ------------------------------------------------------------
# Select and download SeedVR2 models
# ------------------------------------------------------------

case "${SEEDVR_MODEL}" in
    3b_fp8)
        MODEL_FILENAME="seedvr2_ema_3b_fp8_e4m3fn.safetensors"
        MODEL_URL="https://huggingface.co/numz/SeedVR2_comfyUI/resolve/main/${MODEL_FILENAME}"
        ;;

    3b_fp16)
        MODEL_FILENAME="seedvr2_ema_3b_fp16.safetensors"
        MODEL_URL="https://huggingface.co/numz/SeedVR2_comfyUI/resolve/main/${MODEL_FILENAME}"
        ;;

    7b_fp8)
        MODEL_FILENAME="seedvr2_ema_7b_fp8_e4m3fn_mixed_block35_fp16.safetensors"
        MODEL_URL="https://huggingface.co/AInVFX/SeedVR2_comfyUI/resolve/main/${MODEL_FILENAME}"
        ;;

    7b_fp16)
        MODEL_FILENAME="seedvr2_ema_7b_fp16.safetensors"
        MODEL_URL="https://huggingface.co/numz/SeedVR2_comfyUI/resolve/main/${MODEL_FILENAME}"
        ;;

    7b_sharp_fp16)
        MODEL_FILENAME="seedvr2_ema_7b_sharp_fp16.safetensors"
        MODEL_URL="https://huggingface.co/numz/SeedVR2_comfyUI/resolve/main/${MODEL_FILENAME}"
        ;;

    *)
        die "Unknown SEEDVR_MODEL=${SEEDVR_MODEL}"
        ;;
esac

MODEL_DIR="${COMFY_DIR}/models/SEEDVR2"
mkdir -p "${MODEL_DIR}"

is_valid_safetensors() {
    local file="$1"

    [[ -s "${file}" ]] || return 1

    "${PYTHON}" - "${file}" <<'PY' >/dev/null 2>&1
from safetensors import safe_open
import sys

with safe_open(sys.argv[1], framework="pt", device="cpu") as handle:
    next(iter(handle.keys()), None)
PY
}

download_file() {
    local url="$1"
    local output="$2"
    local label="${3:-$(basename "${output}")}"
    local partial="${output}.part"

    mkdir -p "$(dirname "${output}")"

    if [[ -s "${output}" ]]; then
        log "Already present: ${output}"
        return 0
    fi

    rm -f "${output}"

    log "Downloading: ${label}"

    if ! curl \
        --location \
        --fail \
        --show-error \
        --progress-bar \
        --retry 8 \
        --retry-delay 5 \
        --retry-all-errors \
        --connect-timeout 30 \
        --continue-at - \
        --output "${partial}" \
        "${url}"
    then
        log "Resumed download failed; retrying ${label} from the beginning."
        rm -f "${partial}"
        curl \
            --location \
            --fail \
            --show-error \
            --progress-bar \
            --retry 8 \
            --retry-delay 5 \
            --retry-all-errors \
            --connect-timeout 30 \
            --output "${partial}" \
            "${url}"
    fi

    [[ -s "${partial}" ]] || die "Downloaded file is empty: ${partial}"
    mv -f "${partial}" "${output}"
    log "Downloaded: ${label} ($(du -h "${output}" | awk '{print $1}'))"
}

download_model() {
    local url="$1"
    local output="$2"

    if [[ -s "${output}" ]]; then
        if is_valid_safetensors "${output}"; then
            log "Valid model already present: ${output}"
            return 0
        fi

        log "Existing model is invalid; removing it: ${output}"
        rm -f "${output}"
    fi

    download_file "${url}" "${output}" "$(basename "${output}")"

    if ! is_valid_safetensors "${output}"; then
        rm -f "${output}"
        die "Safetensors validation failed after download: ${output}"
    fi
}

VAE_FILENAME="ema_vae_fp16.safetensors"
VAE_URL="https://huggingface.co/numz/SeedVR2_comfyUI/resolve/main/${VAE_FILENAME}"

log "Selected SeedVR2 model: ${SEEDVR_MODEL} (${MODEL_FILENAME})"

download_model \
    "${VAE_URL}" \
    "${MODEL_DIR}/${VAE_FILENAME}"

download_model \
    "${MODEL_URL}" \
    "${MODEL_DIR}/${MODEL_FILENAME}"

# ------------------------------------------------------------
# Install the example workflow and match its selected model
# ------------------------------------------------------------

WORKFLOW_NAME="SeedVR2_HD_video_upscale.json"
WORKFLOW_DESTINATION="${WORKFLOW_DIR}/${WORKFLOW_NAME}"
WORKFLOW_SOURCE="${SEEDVR_NODE}/example_workflows/${WORKFLOW_NAME}"
WORKFLOW_URL="https://raw.githubusercontent.com/numz/ComfyUI-SeedVR2_VideoUpscaler/refs/heads/main/example_workflows/${WORKFLOW_NAME}"
WORKFLOW_TEMP="${STATE_DIR}/${WORKFLOW_NAME}.source"

mkdir -p "${WORKFLOW_DIR}"

if [[ -f "${WORKFLOW_SOURCE}" ]]; then
    log "Using workflow bundled with the installed SeedVR2 node."
    cp -f "${WORKFLOW_SOURCE}" "${WORKFLOW_TEMP}"
else
    log "Bundled workflow not found; downloading it from the SeedVR2 repository."
    rm -f "${WORKFLOW_TEMP}"
    download_file "${WORKFLOW_URL}" "${WORKFLOW_TEMP}" "${WORKFLOW_NAME}"
fi

"${PYTHON}" - \
    "${WORKFLOW_TEMP}" \
    "${WORKFLOW_DESTINATION}" \
    "${MODEL_FILENAME}" \
    "${VAE_FILENAME}" <<'PY'
import json
from pathlib import Path
import sys

source = Path(sys.argv[1])
destination = Path(sys.argv[2])
model_filename = sys.argv[3]
vae_filename = sys.argv[4]

data = json.loads(source.read_text(encoding="utf-8"))

model_nodes = 0
vae_nodes = 0

for node in data.get("nodes", []):
    node_type = node.get("type")
    widgets = node.get("widgets_values")

    if not isinstance(widgets, list) or not widgets:
        continue

    if node_type == "SeedVR2LoadDiTModel":
        widgets[0] = model_filename
        model_nodes += 1
    elif node_type == "SeedVR2LoadVAEModel":
        widgets[0] = vae_filename
        vae_nodes += 1

if model_nodes == 0:
    raise SystemExit("SeedVR2LoadDiTModel was not found in the workflow.")
if vae_nodes == 0:
    raise SystemExit("SeedVR2LoadVAEModel was not found in the workflow.")

destination.parent.mkdir(parents=True, exist_ok=True)
destination.write_text(
    json.dumps(data, indent=2, ensure_ascii=False) + "\n",
    encoding="utf-8",
)

print(
    f"[seedvr2-provisioning] Installed workflow: {destination} "
    f"(model={model_filename}, vae={vae_filename})"
)
PY

# ------------------------------------------------------------
# Validate all installed Safetensors containers without loading
# tensors into VRAM
# ------------------------------------------------------------

log "Validating installed Safetensors files..."

"${PYTHON}" - \
    "${MODEL_DIR}/${VAE_FILENAME}" \
    "${MODEL_DIR}/${MODEL_FILENAME}" <<'PY'
from pathlib import Path
from safetensors import safe_open
import sys

for value in sys.argv[1:]:
    path = Path(value)
    with safe_open(path, framework="pt", device="cpu") as handle:
        tensor_count = len(list(handle.keys()))
    print(f"[seedvr2-provisioning] Valid model: {path.name} ({tensor_count} tensors)")
PY

# ------------------------------------------------------------
# Verify the actual custom-node import
# ------------------------------------------------------------

cd "${COMFY_DIR}"

log "Testing SeedVR2 custom-node import..."

"${PYTHON}" - <<'PY'
import sys
import torch
import torchvision

sys.path.insert(0, ".")

print(f"[seedvr2-provisioning] Python: {sys.version.split()[0]}")
print(f"[seedvr2-provisioning] PyTorch: {torch.__version__}")
print(f"[seedvr2-provisioning] Torchvision: {torchvision.__version__}")
print(f"[seedvr2-provisioning] CUDA available: {torch.cuda.is_available()}")

if torch.cuda.is_available():
    print(f"[seedvr2-provisioning] CUDA runtime: {torch.version.cuda}")
    print(f"[seedvr2-provisioning] GPU: {torch.cuda.get_device_name(0)}")

try:
    import xformers.ops
    print("[seedvr2-provisioning] xformers.ops import: OK")
except Exception as exc:
    print(f"[seedvr2-provisioning] xformers.ops unavailable: {exc}")

import custom_nodes.seedvr2_videoupscaler
print("[seedvr2-provisioning] SeedVR2 custom-node import: OK")
PY

# ------------------------------------------------------------
# Restart the Supervisor-managed ComfyUI process so it discovers
# the newly installed nodes and dependencies.
# ------------------------------------------------------------

restart_comfyui() {
    if ! command -v supervisorctl >/dev/null 2>&1; then
        log "WARNING: supervisorctl is unavailable; restart ComfyUI manually."
        return 0
    fi

    local -a services=()
    local service

    if supervisorctl status comfyui >/dev/null 2>&1; then
        services=(comfyui)
    else
        mapfile -t services < <(
            supervisorctl status 2>/dev/null \
                | awk 'tolower($1) ~ /comfyui/ {print $1}'
        )
    fi

    if (( ${#services[@]} == 0 )); then
        log "WARNING: No Supervisor service containing 'comfyui' was found."
        log "Available Supervisor services:"
        supervisorctl status 2>&1 | sed 's/^/[seedvr2-provisioning]   /' || true
        log "Restart ComfyUI manually if the new nodes are not visible."
        return 0
    fi

    for service in "${services[@]}"; do
        log "Restarting Supervisor service: ${service}"
        supervisorctl restart "${service}"
    done

    for service in "${services[@]}"; do
        local ready=0
        local attempt

        for attempt in {1..30}; do
            if supervisorctl status "${service}" 2>/dev/null | grep -q 'RUNNING'; then
                ready=1
                break
            fi
            sleep 2
        done

        if [[ "${ready}" != "1" ]]; then
            die "Supervisor service did not return to RUNNING state: ${service}"
        fi

        log "Supervisor service is running: ${service}"
    done
}

restart_comfyui

# Write the completion marker only after every required step succeeds.
{
    printf 'completed_at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf 'comfy_dir=%s\n' "${COMFY_DIR}"
    printf 'python=%s\n' "${PYTHON}"
    printf 'seedvr_model=%s\n' "${SEEDVR_MODEL}"
    printf 'model_file=%s\n' "${MODEL_FILENAME}"
    printf 'vae_file=%s\n' "${VAE_FILENAME}"
    printf 'workflow=%s\n' "${WORKFLOW_DESTINATION}"
    printf 'seedvr_commit=%s\n' "$(git -C "${SEEDVR_NODE}" rev-parse HEAD 2>/dev/null || true)"
} > "${MARKER_FILE}"

log "Installed model files:"
find "${MODEL_DIR}" -maxdepth 1 -type f -exec du -h {} +

log "Installed workflow: ${WORKFLOW_DESTINATION}"

log "Completion marker: ${MARKER_FILE}"
log "Disk space after installation:"
df -h "${WORKSPACE}" "${COMFY_DIR}" 2>/dev/null || true

END_EPOCH="$(date +%s)"
DURATION_SECONDS=$((END_EPOCH - START_EPOCH))
log "Provisioning completed successfully in ${DURATION_SECONDS}s."
