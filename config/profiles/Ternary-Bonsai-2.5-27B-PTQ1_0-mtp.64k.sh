# Ternary Bonsai 2.5 27B PTQ1_0 + MTP - optimized all-GPU profile: 64K context (ceiling).
#
# Dense hybrid-attention model built on Qwen3.8-27B (arch qwen35): 65 blocks,
# full_attention_interval=4 (16 full attention layers), 4 KV heads, key/value
# length 256, 262144 native context. The GGUF is 6.23 GB at 1.75 bpw.
#
# Why this profile exists: the 52K profile used -ub 256, which spent 172 MiB of
# VRAM on prefill compute buffers. At long prompts that batch size buys almost
# nothing (prefill is attention-bound there), so the buffers were traded for
# context. -ub 64 frees ~125 MiB, which is ~6.9K more tokens at 18 KiB/token.
#
# This is the largest context that loads at all. 72K fails with OOM, and 66K+
# leaves under 40 MiB, so 65536 is the hard ceiling on this card. It is only
# safe because nothing else uses the 4060: about 43 MiB stays free at peak.
# Drop to the 62K profile (81 MiB free) or 60K edits if you ever need headroom.
#
# Measured on the 4060 (CUDA0, 65536 context, q4_0 model and draft KV,
# -b 1024 -ub 64), llama.cpp-prism prism-b12128-d7b2896:
#
#   placement       offloaded 66/66 layers to GPU, output layer on GPU
#   VRAM buffers    model 5668.24 + KV 1180.00 + RS 598.50 + compute ~47
#                   + draft KV 72.00 + draft compute ~20 MiB
#   VRAM peak       7753 MiB of 7796 MiB allocatable (43 MiB free)
#
#   prompt        pp            tg
#   8,192         ~513 t/s      92 t/s
#   24,576        458 t/s       84.9 t/s
#   57,344        392 t/s       71.8 t/s   (62K profile, same ubatch)
#
# Against the 52K profile at the same 24,576-token prompt: pp 459 -> 460
# (unchanged), tg 69 -> 85 (measured, may be draft-acceptance variance), and
# +19% context. On short prompts the smaller ubatch does cost prefill, roughly
# 631 -> 513 t/s at 8K:
#
#   context   peak VRAM   free    pp @24K   verdict
#   53248     7649 MiB    147    459       previous profile, still available
#   61440     7677 MiB    119    451       safer 60K alternative (edit -c)
#   63488     7715 MiB     81    460       previous optimization step
#   65536     7753 MiB     43    458       this profile, the ceiling
#   73728     does not load (OOM)          -
#
# The recurring 598.50 MiB RS buffer is the GDN/SSM state for 64 layers in f32;
# this build has no option to quantize it, so it is a fixed cost. That, the
# 5668 MiB of weights, and 18 KiB/token of q4_0 KV are the whole memory budget.
# q4_0 is already the smallest KV type the build offers (f32, f16, bf16, q8_0,
# q4_0, q4_1, iq4_nl, q5_0, q5_1).
#
# PTQ1_0 needs the PrismML llama.cpp fork. This profile points the launcher at
# that fork only for this model, so `fast` and `deep` keep using the upstream
# build in ./llama.cpp. The fork lives outside the repo at
# /home/ojace8143/src/llama.cpp-prism (tag prism-b12128-d7b2896, CUDA 13.2.2,
# sm_89). Rebuild it with:
#   cmake -S <src> -B <src>/build -DGGML_CUDA=ON -DCMAKE_CUDA_ARCHITECTURES=89
#   cmake --build <src>/build --target llama-server llama-cli -j 6
#
# MTP speculative decoding uses the draft head baked into the -mtp file:
# --spec-draft-n-max 3 with p-min 0 is the consumer CUDA preset.
#
# Sampling follows the model card for thinking mode:
#   temperature 1.0, top-p 0.95, top-k 20, min-p 0
# min-p must be passed explicitly because llama.cpp defaults to 0.05.
#
# pi clamps its output limit to the remaining context, and its safety reserve
# is a fixed 4096 tokens. The floor raises a too-small client limit back to
# 4096 so the request can reach an answer.
#
# The thinking budget must stay below the floor. When both were 4096, a nearly
# full window let the model spend all 4096 output tokens thinking and return
# finish_reason=length with no answer. At 2048 the forced end-of-thinking tag
# always leaves about 2k tokens for the answer.
CONTEXT_SIZE="65536"
DEVICE="CUDA0"
NGL="99"
PARALLEL=1
FLASH_ATTN="on"
TEMP="1.0"
TOP_P="0.95"

LLAMA_HOME="/home/ojace8143/src/llama.cpp-prism"
LLAMA_BIN="$LLAMA_HOME/build/bin/llama-cli"
LLAMA_SERVER_BIN="$LLAMA_HOME/build/bin/llama-server"

EXTRA_ARGS="-ctk q4_0 -ctv q4_0 -ctkd q4_0 -ctvd q4_0 -b 1024 -ub 64 --cache-ram 6144 --ctx-checkpoints 0 --top-k 20 --min-p 0 --spec-type draft-mtp --spec-draft-n-min 0 --spec-draft-n-max 3 --spec-draft-p-min 0 --reasoning-budget 2048 --reasoning-max-tokens-floor 4096 --reasoning-effort-allow xhigh,medium,low --reasoning-effort-fallback xhigh"

# pi does not need subagents at 62k: those tool schemas cost about 9k tokens.
# Web search and every other tool stay enabled.
PI_ARGS="--exclude-tools SubagentWorkflow,Agent,get_subagent_result,steer_subagent,subagent"
