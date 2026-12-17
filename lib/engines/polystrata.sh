#!/usr/bin/env bash
# shellcheck disable=SC2034
# PolyStrata engine adapter.
# Runs PolyStrata's Python server wrapper around the model's PolyStrata config
# (terminal/strata-<name>.json). PolyStrata owns the engine binary, quant,
# expert placement and KV settings; the launcher supplies port/host/API key and
# optional context/reasoning overrides through a generated run config.

engine_polystrata_supports() {
    case "${1:-}" in
        single|health|chat) return 0 ;;
        *) return 1 ;;
    esac
}

engine_polystrata_config_dir() {
    printf '%s\n' "${POLYSTRATA_CONFIG_DIR:-${POLYSTRATA_HOME:-}/terminal}"
}

# Resolve POLYSTRATA_CONFIG or POLYSTRATA_MODEL to an existing config file.
engine_polystrata_config_path() {
    local cfg="" dir f
    dir="$(engine_polystrata_config_dir)"
    if [[ -n "${POLYSTRATA_CONFIG:-}" ]]; then
        cfg="$POLYSTRATA_CONFIG"
        if [[ "$cfg" != /* && ! -f "$cfg" && -f "$dir/$cfg" ]]; then
            cfg="$dir/$cfg"
        fi
    elif [[ -n "${POLYSTRATA_MODEL:-}" ]]; then
        cfg="$dir/strata-${POLYSTRATA_MODEL}.json"
        if [[ ! -f "$cfg" && -d "$dir" ]]; then
            # Also accept the model_name PolyStrata reports (e.g. inkling-2-mini-iq3_s).
            for f in "$dir"/strata-*.json; do
                [[ -f "$f" ]] || continue
                if grep -qE "\"model_name\"[[:space:]]*:[[:space:]]*\"${POLYSTRATA_MODEL}\"" "$f" 2>/dev/null; then
                    cfg="$f"
                    break
                fi
            done
        fi
    else
        err "PolyStrata profile needs POLYSTRATA_MODEL or POLYSTRATA_CONFIG"
        return 1
    fi
    if [[ ! -f "$cfg" ]]; then
        err "PolyStrata config not found: $cfg"
        return 1
    fi
    printf '%s\n' "$cfg"
}

# Validate an ENGINE_REASONING_EFFORT value. PolyStrata names or 0.0-0.99.
engine_polystrata_valid_effort() {
    case "${1:-}" in
        none|minimal|low|medium|high|xhigh|max) return 0 ;;
    esac
    [[ "${1:-}" =~ ^[0-9]+([.][0-9]+)?$ ]] || return 1
    awk -v v="${1:-}" 'BEGIN { exit !(v + 0 >= 0 && v + 0 <= 0.99) }'
}

engine_polystrata_precheck() {
    local py="$POLYSTRATA_PYTHON" server="$POLYSTRATA_SERVER" cfg
    if [[ -z "$py" || ! -x "$py" ]]; then
        err "PolyStrata Python not found: ${py:-unset}"
        err "Install PolyStrata and set POLYSTRATA_PYTHON to its venv python."
        return 1
    fi
    if [[ -z "$server" || ! -f "$server" ]]; then
        err "PolyStrata server not found: ${server:-unset}"
        return 1
    fi
    cfg="$(engine_polystrata_config_path)" || return 1
    if ! "$py" - "$cfg" <<'PY'
import json
import os
import sys

p = sys.argv[1]
try:
    with open(p) as f:
        d = json.load(f)
except Exception as exc:
    print(f"cannot parse PolyStrata config {p}: {exc}", file=sys.stderr)
    sys.exit(1)
exe = d.get("exe")
if not exe or not os.access(exe, os.X_OK):
    print(f"PolyStrata engine executable not found: {exe!r} (config {p})", file=sys.stderr)
    sys.exit(1)
PY
    then
        err "PolyStrata configuration check failed: $cfg"
        return 1
    fi
    return 0
}

engine_polystrata_validate_profile() {
    engine_polystrata_precheck || return 1
    if [[ "${PROFILE_CONTEXT_SET:-0}" == "1" || -n "${CLI_OVERRIDES[CONTEXT_SIZE]+x}" ]]; then
        if [[ ! "${CONTEXT_SIZE:-}" =~ ^[0-9]+$ ]] || (( CONTEXT_SIZE <= 0 )); then
            err "CONTEXT_SIZE must be a positive integer: ${CONTEXT_SIZE:-unset}"
            return 1
        fi
    fi
    if [[ "${PROFILE_REASONING_SET:-0}" == "1" && -n "${ENGINE_REASONING_EFFORT:-}" ]]; then
        if ! engine_polystrata_valid_effort "$ENGINE_REASONING_EFFORT"; then
            err "Invalid ENGINE_REASONING_EFFORT: $ENGINE_REASONING_EFFORT"
            err "Use none, minimal, low, medium, high, xhigh, max, or a number 0.0-0.99"
            return 1
        fi
    fi
    return 0
}

# Write a run-config copy when the profile overrides context or reasoning effort.
# Prints the path to use (the source config when no override applies).
engine_polystrata_run_config_path() {
    local src="$1" ctx_flag=0 ctx="${CONTEXT_SIZE:-}" effort="${ENGINE_REASONING_EFFORT:-}"
    local need=0 run_dir base dst py
    if [[ "${PROFILE_CONTEXT_SET:-0}" == "1" || -n "${CLI_OVERRIDES[CONTEXT_SIZE]+x}" ]]; then
        need=1
        ctx_flag=1
    fi
    if [[ "${PROFILE_REASONING_SET:-0}" == "1" && -n "$effort" ]]; then
        need=1
    fi
    if (( ! need )); then
        printf '%s\n' "$src"
        return 0
    fi
    if (( ctx_flag )) && { [[ ! "$ctx" =~ ^[0-9]+$ ]] || (( ctx <= 0 )); }; then
        err "CONTEXT_SIZE must be a positive integer: $ctx"
        return 1
    fi
    if [[ "${PROFILE_REASONING_SET:-0}" == "1" && -n "$effort" ]]; then
        engine_polystrata_valid_effort "$effort" || {
            err "Invalid ENGINE_REASONING_EFFORT: $effort"
            return 1
        }
    fi
    run_dir="${RUN_DIR:-$LLM_HOME/run}"
    base="$(basename "$src" .json)"
    dst="$run_dir/strata-run-${base}-${SERVER_PORT:-9931}.json"
    if [[ "${ENGINE_DRY_RUN:-0}" == "1" ]]; then
        printf '%s\n' "$dst"
        return 0
    fi
    mkdir -p "$run_dir" || return 1
    py="$(_engine_python)" || return 1
    if ! "$py" - "$src" "$dst" "$ctx_flag" "$ctx" "$effort" <<'PY'
import json
import sys

src, dst, ctx_flag, ctx, effort = sys.argv[1:6]
with open(src) as f:
    data = json.load(f)
args = data.get("args")
if not isinstance(args, list):
    args = []
    data["args"] = args
if ctx_flag == "1":
    value = str(int(ctx))
    found = False
    for i, a in enumerate(args):
        if a == "--max-context" and i + 1 < len(args):
            args[i + 1] = value
            found = True
            break
        if isinstance(a, str) and a.startswith("--max-context="):
            args[i] = "--max-context=" + value
            found = True
            break
    if not found:
        args.extend(["--max-context", value])
if effort:
    mapping = {
        "none": 0.0,
        "minimal": 0.1,
        "low": 0.2,
        "medium": 0.4,
        "high": 0.9,
        "xhigh": 0.99,
        "max": 0.99,
    }
    key = effort.strip().lower()
    if key in mapping:
        val = mapping[key]
    else:
        val = float(effort)
    if not (0.0 <= val <= 0.99):
        print("ENGINE_REASONING_EFFORT must be 0.0-0.99", file=sys.stderr)
        sys.exit(1)
    data["reasoning_effort"] = val
with open(dst, "w") as f:
    json.dump(data, f, indent=4)
PY
    then
        err "PolyStrata run-config update failed for $src"
        return 1
    fi
    printf '%s\n' "$dst"
}

engine_polystrata_prepare_serve() {
    local args_var="$1" model_path="$2" model_id="$3"
    local -n _args_out="$args_var"
    local cfg run_cfg
    engine_polystrata_precheck || return 1
    cfg="$(engine_polystrata_config_path)" || return 1
    run_cfg="$(engine_polystrata_run_config_path "$cfg")" || return 1
    _args_out=("$POLYSTRATA_SERVER" --engine strata --config "$run_cfg" \
        --host "${SERVER_HOST:-127.0.0.1}" --port "${SERVER_PORT:-9931}")
    if [[ -n "${SERVER_API_KEY:-}" ]]; then
        _args_out+=(--api-key "$SERVER_API_KEY")
    else
        _args_out+=(--no-api-key)
    fi
    ENGINE_CMD="$POLYSTRATA_PYTHON"
    ENGINE_CWD="$(engine_polystrata_config_dir)"
    ENGINE_ENV=()
    ENGINE_USE_PROCESS_GROUP=1
    ENGINE_LOG_MODE="raw"
    ENGINE_INFO="$cfg"
    ENGINE_CONFIG="$run_cfg"
    return 0
}

engine_polystrata_pid_matches() {
    local pid="$1" cmdline
    [[ -r "/proc/$pid/cmdline" ]] || return 0
    cmdline="$(tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null || true)"
    [[ "$cmdline" == *"--config"* ]] || return 1
    if [[ -n "${POLYSTRATA_SERVER:-}" && "$cmdline" == *"$POLYSTRATA_SERVER"* ]]; then
        return 0
    fi
    [[ "$cmdline" == *"serve/server.py"* || "$cmdline" == *"server.py"* ]]
}

engine_polystrata_health_url() {
    printf '%s/health\n' "$1"
}

engine_polystrata_log_mode() {
    printf 'raw\n'
}

engine_polystrata_stop_process() {
    engine_stop_pid_or_group 1 "${1:-}"
}
