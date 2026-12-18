# Inkling 2 Mini (ISTA-DASLab GSQ-RCO IQ3_S) served through PolyStrata's engine.
# Default PolyStrata profile: 200K context (204800 tokens) with fp8 KV.
# Measured 195,579-token retrieval hit at 637 tok/s prefill, 19.9 tok/s gen.
# The 256K profile (.256k.sh) is the explicit max-context option.
#
# Opt in with:
#   llm serve inkling@200k --background
#   llm serve --engine polystrata inkling --background
# The llama.cpp profile (Inkling-2-Mini-GSQ-RCO-IQ3_S.sh, port 9933) remains the
# default for `llm serve inkling`. PolyStrata uses port 9934.
ENGINE="polystrata"
ENGINE_DEFAULT=1
POLYSTRATA_MODEL="inkling-iq3_s"
CONTEXT_SIZE="204800"
SERVER_PORT=9934
# PolyStrata accepts reasoning_effort; expose all thinking levels in pi.
PI_REASONING=true
