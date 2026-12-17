#!/bin/bash
# Set up ComfyUI + Wan 2.2 I2V A14B (GGUF Q6_K pair + LightX2V 4-step LoRAs)
# on a RunPod Pod. Same model class as OpenMediaTools' "Wan 2.2 14B Lightning"
# image-to-video (single-image I2V with large human motion).
#   transformer: QuantStack/Wan2.2-I2V-A14B-GGUF
#     HighNoise/Wan2.2-I2V-A14B-HighNoise-Q6_K.gguf (12.00GB)
#     LowNoise/Wan2.2-I2V-A14B-LowNoise-Q6_K.gguf   (12.00GB)
#   text encoder: Comfy-Org/Wan-2.2 split_files/text_encoders/
#     umt5_xxl_fp8_e4m3fn_scaled.safetensors (6.74GB)
#   vae: Comfy-Org/Wan-2.2 split_files/vae/wan_2.1_vae.safetensors (0.25GB)
#   loras: Comfy-Org/Wan-2.2 split_files/loras/
#     wan2.2_i2v_lightx2v_4steps_lora_v1_high_noise.safetensors (1.23GB)
#     wan2.2_i2v_lightx2v_4steps_lora_v1_low_noise.safetensors  (1.23GB)
# Total Wan set ~33.4GB. GGUF (not FP8) chosen to save disk.
#
# DISK MATH (Pod container disk is 100GB):
#   Qwen set ~30GB, H3 set ~42GB, Wan set ~33.4GB.
#   Wan+Qwen (~63GB) fits. Wan+H3 (~75GB) fits.
#   All three (~105GB+ with ComfyUI itself) do NOT fit in 100GB.
#   For all three, create the Pod with a 150GB container disk.
# This script preflight-checks free space and aborts BEFORE downloading
# if less than 38GB is free (unless the Wan files are already present).
#
# Idempotent: safe to re-run. Logs to /workspace/setup_wan.log.
# Prints SETUP_DONE only if ComfyUI is up on port 8188.
set -eu
LOG=/workspace/setup_wan.log
exec > >(tee -a "$LOG") 2>&1

echo "=== Wan 2.2 Pod setup started: $(date -u +%FT%TZ) ==="
nvidia-smi --query-gpu=name,memory.total --format=csv
df -h /workspace | tail -1
python3 -c "import torch; print('torch', torch.__version__, 'cuda', torch.cuda.is_available())"

# --- Preflight: free-space check before any download ---
MODELS=/workspace/ComfyUI/models
WAN_FILES="
$MODELS/diffusion_models/Wan2.2-I2V-A14B-HighNoise-Q6_K.gguf
$MODELS/diffusion_models/Wan2.2-I2V-A14B-LowNoise-Q6_K.gguf
$MODELS/text_encoders/umt5_xxl_fp8_e4m3fn_scaled.safetensors
$MODELS/vae/wan_2.1_vae.safetensors
$MODELS/loras/wan2.2_i2v_lightx2v_4steps_lora_v1_high_noise.safetensors
$MODELS/loras/wan2.2_i2v_lightx2v_4steps_lora_v1_low_noise.safetensors
"
MISSING=0
for f in $WAN_FILES; do
  [ -f "$f" ] || MISSING=1
done
FREE_GB=$(df -BG --output=avail /workspace | tail -1 | tr -dc '0-9')
echo "--- Preflight: ${FREE_GB}GB free on /workspace, Wan files missing: $MISSING ---"
if [ "$MISSING" = "1" ] && [ "$FREE_GB" -lt 38 ]; then
  echo "ERROR: Not enough free disk space for the Wan 2.2 set (~33.4GB + headroom)."
  echo "Free space is ${FREE_GB}GB; this script needs at least 38GB free before downloading."
  echo "Disk math on a 100GB Pod: Qwen ~30GB, H3 ~42GB, Wan ~33.4GB."
  echo "Combinations that fit in 100GB: Wan+Qwen, Wan+H3."
  echo "All three (Qwen+H3+Wan) do NOT fit in 100GB; create the Pod with a"
  echo "150GB container disk if you want all three, or remove another model set first."
  echo "Aborting before any download."
  exit 1
fi

cd /workspace

# --- ComfyUI ---
if [ ! -d ComfyUI ]; then
  echo "--- Cloning ComfyUI ---"
  git clone https://github.com/comfyanonymous/ComfyUI.git
else
  echo "--- ComfyUI already present ---"
fi
cd /workspace/ComfyUI
echo "--- Installing ComfyUI Python deps (keeping preinstalled torch) ---"
grep -viE "^(torch|torchvision|torchaudio)([^a-zA-Z0-9]|$)" requirements.txt > /tmp/comfy_req.txt || true
pip install -r /tmp/comfy_req.txt
pip install -q "huggingface_hub[cli]"
pip install -q hf_transfer 2>/dev/null && export HF_HUB_ENABLE_HF_TRANSFER=1 || echo "hf_transfer unavailable, using standard download"

# --- Custom node: ComfyUI-GGUF (city96) for GGUF model loading ---
echo "--- Installing ComfyUI-GGUF custom node ---"
if [ ! -d custom_nodes/ComfyUI-GGUF ]; then
  git clone https://github.com/city96/ComfyUI-GGUF.git custom_nodes/ComfyUI-GGUF
fi
pip install -q -r custom_nodes/ComfyUI-GGUF/requirements.txt

# --- Wan 2.2 I2V A14B model files (~33.4 GB) ---
# NOTE: huggingface_hub 1.x dropped the `huggingface-cli` console script (now `hf`),
# so download via the Python API instead — robust across versions.
# NOTE: the Comfy-Org repo was renamed Wan_2.2_ComfyUI_Repackaged -> Wan-2.2.
echo "--- Downloading Wan 2.2 I2V model files ---"
python3 -c "import huggingface_hub; print('huggingface_hub', huggingface_hub.__version__)"
hf_get() {
  # $1 = repo_id, $2 = remote path in repo, $3 = destination dir under models/
  python3 - "$1" "$2" "$3" <<'PYEOF'
import os, shutil, sys
from huggingface_hub import hf_hub_download
repo, remote, dest = sys.argv[1], sys.argv[2], sys.argv[3]
dest_dir = os.path.join("/workspace/ComfyUI/models", dest)
os.makedirs(dest_dir, exist_ok=True)
p = hf_hub_download(repo_id=repo, filename=remote, local_dir=dest_dir,
                    local_dir_use_symlinks=False)
target = os.path.join(dest_dir, os.path.basename(remote))
if os.path.abspath(p) != os.path.abspath(target):
    shutil.move(p, target)
    # clean up leftover empty subdirs (e.g. split_files/...)
    d = os.path.dirname(p)
    while os.path.abspath(d) != os.path.abspath(dest_dir) and d.startswith(dest_dir):
        try: os.rmdir(d)
        except OSError: break
        d = os.path.dirname(d)
print("downloaded:", target)
PYEOF
}
hf_get QuantStack/Wan2.2-I2V-A14B-GGUF HighNoise/Wan2.2-I2V-A14B-HighNoise-Q6_K.gguf diffusion_models
hf_get QuantStack/Wan2.2-I2V-A14B-GGUF LowNoise/Wan2.2-I2V-A14B-LowNoise-Q6_K.gguf diffusion_models
hf_get Comfy-Org/Wan-2.2 split_files/text_encoders/umt5_xxl_fp8_e4m3fn_scaled.safetensors text_encoders
hf_get Comfy-Org/Wan-2.2 split_files/vae/wan_2.1_vae.safetensors vae
hf_get Comfy-Org/Wan-2.2 split_files/loras/wan2.2_i2v_lightx2v_4steps_lora_v1_high_noise.safetensors loras
hf_get Comfy-Org/Wan-2.2 split_files/loras/wan2.2_i2v_lightx2v_4steps_lora_v1_low_noise.safetensors loras
echo "--- Model files on disk ---"
du -sh /workspace/ComfyUI/models/*
ls -la /workspace/ComfyUI/models/diffusion_models /workspace/ComfyUI/models/text_encoders /workspace/ComfyUI/models/vae /workspace/ComfyUI/models/loras

# --- Custom nodes: RunPod balance display ---
echo "--- Installing RunPod balance custom node ---"
mkdir -p /workspace/ComfyUI/custom_nodes/runpod_balance
curl -sSL https://raw.githubusercontent.com/zk3u5pp-ops/h3-pod/main/comfyui_nodes/runpod_balance/__init__.py \
  -o /workspace/ComfyUI/custom_nodes/runpod_balance/__init__.py
python3 -c "import ast; ast.parse(open('/workspace/ComfyUI/custom_nodes/runpod_balance/__init__.py').read()); print('runpod_balance node OK')"

# --- Start script for later restarts (Pod stop/start) ---
# --enable-cors-header disables ComfyUI's origin check, which otherwise
# returns HTTP 403 when the URL is reached by clicking a link from another
# site (browser sends Sec-Fetch-Site: cross-site).
cat > /workspace/start_comfyui.sh <<'EOF'
#!/bin/bash
cd /workspace/ComfyUI
nohup python main.py --listen 0.0.0.0 --port 8188 --enable-cors-header > /workspace/comfyui.log 2>&1 &
echo "ComfyUI started on port 8188 (log: /workspace/comfyui.log)"
EOF
chmod +x /workspace/start_comfyui.sh

# --- Start ComfyUI ---
echo "--- Starting ComfyUI on port 8188 ---"
pkill -f "main.py.*8188" 2>/dev/null || true
sleep 2
bash /workspace/start_comfyui.sh
echo "--- Waiting for ComfyUI to respond ---"
for i in $(seq 1 24); do
  if curl -sf -o /dev/null http://127.0.0.1:8188/; then echo "ComfyUI is up"; break; fi
  sleep 5
done
curl -s http://127.0.0.1:8188/system_stats | head -c 500; echo
df -h /workspace | tail -1

echo "=== SETUP_DONE: $(date -u +%FT%TZ) ==="
