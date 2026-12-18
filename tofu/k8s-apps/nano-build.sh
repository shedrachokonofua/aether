#!/bin/bash
set -euo pipefail
src=80ca635e13fe0baadbb82861e5937b0400ce7ba2
rev=ebe02149e9b716be26b00563031bbeed35c69ba2
out=/models/nano-ebe02149-80ca635e
if test -f "$out/ready"; then exit 0; fi
mkdir -p "$out"/{source,weights}
cd "$out"
export DEBIAN_FRONTEND=noninteractive OMP_NUM_THREADS=4
apt-get update -qq
apt-get install -y --no-install-recommends build-essential curl ca-certificates python3-venv libssl-dev
python3 -m venv /tmp/env
source /tmp/env/bin/activate
pip install -q 'cmake>=3.31,<4' ninja
curl --retry 4 -fsSL "https://codeload.github.com/ggml-org/llama.cpp/tar.gz/$src" | tar xz -C source --strip-components=1
cmake -S source -B /tmp/build -G Ninja -DCMAKE_BUILD_TYPE=Release     -DGGML_CUDA=ON -DCMAKE_CUDA_ARCHITECTURES=120 -DGGML_NATIVE=OFF     -DBUILD_SHARED_LIBS=OFF -DLLAMA_BUILD_TESTS=OFF -DLLAMA_BUILD_EXAMPLES=OFF
cmake --build /tmp/build --target llama-server -j4 > /tmp/build.log 2>&1 &
build=$!
pip install -q torch==2.11.0 --index-url https://download.pytorch.org/whl/cpu
pip install -q -r source/requirements/requirements-convert_legacy_llama.txt 'mistral-common[image]' safetensors
python - "$rev" <<'PY'
from huggingface_hub import snapshot_download
import sys
snapshot_download("OpenUncensored/NemoChonk-Nano-95B-A7B-Uncensored", revision=sys.argv[1],
    local_dir="weights", allow_patterns=["consolidated-*safetensors","consolidated.safetensors.index.json","params.json","tekken.json","LICENSE.md"],max_workers=2)
PY
(cd weights && sha256sum -c - <<'SUMS'
df3e4b7e4724cbec304c80f1eb415aefaccd724eec3b9709407d7e73e9140d1c  consolidated-00001-of-00004.safetensors
ff4c7957e1b4a43ff01790ce25d56e5c56ab6ed15d376b91c8d41ce459bd49a4  consolidated-00002-of-00004.safetensors
17e21cae720a2a5a84490fd04e1782a42eb53f4db466ac99d2edd6fd38afdc1a  consolidated-00003-of-00004.safetensors
259048d286b6ba23b26c9664336be73976a7d9f296ac975420152c9a26b5bf54  consolidated-00004-of-00004.safetensors
SUMS
)
wait "$build" || { tail -60 /tmp/build.log; exit 1; }
install -m755 /tmp/build/bin/llama-server llama-server
python source/convert_hf_to_gguf.py weights --mistral-format --outtype q8_0 --outfile nano.partial.gguf
mv nano.partial.gguf nano.gguf
ls -lh nano.gguf
touch ready
