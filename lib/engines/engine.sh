#!/usr/bin/env bash
# shellcheck disable=SC2034
# Engine adapter dispatch for llm-launcher. Sourced after config/config.sh.
# Engine-specific adapters live beside this file and expose engine_<key>_*
# functions. The public wrappers below are what commands should call.

engine_valid_list() {
    printf '%s\n' "llama.cpp strata polystrata"
}

# Canonical engine name from user/config input.
engine_normalize() {
    local raw="${1:-}" lower
    [[ -n "$raw" ]] || return 1
    lower="$(printf '%s' "$raw" | tr '[:upper:]' '[:lower:]')"
    case "$lower" in
        llama.cpp|llama|llamacpp|llama_cpp) printf 'llama.cpp\n' ;;
        strata|strata-engine|strata_engine) printf 'strata\n' ;;
        polystrata|poly|poly-strata|poly_strata) printf 'polystrata\n' ;;
        *) return 1 ;;
    esac
}

# Function-name-safe key for an engine.
engine_key() {
    local engine
    engine="$(engine_normalize "${1:-}")" || return 1
    case "$engine" in
        llama.cpp)  printf 'llama_cpp\n' ;;
        strata)     printf 'strata\n' ;;
        polystrata) printf 'polystrata\n' ;;
    esac
}

# Profile variant suffix used to opt into an engine: <model>.<name>.sh
engine_variant_name() {
    local engine
    engine="$(engine_normalize "${1:-}")" || return 1
    case "$engine" in
        llama.cpp)  printf 'llamacpp\n' ;;
        strata)     printf 'strata\n' ;;
        polystrata) printf 'polystrata\n' ;;
    esac
}

# Resolve the effective engine: CLI > profile > DEFAULT_ENGINE > llama.cpp.
engine_resolve() {
    local cli="${1:-}" profile_engine="${2:-}" chosen
    chosen="${cli:-${profile_engine:-${DEFAULT_ENGINE:-llama.cpp}}}"
    [[ -n "$chosen" ]] || chosen="llama.cpp"
    if ! engine_normalize "$chosen"; then
        err "Unknown engine: $chosen (valid: llama.cpp, strata, polystrata)"
        return 2
    fi
}

engine_call() {
    local engine="$1" suffix="$2" key fn
    shift 2
    key="$(engine_key "$engine")" || return 1
    fn="engine_${key}_${suffix}"
    if ! declare -F "$fn" >/dev/null 2>&1; then
        err "Engine $engine does not implement $suffix"
        return 1
    fi
    "$fn" "$@"
}

engine_supports() {
    local engine="$1" feature="$2" key fn
    key="$(engine_key "$engine")" || return 1
    fn="engine_${key}_supports"
    declare -F "$fn" >/dev/null 2>&1 || return 1
    "$fn" "$feature"
}

engine_validate_profile() {
    engine_call "$1" validate_profile "${2:-}" "${3:-}"
}

engine_precheck() {
    engine_call "$1" precheck
}

# Prepare argv/command/environment for single-model serve. Sets:
#   ENGINE_CMD, ENGINE_CWD, ENGINE_ENV (array), ENGINE_USE_PROCESS_GROUP,
#   ENGINE_LOG_MODE, ENGINE_INFO, ENGINE_CONFIG
# and fills ARGS_VAR with engine arguments.
engine_prepare_serve() {
    local engine="$1"
    shift
    ENGINE_CMD=""
    ENGINE_CWD="$PWD"
    ENGINE_ENV=()
    ENGINE_USE_PROCESS_GROUP=0
    ENGINE_LOG_MODE="raw"
    ENGINE_INFO=""
    ENGINE_CONFIG=""
    engine_call "$engine" prepare_serve "$@"
}

# Prepare argv for router mode. Fills ARGS_VAR and the ENGINE_* globals.
engine_prepare_router() {
    local engine="$1"
    shift
    ENGINE_CMD=""
    ENGINE_CWD="$PWD"
    ENGINE_ENV=()
    ENGINE_USE_PROCESS_GROUP=0
    ENGINE_LOG_MODE="llama"
    ENGINE_INFO=""
    ENGINE_CONFIG=""
    engine_call "$engine" prepare_router "$@"
}

engine_pid_matches() {
    engine_call "$1" pid_matches "${2:-}"
}

engine_health_url() {
    local engine="$1" url="$2" key fn
    key="$(engine_key "$engine" 2>/dev/null || true)"
    if [[ -n "$key" ]]; then
        fn="engine_${key}_health_url"
        if declare -F "$fn" >/dev/null 2>&1; then
            "$fn" "$url"
            return $?
        fi
    fi
    printf '%s/health\n' "$url"
}

engine_log_mode() {
    local engine="$1" key fn
    key="$(engine_key "$engine" 2>/dev/null || true)"
    if [[ -n "$key" ]]; then
        fn="engine_${key}_log_mode"
        if declare -F "$fn" >/dev/null 2>&1; then
            "$fn"
            return $?
        fi
    fi
    printf 'raw\n'
}

engine_stop_process() {
    engine_call "$1" stop_process "${2:-}"
}

# Python interpreter for engine run-config handling (system python3 preferred,
# then an engine venv python).
_engine_python() {
    if have_cmd python3; then
        command -v python3
        return 0
    fi
    if [[ -n "${POLYSTRATA_PYTHON:-}" && -x "$POLYSTRATA_PYTHON" ]]; then
        printf '%s\n' "$POLYSTRATA_PYTHON"
        return 0
    fi
    err "python3 is required for engine run-config handling"
    return 1
}

# Shared stop helper for adapters. USE_GROUP=1 sends signals to the process
# group whose leader is PID (process started under setsid).
engine_stop_pid_or_group() {
    local use_group="$1" pid="$2" i sent=0
    [[ "$pid" =~ ^[0-9]+$ ]] || return 0

    if (( use_group )); then
        if kill -TERM -- "-$pid" 2>/dev/null; then
            sent=1
            for (( i = 0; i < 60; i++ )); do
                kill -0 -- "-$pid" 2>/dev/null || return 0
                sleep 0.5
            done
        fi
    fi
    if (( ! sent )); then
        kill -TERM "$pid" 2>/dev/null || return 0
        for (( i = 0; i < 60; i++ )); do
            kill -0 "$pid" 2>/dev/null || return 0
            sleep 0.5
        done
    fi
    warn "Server did not stop; sending SIGKILL"
    if (( use_group )); then
        kill -KILL -- "-$pid" 2>/dev/null || kill -9 "$pid" 2>/dev/null || true
    else
        kill -9 "$pid" 2>/dev/null || true
    fi
    return 0
}
