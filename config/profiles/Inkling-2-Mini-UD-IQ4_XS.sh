# Inkling-2-Mini (Unsloth UD-IQ4_XS, 14.65 GiB) - BALANCED / DAILY DRIVER.
# Thinking Machines, Apache 2.0.  Measured on this box: docs/inkling-2-mini-benchmark.md
#
# Architecture: inkling2_loop, 24 blocks that execute as 48 graph layers (blocks
# 6..17 run 3x per token), 128 experts with 8 active, d_model 2304, expert FF
# 1152. Only blocks 5/11/17/23 use full attention; the other 20 (and their loop
# repeats) are sliding-window (1024), which makes the KV cache cheap for the
# context size: q8_0 costs 17 KiB/token on 8 of 48 layers, and the 40 SWA caches
# stay at 106 MiB no matter how long the context gets.
#
# Experts dominate the file (13.1 of 14.65 GiB, NVFP4). The looped blocks are
# touched three times per token, so putting THOSE experts on the 4060 pays three
# times over. 8 loop layers = 4.4 GiB VRAM and is the sweet spot for 64K context
# with q8_0 KV. Measured: pp 79/76 t/s and tg 25/24 t/s at 2K/16K prompts;
# pp 67.3 / tg 22.0 t/s with a real 60,032-token prompt, correct needle retrieval.
#
# CRITICAL: -ub must stay <= 28. At -ub 29+ this architecture makes llama.cpp
# reserve a 7.0-7.4 GiB pp compute buffer (independent of -ngl, -c and backend),
# which cannot fit on an 8 GiB card. -ub 28 is both the max that fits and the
# fastest that fits (pp 84.4 vs 75.0 at 16, pp 60.6 at 8).
#
# -ot must come BEFORE -cmoe: the first matching buffer override wins, and
# --cpu-moe is itself an override that would otherwise swallow the per-block rule.
#
# PROFILE_KEYS are validated by `llm config check`; EXTRA_ARGS is a bash array so
# the regex keeps its parentheses and pipes intact.
#
# Measured on RTX 4060 Laptop 8 GiB, Ryzen 9 7940HS, llama.cpp b12921:
#   64K ctx, q8_0 KV, 8 loop layers on GPU -> 6,982 MiB VRAM, ~10.3 GiB RSS
# Alternatives: <model>@maxctx (128K, q4_0 KV) and <model>@turbo (32K, 10 layers).
CONTEXT_SIZE="65536"
DEVICE="CUDA0"
NGL="99"
PARALLEL=1
FLASH_ATTN="on"
EXTRA_ARGS=(
    -ctk q8_0 -ctv q8_0 -b 1024 -ub 28 -lm none
    -ot 'blk\.(6|7|8|9|10|11|12|13)\.ffn_(gate_up|down)_exps\.weight=CUDA0'
    -cmoe
)
