#!/usr/bin/env bash
# shellcheck disable=SC2034  # variables consumed by sourced lib/ and llm scripts
# Tests for engine adapters and engine-aware `llm serve`.
# Builds a throwaway model dir and a fake PolyStrata install under $TMP, so
# no real servers, models, or PolyStrata files are touched.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

export MODEL_DIR="$TMP/models"
export RUN_DIR="$TMP/run"
export LOG_DIR="$TMP/logs"
export POLYSTRATA_HOME="$TMP/poly"
export POLYSTRATA_CONFIG_DIR="$TMP/poly/terminal"
export POLYSTRATA_SERVER="$TMP/poly/terminal/serve/server.py"
export POLYSTRATA_DATA_DIR="$TMP/poly/data"
export FAKE_SERVER_ARGS_FILE="$TMP/fake-server-args.json"
export FAKE_CHILD_PID_FILE="$TMP/fake-child.pid"

MODEL_Q="Inkling-2-Mini-GSQ-RCO-IQ3_S"
PY="$(command -v python3)"

PASS=0
FAIL=0
pass() { PASS=$((PASS + 1)); printf '  PASS  %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf '  FAIL  %s\n' "$1"; }

check() {
    local desc="$1" rc="$2"
    if (( rc == 0 )); then pass "$desc"; else fail "$desc"; fi
}

check_contains() {
    local desc="$1" haystack="$2" needle="$3"
    if [[ "$haystack" == *"$needle"* ]]; then
        pass "$desc"
    else
        fail "$desc (missing: $needle)"
        printf '    got: %s\n' "${haystack:0:240}"
    fi
}

check_not_contains() {
    local desc="$1" haystack="$2" needle="$3"
    if [[ "$haystack" != *"$needle"* ]]; then
        pass "$desc"
    else
        fail "$desc (unexpected: $needle)"
    fi
}

mkdir -p "$MODEL_DIR" "$TMP/poly/terminal/serve" "$TMP/poly/terminal/engine-poly" "$TMP/run" "$TMP/logs"
: >"$MODEL_DIR/$MODEL_Q.gguf"
cat >"$TMP/poly/terminal/engine-poly/strata-poly" <<'SH'
#!/bin/sh
exit 0
SH
chmod +x "$TMP/poly/terminal/engine-poly/strata-poly"

cat >"$POLYSTRATA_SERVER" <<'PY'
#!/usr/bin/env python3
import argparse
import json
import os
import signal
import subprocess
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--engine")
    p.add_argument("--config")
    p.add_argument("--host", default="127.0.0.1")
    p.add_argument("--port", type=int)
    p.add_argument("--api-key")
    p.add_argument("--no-api-key", action="store_true")
    args, unknown = p.parse_known_args()

    args_file = os.environ.get("FAKE_SERVER_ARGS_FILE")
    if args_file:
        with open(args_file, "w") as f:
            json.dump(sys.argv[1:], f)

    child = subprocess.Popen(["sleep", "300"])
    child_file = os.environ.get("FAKE_CHILD_PID_FILE")
    if child_file:
        with open(child_file, "w") as f:
            f.write(str(child.pid))

    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            if self.path == "/health":
                body = {"status": "ok"}
            elif self.path == "/v1/models":
                body = {"object": "list", "data": [{
                    "id": "fake-poly", "max_model_len": 131072,
                    "context_length": 131072}]}
            else:
                self.send_response(404)
                self.end_headers()
                return
            data = json.dumps(body).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def log_message(self, *args):
            pass

    srv = ThreadingHTTPServer((args.host, args.port), Handler)

    def stop(*_args):
        threading.Thread(target=srv.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    try:
        srv.serve_forever()
    finally:
        srv.server_close()
        try:
            child.terminate()
        except OSError:
            pass
        try:
            child.wait(timeout=2)
        except Exception:
            pass


if __name__ == "__main__":
    main()
PY

cat >"$POLYSTRATA_CONFIG_DIR/strata-inkling-iq3_s.json" <<EOF
{
    "exe": "$TMP/poly/terminal/engine-poly/strata-poly",
    "args": ["--model", "$TMP/models/$MODEL_Q.gguf", "--max-context", "131072", "--conversation-cache-mib", "auto"],
    "model_name": "inkling-2-mini-iq3_s",
    "port": 9934,
    "small_card": "off",
    "reasoning_effort": 0.4
}
EOF

cat >"$TMP/strata.json" <<EOF
{
    "exe": "$TMP/poly/terminal/engine-poly/strata-poly",
    "args": ["--model", "$TMP/models/$MODEL_Q.gguf", "--max-context", "32768"],
    "model_name": "strata-test",
    "port": 9935
}
EOF

run_llm() {
    env \
        MODEL_DIR="$MODEL_DIR" RUN_DIR="$RUN_DIR" LOG_DIR="$LOG_DIR" \
        POLYSTRATA_HOME="$POLYSTRATA_HOME" \
        POLYSTRATA_CONFIG_DIR="$POLYSTRATA_CONFIG_DIR" \
        POLYSTRATA_SERVER="$POLYSTRATA_SERVER" \
        POLYSTRATA_PYTHON="$PY" \
        POLYSTRATA_DATA_DIR="$POLYSTRATA_DATA_DIR" \
        FAKE_SERVER_ARGS_FILE="$FAKE_SERVER_ARGS_FILE" \
        FAKE_CHILD_PID_FILE="$FAKE_CHILD_PID_FILE" \
        "$ROOT/llm" "$@"
}

echo "=== Engine Adapter Tests ==="

echo "== normalize / resolve =="
unit_out="$(
    LLM_HOME="$ROOT"
    export LLM_HOME
    # shellcheck source=/dev/null
    source "$ROOT/lib/common.sh"
    for f in "$ROOT"/lib/engines/*.sh; do
        # shellcheck source=/dev/null
        source "$f"
    done
    printf 'n1=%s\n' "$(engine_normalize llama)"
    printf 'n2=%s\n' "$(engine_normalize llamacpp)"
    printf 'n3=%s\n' "$(engine_normalize polystrata)"
    printf 'n4=%s\n' "$(engine_normalize Strata)"
    if engine_normalize nope >/dev/null 2>&1; then
        printf 'n5=accepted\n'
    else
        printf 'n5=rejected\n'
    fi
    printf 'v1=%s\n' "$(engine_variant_name polystrata)"
    printf 'v2=%s\n' "$(engine_variant_name llama.cpp)"
    DEFAULT_ENGINE=polystrata
    printf 'r1=%s\n' "$(engine_resolve "" "")"
    printf 'r2=%s\n' "$(engine_resolve "" "strata")"
    printf 'r3=%s\n' "$(engine_resolve "llama.cpp" "polystrata")"
    DEFAULT_ENGINE=llama.cpp
    printf 'r4=%s\n' "$(engine_resolve "" "")"
    if engine_supports polystrata router; then printf 's1=yes\n'; else printf 's1=no\n'; fi
    if engine_supports polystrata single; then printf 's2=yes\n'; else printf 's2=no\n'; fi
    if engine_supports llama.cpp router; then printf 's3=yes\n'; else printf 's3=no\n'; fi
)"
check_contains "normalize llama -> llama.cpp" "$unit_out" "n1=llama.cpp"
check_contains "normalize llamacpp -> llama.cpp" "$unit_out" "n2=llama.cpp"
check_contains "normalize polystrata" "$unit_out" "n3=polystrata"
check_contains "normalize strata case-insensitive" "$unit_out" "n4=strata"
check_contains "unknown engine rejected" "$unit_out" "n5=rejected"
check_contains "variant name for polystrata" "$unit_out" "v1=polystrata"
check_contains "variant name for llama.cpp" "$unit_out" "v2=llamacpp"
check_contains "default engine resolves" "$unit_out" "r1=polystrata"
check_contains "profile engine beats default" "$unit_out" "r2=strata"
check_contains "cli engine beats profile" "$unit_out" "r3=llama.cpp"
check_contains "llama.cpp fallback" "$unit_out" "r4=llama.cpp"
check_contains "polystrata has no router" "$unit_out" "s1=no"
check_contains "polystrata supports single" "$unit_out" "s2=yes"
check_contains "llama.cpp supports router" "$unit_out" "s3=yes"

echo "== strata adapter and run-config overrides =="
rc_out="$(
    LLM_HOME="$ROOT"
    export LLM_HOME
    # shellcheck source=/dev/null
    source "$ROOT/lib/common.sh"
    for f in "$ROOT"/lib/engines/*.sh; do
        # shellcheck source=/dev/null
        source "$f"
    done
    export POLYSTRATA_PYTHON="$PY" POLYSTRATA_SERVER="$POLYSTRATA_SERVER"
    export POLYSTRATA_CONFIG_DIR="$POLYSTRATA_CONFIG_DIR" RUN_DIR="$TMP/unit-run"
    export STRATA_CONFIG="$TMP/strata.json"
    unset POLYSTRATA_CONFIG POLYSTRATA_MODEL STRATA_MODEL 2>/dev/null || true
    # strata adapter does not implement prepare_router but supports single
    if engine_supports strata router; then printf 'strata_router=yes\n'; else printf 'strata_router=no\n'; fi
    sargs=()
    SERVER_HOST=127.0.0.1 SERVER_PORT=19935 SERVER_API_KEY=""
    engine_prepare_serve strata sargs "$TMP/models/$MODEL_Q.gguf" "id" || exit 1
    printf 'scmd=%s\n' "$ENGINE_CMD"
    printf 'sargs=%s\n' "${sargs[*]}"
    # context/reasoning override to a run-config copy
    PROFILE_CONTEXT_SET=1
    PROFILE_REASONING_SET=1
    ENGINE_REASONING_EFFORT=low
    CONTEXT_SIZE=65536
    SERVER_PORT=19936
    run_cfg="$(engine_polystrata_run_config_path "$TMP/poly/terminal/strata-inkling-iq3_s.json")" || exit 1
    printf 'runcfg=%s\n' "$run_cfg"
    if [[ -f "$run_cfg" ]]; then printf 'runcfg_exists=yes\n'; else printf 'runcfg_exists=no\n'; fi
    "$PY" - "$run_cfg" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
a = d.get("args", [])
ctx = a[a.index("--max-context") + 1] if "--max-context" in a else "missing"
print(f"cfg_ctx={ctx}")
print(f"cfg_effort={d.get('reasoning_effort')}")
PY
    # missing config is rejected
    POLYSTRATA_CONFIG_DIR="$TMP/empty-config-dir"
    if engine_polystrata_config_path >/dev/null 2>&1; then
        printf 'missing_cfg=accepted\n'
    else
        printf 'missing_cfg=rejected\n'
    fi
)"
check_contains "strata engine has no router" "$rc_out" "strata_router=no"
check_contains "strata uses PolyStrata server wrapper" "$rc_out" "scmd=$PY"
check_contains "strata args pass --engine strata" "$rc_out" "--engine strata --config $TMP/strata.json"
check_contains "context override writes run config" "$rc_out" "runcfg_exists=yes"
check_contains "context override reaches run config" "$rc_out" "cfg_ctx=65536"
check_contains "effort override maps low -> 0.2" "$rc_out" "cfg_effort=0.2"
check_contains "missing PolyStrata config rejected" "$rc_out" "missing_cfg=rejected"

echo "== dry runs and profile lookup =="
check "llama.cpp default dry run succeeds" \
    "$(run_llm serve --dry-run "$MODEL_Q" >/dev/null 2>&1; echo $?)"
llama_dry="$(run_llm serve --dry-run "$MODEL_Q" 2>&1)"
check_contains "llama.cpp default profile" "$llama_dry" "llama-server"
check_contains "llama.cpp default context" "$llama_dry" "-c 65536"
poly_dry="$(run_llm serve --dry-run --engine polystrata "$MODEL_Q" 2>&1)"
check_contains "polystrata dry run uses venv python/server.py" "$poly_dry" "$PY $POLYSTRATA_SERVER"
check_contains "polystrata dry run passes config" "$poly_dry" "--engine strata --config $RUN_DIR/strata-run-strata-inkling-iq3_s-9934.json"
check_contains "polystrata dry run port 9934" "$poly_dry" "--port 9934"
poly_variant="$(run_llm serve --dry-run "$MODEL_Q@256k" 2>&1)"
check_contains "model@256k selects poly profile" "$poly_variant" "server.py --engine strata"
check_contains "--engine finds unique engine profile variant" "$poly_dry" "--config $RUN_DIR/strata-run-strata-inkling-iq3_s-9934.json"
poly_engine_eq="$(run_llm serve --dry-run --engine=polystrata "$MODEL_Q" 2>&1)"
check_contains "--engine= form works" "$poly_engine_eq" "server.py --engine strata"
if [[ -z "$(ls "$RUN_DIR"/strata-run-*.json 2>/dev/null)" ]]; then
    pass "dry run does not create a run config"
else
    fail "dry run does not create a run config"
fi
no_default="$(run_llm serve --dry-run --engine polystrata --profile 64k "$MODEL_Q" 2>&1)"
if run_llm serve --dry-run --engine polystrata --profile 64k "$MODEL_Q" >/dev/null 2>&1; then
    fail "polystrata profile without PolyStrata config fails"
else
    pass "polystrata profile without PolyStrata config fails"
fi

echo "== llama.cpp-only gating =="
out="$(run_llm serve --dry-run --all --engine polystrata 2>&1)"; rc=$?
check "router rejected for polystrata (rc 2)" "$([[ $rc -eq 2 ]] && echo 0 || echo 1)"
check_contains "router rejection message" "$out" "only supported with llama.cpp"
for opt in "--agent" "--ngl 50" "--device CUDA0" "--tools read_file" "--no-ui" "--models-max 2"; do
    # shellcheck disable=SC2086
    out="$(run_llm serve --dry-run --engine polystrata "$MODEL_Q" $opt 2>&1)"; rc=$?
    check "polystrata rejects $opt (rc 2)" "$([[ $rc -eq 2 ]] && echo 0 || echo 1)"
done
out="$(run_llm launch "$MODEL_Q@256k" --dry-run 2>&1)"; rc=$?
check "launch rejects polystrata profile" "$([[ $rc -ne 0 ]] && echo 0 || echo 1)"
check_contains "launch engine error" "$out" "only supports llama.cpp"

echo "== background start / status / stop (process group) =="
PORT="$("$PY" -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
out="$(run_llm serve --engine polystrata "$MODEL_Q" --background --host 127.0.0.1 --port "$PORT" 2>&1)"; rc=$?
check "polystrata background start succeeds" "$([[ $rc -eq 0 ]] && echo 0 || echo 1)"
check_contains "start reported ready" "$out" "Server is ready."
if [[ -f "$RUN_DIR/server.pid" ]]; then
    srv_pid="$(cat "$RUN_DIR/server.pid")"
else
    srv_pid=""
fi
check "server pid recorded" "$([[ -n "$srv_pid" ]] && echo 0 || echo 1)"
run_cfg="$RUN_DIR/strata-run-strata-inkling-iq3_s-$PORT.json"
check "run config exists" "$([[ -f "$run_cfg" ]] && echo 0 || echo 1)"
meta="$(cat "$RUN_DIR/server.meta" 2>/dev/null || true)"
check_contains "meta records polystrata engine" "$meta" "polystrata"
check_contains "meta URL uses port" "$meta" "127.0.0.1:$PORT"
status_out="$(run_llm serve status 2>&1)"
check_contains "status shows Engine: polystrata" "$status_out" "Engine: polystrata"
check_not_contains "status does not mislabel profile" "$status_out" "Profile: llama.cpp"
health="$(curl -fsS -m 3 "http://127.0.0.1:$PORT/health" 2>/dev/null || true)"
check_contains "fake Polystrata /health ok" "$health" '"ok"'
models="$(curl -fsS -m 3 "http://127.0.0.1:$PORT/v1/models" 2>/dev/null || true)"
check_contains "fake Polystrata /v1/models context" "$models" "131072"
fakeargs="$(cat "$FAKE_SERVER_ARGS_FILE" 2>/dev/null || true)"
check_contains "server got --engine strata" "$fakeargs" '"--engine"'
check_contains "server got override port" "$fakeargs" "\"$PORT\""
child_pid="$(cat "$FAKE_CHILD_PID_FILE" 2>/dev/null || true)"
check "child pid recorded" "$([[ -n "$child_pid" ]] && echo 0 || echo 1)"
out="$(run_llm serve stop 2>&1)"; rc=$?
check "polystrata stop succeeds" "$([[ $rc -eq 0 ]] && echo 0 || echo 1)"
sleep 0.4
if [[ -n "$srv_pid" ]]; then
    if kill -0 "$srv_pid" 2>/dev/null; then fail "server process stopped"; else pass "server process stopped"; fi
fi
if [[ -n "$child_pid" ]]; then
    if kill -0 "$child_pid" 2>/dev/null; then fail "engine child stopped with group"; else pass "engine child stopped with group"; fi
fi
check "pid file removed after stop" "$([[ ! -f "$RUN_DIR/server.pid" ]] && echo 0 || echo 1)"

echo
echo "$PASS passed, $FAIL failed"
(( FAIL == 0 ))
