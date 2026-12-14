# Inkling-2-Mini (Unsloth UD-IQ4_XS) - MAXIMUM CONTEXT.
# Measured on this box: docs/inkling-2-mini-benchmark.md
#
# 128K context with q4_0 KV, 8 loop-layer expert sets resident on the 4060.
# Measured: pp 71.6 (2K) / 70.0 (16K) t/s, tg 24.2/24.5 t/s, 7,530 MiB VRAM
# (~280 MiB of headroom on an 8,188 MiB card). Host RSS ~10.7 GiB, no swap.
#
# KV math: 8 full-attention graph layers * 8 kv * 128 dim * 2 (k+v) at q4_0 =
# 8.5 KiB/token -> 1,088 MiB at 128K, plus the fixed 106 MiB SWA caches.
# q8_0 KV at 128K would need 2,382 MiB and only 6 expert layers would fit.
#
# The next step up, 256K, does load and run (5 loop layers, q4_0, pp 58.1,
# tg 22.9, 7,578 MiB) but was NOT validated with a >100K-token prompt, so it is
# not shipped as a profile. Raise CONTEXT_SIZE and drop the -ot pattern to
# blocks 6..10 if you want to try it.
#
# -ub must stay <= 28 (see the balanced profile for the 7 GiB buffer trap).
# -ot must come before -cmoe.
CONTEXT_SIZE="131072"
DEVICE="CUDA0"
NGL="99"
PARALLEL=1
FLASH_ATTN="on"
EXTRA_ARGS=(
    -ctk q4_0 -ctv q4_0 -b 1024 -ub 28 -lm none
    -ot 'blk\.(6|7|8|9|10|11|12|13)\.ffn_(gate_up|down)_exps\.weight=CUDA0'
    -cmoe
)
