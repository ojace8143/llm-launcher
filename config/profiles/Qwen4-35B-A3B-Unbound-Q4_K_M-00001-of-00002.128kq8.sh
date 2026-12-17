# Optional max variant: 128K with q8_0 KV. 80K (f16 KV) is the default; 96K already shows a generation penalty.
# Named variant: 96K with q8_0 KV. The f16 KV 96K variant (96k.sh) runs out of VRAM at compute-buffer allocation.
# Named variant (llm models config / serve <model>@96k). Same settings as the default 72K profile except CONTEXT_SIZE.
# Qwen4-35B-A3B-Unbound v1.4, Q4_K_M (nokeepai, two-part GGUF, 37.31 GB total).
# Architecture qwen4exp: 41 blocks, 256 experts with 8 active, hybrid recurrent
# and full attention (full attention every 4th block), so the KV cache is small.
# The second part of the pair holds the per-layer embedding table; it is read on
# demand (mmap, lazy-mode auto), not copied into RAM. Do not add a resident copy:
# that is about 13 GB on top of the expert weights and does not fit 30 GB RAM.
#
# Needs the llama.cpp b12977 build (qwen4 pre-tokenizer). The main build at
# llama.cpp/ (08dc1cea9) predates it and fails with "unknown pre-tokenizer type".
#
# Settings follow the community Q4_K_M launch on an 8 GB RTX 4060 Laptop
# (--n-cpu-moe 40, --moe-cache-mib 2304). Start with 72K and tune by measurement.
#
# Served on its own port so it can run next to Bonsai (9931).
CONTEXT_SIZE="131072"
NGL="99"
DEVICE="CUDA0"
PARALLEL=1
FLASH_ATTN="on"
THREADS=8
THREADS_BATCH=16
SERVER_PORT=9932
LLAMA_HOME="$HOME/src/llama.cpp-b12977"
LLAMA_BIN="$LLAMA_HOME/build/bin/llama-cli"
LLAMA_SERVER_BIN="$LLAMA_HOME/build/bin/llama-server"
EXTRA_ARGS=(
    -ctk q8_0 -ctv q8_0 -b 1024 -ub 1024
    --n-cpu-moe 40 --moe-cache-mib 2304 --moe-cache-cpu-share 0.95
    --jinja --fit off
)
