# Ternary Bonsai 2 9B PQ2_0, all-GPU 128K profile.
#
# Hybrid-attention model (arch qwen35) on the same family as Bonsai 2.5 27B:
# 32 blocks, full_attention_interval=4 (8 full attention blocks: 3, 7, 11, 15,
# 19, 23, 27, 31), 4 KV heads, key/value length 256, 262144 native context.
# Every other block is gated-delta-net linear attention with O(1) per-token
# cost. The GGUF is 1.36 GiB at 2.0 bpw (PQ2_0, group 128).
#
# The whole model fits on the 4060, so this profile is -ngl 99 with no -ot and
# no CPU-resident blocks. Only 8 blocks carry KV, so the cache is 17 KiB/token
# at q8_0, and this profile uses half the native 262144 window to trade depth
# for speed. Use the 256k profile when you actually need the window.
#
# PTQ1_0/PQ2_0 need the PrismML llama.cpp fork, same build the 27B profile uses:
# /home/ojace8143/src/llama.cpp-prism (tag prism-b12128-d7b2896, CUDA 13.2.2,
# sm_89). Rebuild it with:
#   cmake -S <src> -B <src>/build -DGGML_CUDA=ON -DCMAKE_CUDA_ARCHITECTURES=89
#   cmake --build <src>/build --target llama-server llama-cli -j 6
#
# ---------------------------------------------------------------------------
# Measured on the 4060 (CUDA0, -b 2048 -ub 512, fully offloaded)
# ---------------------------------------------------------------------------
#   131072 ctx, q8_0 KV, 119,629-token prompt: 39.92 t/s decode,
#        1264 t/s prefill, peak 4809 MiB of 7796 MiB allocatable
#   262144 ctx, q8_0 KV, 250,183-token prompt: 24.07 t/s decode,
#        834 t/s prefill, peak 7018 MiB (~780 free) -- see the 256k profile
#   262144 ctx, q4_0 KV, 250,183-token prompt: 21.99 t/s decode,
#        805 t/s prefill, peak 4970 MiB
#
# q8_0 KV is both the higher quality and the faster choice here: the q4_0
# attention path spends more time dequantizing the cache than it saves on
# bandwidth. With ~780 MiB of VRAM to spare there is no reason to quantize the
# cache on this model, so KV stays at q8_0 and the full 256k window is usable.
#
# b/ub: 2048/512 is the largest batch that still fits. Prefill settles around
# 1100 t/s mid-prompt and the GPU stays at 100% utilization.
#
# There is no MTP draft head in this GGUF (no nextn tensors, filename has no
# -mtp suffix), so speculative decoding stays off. If you want a free speedup
# for repetitive text, try `--spec-type ngram-simple` on the command line; it
# costs no VRAM but does nothing for novel prose.
#
# Sampling follows the GGUF metadata and model card:
#   temperature 1.0, top-p 0.95, top-k 20
# top-k is pinned because llama.cpp defaults to 40. The GGUF declares no min_p,
# so the llama.cpp default (0.05) is left in place instead of pinning 0 the way
# the 27B model card asks for.
#
# -lm is left at the default (mmap). With every block on the GPU there are no
# page faults during compute, so there is nothing to gain from -lm none, and
# mmap keeps startup fast and host RAM low.
CONTEXT_SIZE="131072"
DEVICE="CUDA0"
NGL="99"
PARALLEL=1
FLASH_ATTN="on"
TEMP="1.0"
TOP_P="0.95"

LLAMA_HOME="/home/ojace8143/src/llama.cpp-prism"
LLAMA_BIN="$LLAMA_HOME/build/bin/llama-cli"
LLAMA_SERVER_BIN="$LLAMA_HOME/build/bin/llama-server"

EXTRA_ARGS="-ctk q8_0 -ctv q8_0 -b 2048 -ub 512 --top-k 20"
