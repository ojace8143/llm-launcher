# Inkling 2 Mini, ISTA-DASLab GSQ-RCO IQ3_S (11.43 GB). Architecture inkling2_loop:
# 24 blocks, middle 12 execute 3x (48 layer applications), 128 experts with 8 active.
# Full attention only on blocks 5/11/17/23; the other blocks are sliding-window
# (1024), so the KV cache is cheap. 3.50 bpw per-tensor mixed quant; 99.2% of the
# base model task average per ISTA-DASLab (AIME25/GPQA-D/LiveCodeBench v6).
#
# Build: llama.cpp b12977 (~/src/llama.cpp-b12977). Needs Inkling loop support.
# Measured on the RTX 4060 Laptop 8 GB (docs/qwen4-unbound-benchmark.md has the
# comparison): 64K ctx, q4_0 KV, -ub 256, 8 loop-layer expert sets on GPU ->
# 8K prompt prefill 315 tok/s, 64K prompt (62K tokens) 269 tok/s, decode 24-29
# tok/s, peak VRAM 7,371 MiB, peak RSS 8.3 GiB, stable across requests.
#
# -ub must stay <= 256 on this card (384+ fails to allocate the compute buffer;
# at -ub 256 with q8_0 KV the CUDA graph allocation ran out of memory by 256 MiB).
# -ot must come BEFORE -cmoe: the first matching buffer override wins.
# DSpark drafter is in models/drafters/dspark-Inkling-2-Mini-Q8_0.gguf but did
# not fit alongside 8 loop layers at 64K q4_0 (needs ~256 MiB more VRAM).
CONTEXT_SIZE="65536"
DEVICE="CUDA0"
NGL="99"
PARALLEL=1
FLASH_ATTN="on"
SERVER_PORT=9933
LLAMA_HOME="$HOME/src/llama.cpp-b12977"
LLAMA_BIN="$LLAMA_HOME/build/bin/llama-cli"
LLAMA_SERVER_BIN="$LLAMA_HOME/build/bin/llama-server"
EXTRA_ARGS=(
    -ctk q4_0 -ctv q4_0 -b 1024 -ub 256 -lm none --fit off
    -ot 'blk\.(6|7|8|9|10|11|12|13)\.ffn_(gate_up|down)_exps\.weight=CUDA0'
    -cmoe
)
