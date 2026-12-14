# Ternary Bonsai 2.5 27B PTQ1_0 + MTP, all-GPU 52K profile.
#
# Dense hybrid-attention model built on Qwen3.8-27B (arch qwen35): 65 blocks,
# full_attention_interval=4 (16 full attention layers), 4 KV heads, key/value
# length 256, 262144 native context. The GGUF is 6.23 GB at 1.75 bpw.
#
# This is the largest all-GPU context that stays stable on the 4060. Use it for
# long agent sessions that still need fast decode. Use the 32K profile when you
# want more VRAM headroom, the 16K q8_0 profile for maximum KV precision, or
# the 92K profile when 52K is not enough.
#
# Why q4_0 KV for both the model and the MTP draft:
#   - The main cache must be q4_0 at this context. q8_0 would add roughly
#     1.0 GiB and push peak VRAM past the usable limit.
#   - The draft cache defaults to f16. Quantizing it to q4_0 frees about
#     100 MiB. That is the difference between 48K with f16 draft (peak 7672)
#     and 52K with q4_0 draft (peak 7612). Draft tokens are verified by the
#     main model, so draft KV precision does not change the final output.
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
# Measured on the 4060 (CUDA0, 53248 context, q4_0 model and draft KV,
# -b 1024 -ub 256):
#   48,058-token prompt: 472.5 t/s prefill, 51.4 t/s decode
#   VRAM: 7572 MiB idle, 7612 MiB peak, about 196 MiB free of 7796 MiB
#         allocatable (the driver reserves the rest of the 8188 MiB)
#   56K with q4_0 draft KV: 7652 MiB idle, 7788 MiB peak, only ~20 MiB free.
#         It loads but is not safe, so 52K is the ceiling.
#   48K with f16 draft KV: 7672 MiB peak, ~124 MiB free.
#
# pi clamps its output limit to the remaining context, and its safety reserve
# is a fixed 4096 tokens. The floor raises a too-small client limit back to
# 4096 so the request can reach an answer.
#
# The thinking budget must stay below the floor. When both were 4096, a nearly
# full window let the model spend all 4096 output tokens thinking and return
# finish_reason=length with no answer. At 2048 the forced end-of-thinking tag
# always leaves about 2k tokens for the answer.
CONTEXT_SIZE="53248"
DEVICE="CUDA0"
NGL="99"
PARALLEL=1
FLASH_ATTN="on"
TEMP="1.0"
TOP_P="0.95"

LLAMA_HOME="/home/ojace8143/src/llama.cpp-prism"
LLAMA_BIN="$LLAMA_HOME/build/bin/llama-cli"
LLAMA_SERVER_BIN="$LLAMA_HOME/build/bin/llama-server"

EXTRA_ARGS="-ctk q4_0 -ctv q4_0 -ctkd q4_0 -ctvd q4_0 -b 1024 -ub 256 --cache-ram 6144 --ctx-checkpoints 0 --top-k 20 --min-p 0 --spec-type draft-mtp --spec-draft-n-min 0 --spec-draft-n-max 3 --spec-draft-p-min 0 --reasoning-budget 2048 --reasoning-max-tokens-floor 4096"

# pi does not need subagents at 52k: those tool schemas cost about 9k tokens.
# Web search and every other tool stay enabled.
PI_ARGS="--exclude-tools SubagentWorkflow,Agent,get_subagent_result,steer_subagent,subagent"
