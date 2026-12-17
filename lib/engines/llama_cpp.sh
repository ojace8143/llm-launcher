#!/usr/bin/env bash
# shellcheck disable=SC2034
# shellcheck disable=SC2178
# llama.cpp engine adapter (the default engine).

engine_llama_cpp_supports() {
    case "${1:-}" in
        router|agent|tools|mcp|sandbox|launch|bench|provider) return 0 ;;
        *) return 1 ;;
    esac
}

engine_llama_cpp_validate_profile() {
    validate_gpu_config
}

engine_llama_cpp_precheck() {
    if [[ ! -x "${LLAMA_SERVER_BIN:-}" ]]; then
        err "llama-server not found: ${LLAMA_SERVER_BIN:-unset}"
        err "Rebuild llama.cpp with ./setup.sh"
        return 1
    fi
    return 0
}

engine_llama_cpp_prepare_serve() {
    local args_var="$1" model_path="$2" model_id="$3"
    local -n _args_out="$args_var"
    build_server_args "$args_var" "$model_path"
    _args_out+=(--alias "$model_id")
    ENGINE_CMD="${LLAMA_SERVER_BIN:-}"
    ENGINE_CWD="${ENGINE_WORKSPACE:-$PWD}"
    ENGINE_USE_PROCESS_GROUP=0
    ENGINE_LOG_MODE="llama"
    ENGINE_INFO=""
}

engine_llama_cpp_prepare_router() {
    local args_var="$1" preset="$2" models_max="$3" memory_margin="$4"
    local -n _args_out="$args_var"
    _args_out+=(--host "${SERVER_HOST:-127.0.0.1}" --port "${SERVER_PORT:-9931}")
    [[ -n "${SERVER_API_KEY:-}" ]] && _args_out+=(--api-key "$SERVER_API_KEY")
    if [[ "${SERVER_AGENT:-false}" == "true" ]]; then
        _args_out+=(--agent)
    elif [[ -n "${SERVER_TOOLS:-}" ]]; then
        _args_out+=(--tools "$SERVER_TOOLS")
    fi
    [[ -n "${MCP_CONFIG:-}" ]] && _args_out+=(--mcp-servers-config "$MCP_CONFIG")
    _args_out+=(--models-preset "$preset" --models-max "$models_max" --models-autoload)
    (( memory_margin > 0 )) && _args_out+=(--models-memory-margin "$memory_margin")
    ENGINE_CMD="${LLAMA_SERVER_BIN:-}"
    ENGINE_CWD="${ENGINE_WORKSPACE:-$PWD}"
    ENGINE_USE_PROCESS_GROUP=0
    ENGINE_LOG_MODE="llama"
    ENGINE_INFO=""
}

engine_llama_cpp_pid_matches() {
    local pid="$1"
    [[ -r "/proc/$pid/cmdline" ]] || return 0
    local cmdline
    cmdline="$(tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null || true)"
    [[ "$cmdline" == *llama-server* ]]
}

engine_llama_cpp_health_url() {
    printf '%s/health\n' "$1"
}

engine_llama_cpp_log_mode() {
    printf 'llama\n'
}

engine_llama_cpp_stop_process() {
    engine_stop_pid_or_group 0 "${1:-}"
}
