# Qwen3.6-35B-A3B UD-IQ4_XS: 35B total, ~3B active MoE (qwen35moe arch).
# GGUF header: 40 blocks, 256 experts (8 used + 1 shared), 10 full-attention
# layers (full_attention_interval=4) and 30 linear/SSM layers, 2 KV heads,
# 256k native context. The KV cache is tiny; the expert weights are ~373 MiB
# per layer and make up almost the whole 16.5 GiB file.
#
# This profile does NOT layer-split across the 4060 and the 780M. A layer split
# serializes the two devices, so every token pays the 780M's much lower
# bandwidth. MoE reads only ~3B of 35B parameters per token, so keeping experts
# in system RAM is far cheaper than splitting dense layers, and it leaves the
# 4060 free for the latency-critical attention path.
#
# --n-cpu-moe N keeps the experts of the first N layers in system RAM; the rest
# stay on the 4060. At 131072 context, N=32 uses 7132-7178 MiB of the 8188 MiB
# card. N=29 at 94208 also fits (7708 MiB); N=28 at 94208 OOMs, and 131072 at
# N=30 OOMs, so these are the tested ceilings.
# -lm none loads the model into RAM instead of mmap. With CPU expert tensors,
# mmap caused page faults and cut prefill from ~698 to ~486 t/s at N=28.
# --cache-ram 6144 holds prompt states in RAM; a 76k state is roughly 1-2 GiB.
# --ctx-checkpoints 0 is required for stability on b12522. Checkpoints improve
# prefix reuse for this hybrid model (the 30 SSM layers cannot rewind), but
# this build crashes the CUDA context in common_prompt_checkpoint::update_tgt
# when saving one. The same build already faults in load_tgt on the 27B MTP
# profile. Until llama.cpp fixes it, keep checkpoints disabled. Strict prompt
# extensions still reuse the slot state; a changed tail re-prefills.
#
# Measured (CUDA0, q8_0 KV, N=28 unless noted):
#   pp512 685 t/s, tg128 40.5 t/s
#   pp512 @ d10k 628 t/s, tg128 @ d10k 37.4 t/s
#   pp512 @ d50k 551 t/s, tg128 @ d50k 30.7 t/s
#   76k prompt: 577 t/s prefill (2.2 min), 25.9 t/s generation
# The 27B dense IQ4_XS measured 170.5 pp / 11.68 tg at 552 tokens and
# 193.4 pp / 9.63 tg at 10k, so this is roughly 3.5-4x faster in both phases.
CONTEXT_SIZE="131072"
DEVICE="CUDA0"
NGL="99"
PARALLEL=1
EXTRA_ARGS="-ctk q8_0 -ctv q8_0 -b 2048 -ub 512 --n-cpu-moe 32 -lm none --cache-ram 6144 --ctx-checkpoints 0"
