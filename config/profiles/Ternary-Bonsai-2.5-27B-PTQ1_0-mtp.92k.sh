# Ternary Bonsai 2.5 27B PTQ1_0 + MTP, GPU-heavy 92K profile.
#
# Dense hybrid-attention model built on Qwen3.8-27B (arch qwen35): 65 blocks,
# full_attention_interval=4 (16 full attention layers), 4 KV heads, key/value
# length 256, 262144 native context. The GGUF is 5.79 GiB at 1.75 bpw.
#
# Use this profile for long context. Use the 52k profile when 92k is not needed.
#
# PTQ1_0 needs the PrismML llama.cpp fork. This profile points the launcher at
# that fork only for this model, so `fast` and `deep` keep using the upstream
# build in ./llama.cpp. The fork lives outside the repo at
# /home/ojace8143/src/llama.cpp-prism (tag prism-b12128-d7b2896, CUDA 13.2.2,
# sm_89). Rebuild it with:
#   cmake -S <src> -B <src>/build -DGGML_CUDA=ON -DCMAKE_CUDA_ARCHITECTURES=89
#   cmake --build <src>/build --target llama-server llama-cli -j 6
#
# ---------------------------------------------------------------------------
# Why this layout (measured on the 4060, 94208 context, 88,513-token prompt)
# ---------------------------------------------------------------------------
# Blocks 3, 7, 11, ... 63 are the 16 full-attention blocks (attn_q/k/v/output);
# every other block is gated-delta-net linear attention (attn_qkv + ssm_*).
# Only the 16 attention blocks carry a KV cache, but their cost per token grows
# with context length, while GDN blocks are O(1).
#
# Plain -ngl N offloads the LAST N blocks, so the first blocks (including
# attention blocks 3 and 7) stay on the CPU. That is the worst possible split
# at 90k: each CPU-resident attention block re-reads its whole quantized KV
# cache through 8 threads on every token.
#
#   ngl 56, f16 draft KV  ................................  5.95 t/s
#   ngl 56, q4_0 draft KV ................................  8.31 t/s
#   ngl 60, q4_0 draft KV ................................ 11.81 t/s
#   -ot 8 GDN blocks on CPU, all 16 attention blocks GPU . 21.76 t/s  <- this
#   -ot 7 GDN blocks on CPU .............................. 23.66 t/s, but only
#                                                           24 MiB VRAM free
#   -ot 10 GDN blocks on CPU ............................. 19.05 t/s
#
# -ngl 99 keeps every block eligible for the GPU, and -ot forces exactly the
# gated-delta-net blocks to host RAM instead. That leaves all 16 attention
# blocks plus their KV cache on the 4060 and only cheap constant-cost work on
# the CPU. Prefill also improves (296 t/s vs 260 t/s) because the CPU no longer
# runs attention over the prompt.
#
# 8 GDN blocks is the sweet spot: peak 7692 MiB of 7796 MiB allocatable, which
# leaves ~100 MiB of margin for the driver and for longer prompts. 7 blocks
# works but peaks at 7772 MiB and is not safe. Blocks forced to CPU are
# 0, 1, 2, 4, 5, 6, 8, 9 (all GDN; no attention block is ever sent to the CPU).
#
# q4_0 draft KV (-ctkd/-ctvd) is required: the draft context defaults to f16,
# which costs ~386 MiB at 94k on top of the main cache. Quantizing it freed the
# VRAM for 4 extra GPU blocks and lifted decode 5.95 -> 8.31 t/s on its own.
# Draft tokens are verified by the main model, so draft KV precision does not
# change the accepted output; measured draft acceptance was identical (0.70).
#
# Threads: 8 (physical cores). 16 threads drops decode to 18.79 t/s.
# -b 1024 -ub 256 reaches 22.36 t/s but peaks at 7782 MiB, which is over the
# safe line, so this profile keeps -b 512 -ub 128.
#
# -lm none loads the model into RAM instead of mmap. With CPU-resident blocks,
# mmap page faults hurt prefill and decode alike.
# --ctx-checkpoints 0 is required for stability on this build; the 27B MTP path
# already faults in common_prompt_checkpoint.
#
# MTP speculative decoding uses the draft head baked into the -mtp file:
# --spec-draft-n-max 3 with p-min 0 is the consumer CUDA preset. Raising it to
# 5 needs ~104 MiB more VRAM and OOMs at this context.
#
# Sampling follows the model card for thinking mode:
#   temperature 1.0, top-p 0.95, top-k 20, min-p 0
# min-p must be passed explicitly because llama.cpp defaults to 0.05.
CONTEXT_SIZE="94208"
DEVICE="CUDA0"
NGL="99"
PARALLEL=1
FLASH_ATTN="on"
TEMP="1.0"
TOP_P="0.95"

LLAMA_HOME="/home/ojace8143/src/llama.cpp-prism"
LLAMA_BIN="$LLAMA_HOME/build/bin/llama-cli"
LLAMA_SERVER_BIN="$LLAMA_HOME/build/bin/llama-server"

# GDN/SSM blocks stay on the CPU; every full-attention block stays on the GPU.
OFFLOAD_CPU_BLOCKS='blk\.0\.=CPU,blk\.1\.=CPU,blk\.2\.=CPU,blk\.4\.=CPU,blk\.5\.=CPU,blk\.6\.=CPU,blk\.8\.=CPU,blk\.9\.=CPU'

EXTRA_ARGS="-ctk q4_0 -ctv q4_0 -ctkd q4_0 -ctvd q4_0 -b 512 -ub 128 -lm none --cache-ram 6144 --ctx-checkpoints 0 --top-k 20 --min-p 0 --spec-type draft-mtp --spec-draft-n-min 0 --spec-draft-n-max 3 --spec-draft-p-min 0 -ot ${OFFLOAD_CPU_BLOCKS}"
