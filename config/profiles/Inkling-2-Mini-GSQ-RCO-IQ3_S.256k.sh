# Inkling 2 Mini (ISTA-DASLab GSQ-RCO IQ3_S) served through PolyStrata's engine.
# Source-of-truth for quant, engine binary, expert placement and KV settings is
# PolyStrata's run config: $POLYSTRATA_CONFIG_DIR/strata-inkling-iq3_s.json.
#
# Opt in with:
#   llm serve inkling@256k --background
#   llm serve --engine polystrata inkling --background
# The llama.cpp profile (Inkling-2-Mini-GSQ-RCO-IQ3_S.sh, port 9933) remains the
# default for `llm serve inkling`. PolyStrata uses port 9934 with fp8 KV cache
# (256K = 262144 tokens, verified 255,946-token retrieval).
ENGINE="polystrata"
POLYSTRATA_MODEL="inkling-iq3_s"
CONTEXT_SIZE="262144"
SERVER_PORT=9934
# PolyStrata accepts reasoning_effort; expose all thinking levels in pi.
PI_REASONING=true
