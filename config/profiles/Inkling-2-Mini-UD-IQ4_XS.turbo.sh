# Inkling-2-Mini (Unsloth UD-IQ4_XS) - MAXIMUM PERFORMANCE.
# Measured on this box: docs/inkling-2-mini-benchmark.md
#
# 32K context, q4_0 KV, 10 loop-layer expert sets on the 4060.
# Measured: pp 89.6 (2K) / 85.6 (16K) t/s, tg 26.2 / 24.9 t/s, 7,360 MiB VRAM
# (~450 MiB headroom). Host RSS ~9.6 GiB.
#
# This is the fastest configuration that keeps a sane VRAM margin. Adding an
# 11th expert layer needs 7,153 MiB of model buffer plus 344 MiB KV plus 142 MiB
# compute and fails to allocate on this card; 12 layers cannot fit at all.
# Measured cost of the 10 -> 9 layer step at 32K: pp 88.8 -> 79.2, tg 26.0 -> 24.9,
# i.e. ~11% prompt and ~4% generation per loop layer.
#
# Threads: default (8 physical cores) is optimal. Measured at 32K with this
# placement: -t 6 73.9/25.7, -t 8 88.0/26.1, -t 12 89.1/24.8, -t 16 83.8/19.9.
#
# -ub must stay <= 28 (see the balanced profile for the 7 GiB buffer trap).
# -ot must come before -cmoe.
CONTEXT_SIZE="32768"
DEVICE="CUDA0"
NGL="99"
PARALLEL=1
FLASH_ATTN="on"
EXTRA_ARGS=(
    -ctk q4_0 -ctv q4_0 -b 1024 -ub 28 -lm none
    -ot 'blk\.(6|7|8|9|10|11|12|13|14|15)\.ffn_(gate_up|down)_exps\.weight=CUDA0'
    -cmoe
)
