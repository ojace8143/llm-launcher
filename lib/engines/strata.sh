#!/usr/bin/env bash
# shellcheck disable=SC2034
# Strata engine adapter.
# Supports Strata-engine model configs launched through the PolyStrata server
# wrapper (server.py --engine strata --config <config>), matching the way
# PolyStrata drives the Strata project's engine. A standalone Strata desktop
# install has no verified single-server CLI mapping yet; it is reported clearly
# rather than guessed.

engine_strata_supports() {
    case "${1:-}" in
        single|health|chat) return 0 ;;
        *) return 1 ;;
    esac
}

engine_strata_config_dir() {
    printf '%s\n' "${STRATA_CONFIG_DIR:-${POLYSTRATA_CONFIG_DIR:-${POLYSTRATA_HOME:-}/terminal}}"
}

engine_strata_config_path() {
    local cfg="" dirs=() d f name
    [[ -n "${STRATA_CONFIG_DIR:-}" ]] && dirs+=("$STRATA_CONFIG_DIR")
    [[ -n "${STRATA_HOME:-}" ]] && dirs+=("$STRATA_HOME/terminal" "$STRATA_HOME")
    [[ -n "${POLYSTRATA_CONFIG_DIR:-}" ]] && dirs+=("$POLYSTRATA_CONFIG_DIR")

    if [[ -n "${STRATA_CONFIG:-}" ]]; then
        cfg="$STRATA_CONFIG"
        if [[ "$cfg" != /* && ! -f "$cfg" ]]; then
            for d in "${dirs[@]}"; do
                [[ -f "$d/$cfg" ]] && { cfg="$d/$cfg"; break; }
            done
        fi
    elif [[ -n "${STRATA_MODEL:-}" ]]; then
        name="$STRATA_MODEL"
        for d in "${dirs[@]}"; do
            [[ -n "$d" ]] || continue
            if [[ -f "$d/strata-${name}.json" ]]; then
                cfg="$d/strata-${name}.json"
                break
            fi
            for f in "$d"/strata-*.json; do
                [[ -f "$f" ]] || continue
                if grep -qE "\"model_name\"[[:space:]]*:[[:space:]]*\"${name}\"" "$f" 2>/dev/null; then
                    cfg="$f"
                    break 2
                fi
            done
        done
    else
        err "Strata profile needs STRATA_MODEL or STRATA_CONFIG"
        return 1
    fi
    if [[ -z "$cfg" || ! -f "$cfg" ]]; then
        err "Strata config not found: ${cfg:-unset}"
        return 1
    fi
    printf '%s\n' "$cfg"
}

engine_strata_precheck() {
    local py="${POLYSTRATA_PYTHON:-}" server="${POLYSTRATA_SERVER:-}" cfg
    if [[ -z "$py" || ! -x "$py" ]]; then
        err "Strata engine launch needs PolyStrata's Python wrapper (POLYSTRATA_PYTHON is not executable: ${py:-unset})."
        err "A standalone Strata install is not wired in yet; install the model through PolyStrata or configure POLYSTRATA_PYTHON/POLYSTRATA_SERVER."
        return 1
    fi
    if [[ -z "$server" || ! -f "$server" ]]; then
        err "Strata engine launch needs PolyStrata's server wrapper: ${server:-unset} not found"
        return 1
    fi
    cfg="$(engine_strata_config_path)" || return 1
    if ! "$py" - "$cfg" "${STRATA_BIN:-}" <<'PY'
import json
import os
import sys

p = sys.argv[1]
strata_bin = sys.argv[2]
try:
    with open(p) as f:
        d = json.load(f)
except Exception as exc:
    print(f"cannot parse Strata config {p}: {exc}", file=sys.stderr)
    sys.exit(1)
exe = d.get("exe") or strata_bin
if not exe or not os.access(exe, os.X_OK):
    print(f"Strata engine executable not found: {exe!r} (config {p})", file=sys.stderr)
    sys.exit(1)
PY
    then
        err "Strata configuration check failed: $cfg"
        return 1
    fi
    return 0
}

engine_strata_validate_profile() {
    engine_strata_precheck || return 1
    if [[ "${PROFILE_CONTEXT_SET:-0}" == "1" || -n "${CLI_OVERRIDES[CONTEXT_SIZE]+x}" ]]; then
        if [[ ! "${CONTEXT_SIZE:-}" =~ ^[0-9]+$ ]] || (( CONTEXT_SIZE <= 0 )); then
            err "CONTEXT_SIZE must be a positive integer: ${CONTEXT_SIZE:-unset}"
            return 1
        fi
    fi
    if [[ "${PROFILE_REASONING_SET:-0}" == "1" && -n "${ENGINE_REASONING_EFFORT:-}" ]]; then
        if ! engine_polystrata_valid_effort "$ENGINE_REASONING_EFFORT"; then
            err "Invalid ENGINE_REASONING_EFFORT: $ENGINE_REASONING_EFFORT"
            return 1
        fi
    fi
    return 0
}

engine_strata_prepare_serve() {
    local args_var="$1" model_path="$2" model_id="$3"
    local -n _args_out="$args_var"
    local cfg run_cfg
    engine_strata_precheck || return 1
    cfg="$(engine_strata_config_path)" || return 1
    run_cfg="$(engine_polystrata_run_config_path "$cfg")" || return 1
    _args_out=("$POLYSTRATA_SERVER" --engine strata --config "$run_cfg" \
        --host "${SERVER_HOST:-127.0.0.1}" --port "${SERVER_PORT:-9931}")
    if [[ -n "${SERVER_API_KEY:-}" ]]; then
        _args_out+=(--api-key "$SERVER_API_KEY")
    else
        _args_out+=(--no-api-key)
    fi
    ENGINE_CMD="$POLYSTRATA_PYTHON"
    ENGINE_CWD="$POLYSTRATA_CONFIG_DIR"
    ENGINE_ENV=()
    ENGINE_USE_PROCESS_GROUP=1
    ENGINE_LOG_MODE="raw"
    ENGINE_INFO="$cfg"
    ENGINE_CONFIG="$run_cfg"
    return 0
}

engine_strata_pid_matches() {
    local pid="$1" cmdline
    [[ -r "/proc/$pid/cmdline" ]] || return 0
    cmdline="$(tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null || true)"
    [[ "$cmdline" == *"--config"* ]] || return 1
    if [[ -n "${POLYSTRATA_SERVER:-}" && "$cmdline" == *"$POLYSTRATA_SERVER"* ]]; then
        return 0
    fi
    [[ "$cmdline" == *"serve/server.py"* || "$cmdline" == *"server.py"* ]]
}

engine_strata_health_url() {
    printf '%s/health\n' "$1"
}

engine_strata_log_mode() {
    printf 'raw\n'
}

engine_strata_stop_process() {
    engine_stop_pid_or_group 1 "${1:-}"
}
