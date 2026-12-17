#!/usr/bin/env bash
# `llm serve` — run llama-server with the configured model and GPU settings.

server_pid_file() { printf '%s/server.pid\n' "${RUN_DIR:-$LLM_HOME/run}"; }
server_meta_file() { printf '%s/server.meta\n' "${RUN_DIR:-$LLM_HOME/run}"; }
server_preset_file() { printf '%s/models.ini\n' "${RUN_DIR:-$LLM_HOME/run}"; }
server_log_file() { printf '%s/server.log\n' "${LOG_DIR:-$LLM_HOME/logs}"; }
server_raw_log_file() { printf '%s/server.raw.log\n' "${LOG_DIR:-$LLM_HOME/logs}"; }
server_fifo_file() { printf '%s/server.log.fifo\n' "${RUN_DIR:-$LLM_HOME/run}"; }

server_running() {
    local pidfile
    pidfile="$(server_pid_file)"
    [[ -f "$pidfile" ]] || return 1
    local pid
    pid="$(cat "$pidfile" 2>/dev/null || true)"
    [[ "$pid" =~ ^[0-9]+$ ]] || return 1
    kill -0 "$pid" 2>/dev/null || return 1
    local engine="llama.cpp"
    if read_server_meta 2>/dev/null; then
        engine="${META_ENGINE:-llama.cpp}"
    fi
    engine_pid_matches "$engine" "$pid"
}

server_url() {
    local host="${SERVER_HOST:-127.0.0.1}"
    case "$host" in
        0.0.0.0|"") host="127.0.0.1" ;;
        ::|"[::]"|::1) host="[::1]" ;;
    esac
    printf 'http://%s:%s' "$host" "${SERVER_PORT:-9931}"
}

is_loopback() {
    case "${1:-}" in
        127.0.0.1|localhost|::1|"[::1]") return 0 ;;
        *) return 1 ;;
    esac
}

# Host to probe for a local port check when the bind address is a wildcard.
probe_host() {
    case "${1:-}" in
        0.0.0.0|"") printf '127.0.0.1\n' ;;
        ::|"[::]"|::1) printf '[::1]\n' ;;
        *) printf '%s\n' "$1" ;;
    esac
}

port_in_use() {
    local port="$1" host="${2:-127.0.0.1}"
    if have_cmd ss; then
        ss -H -ltn 2>/dev/null |
            awk -v port="$port" '
                {
                    n = split($4, parts, ":")
                    if (parts[n] == port) found = 1
                }
                END { exit !found }
            '
        return $?
    fi
    if have_cmd lsof; then
        lsof -nP -iTCP:"$port" -sTCP:LISTEN >/dev/null 2>&1
        return $?
    fi
    (exec 3<>"/dev/tcp/$host/$port") >/dev/null 2>&1
}

wait_for_server() {
    local url="$1" pid="${2:-}" engine="${3:-llama.cpp}" attempts
    if ! have_cmd curl; then
        err "curl is required to check server readiness"
        return 1
    fi
    local health_url
    health_url="$(engine_health_url "$engine" "$url")"
    local timeout="${SERVER_START_TIMEOUT:-180}"
    [[ "$timeout" =~ ^[0-9]+$ ]] || timeout=180
    attempts=$(( (timeout + 1) * 2 ))
    local i
    for (( i = 0; i < attempts; i++ )); do
        if curl -fsS --max-time 2 "$health_url" >/dev/null 2>&1; then
            return 0
        fi
        if [[ -n "$pid" ]] && ! kill -0 "$pid" 2>/dev/null; then
            return 1
        fi
        sleep 0.5
    done
    return 1
}

write_server_meta() {
    local mode="$1" port="$2" model="$3" url="$4" logfile="$5" rawlog="$6"
    local profile="${7:-}" engine="${8:-llama.cpp}"
    [[ -n "$profile" ]] || profile="-"
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$mode" "$port" "$model" "$url" "$logfile" "$rawlog" "$profile" "$engine" \
        >"$(server_meta_file)"
}

read_server_meta() {
    META_MODE=""
    META_PORT=""
    META_MODEL=""
    META_URL=""
    META_LOG=""
    META_LOG_RAW=""
    META_PROFILE=""
    META_ENGINE=""
    local metafile
    metafile="$(server_meta_file)"
    [[ -f "$metafile" ]] || return 1
    IFS=$'\t' read -r META_MODE META_PORT META_MODEL META_URL META_LOG META_LOG_RAW \
        META_PROFILE META_ENGINE <"$metafile" || true
    [[ "${META_PROFILE:-}" == "-" ]] && META_PROFILE=""
    [[ -n "${META_ENGINE:-}" ]] || META_ENGINE="llama.cpp"
    if [[ -z "${META_LOG_RAW:-}" && -n "${META_LOG:-}" ]]; then
        META_LOG_RAW="${META_LOG%.log}.raw.log"
    fi
    return 0
}

clear_server_state() {
    rm -f "$(server_pid_file)" "$(server_meta_file)" "$(server_fifo_file)"
}

cmd_serve() {
    local sub="${1:-run}"
    case "$sub" in
        stop) cmd_serve_stop; return $? ;;
        status) cmd_serve_status; return $? ;;
        logs) shift; cmd_serve_logs "$@"; return $? ;;
        restart)
            cmd_serve_stop
            shift
            cmd_serve_run "$@"
            return $?
            ;;
        run) shift; cmd_serve_run "$@" ;;
        -h|--help) help_serve ;;
        *) cmd_serve_run "$@" ;;
    esac
}

# Internal: build and run the server.
cmd_serve_run() {
    local background=0 open_browser=0 no_ui=0 dry_run=0
    local router=0 no_tools=0 raw=0
    local model_query=""
    local tools_override="" agent_mode="" key_override="" host_override=""
    local port_override="" workspace="${AGENT_WORKSPACE:-$PWD}"
    local sandbox="" mcp_override="" alias_override=""
    local profile_override="" engine_arg=""
    local flag_models_max=0 flag_memory_margin=0
    local models_max="${SERVER_MODELS_MAX:-1}"
    local memory_margin="${SERVER_MEMORY_MARGIN:-0}"

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --background|-b) background=1 ;;
            --open) open_browser=1 ;;
            --no-open) open_browser=0 ;;
            --no-ui|--no-webui) no_ui=1 ;;
            --dry-run) dry_run=1 ;;
            --raw) raw=1 ;;
            --all|--router) router=1 ;;
            --no-tools) no_tools=1; tools_override=""; agent_mode="false" ;;
            --agent) agent_mode="true" ;;
            --tools)
                [[ $# -ge 2 ]] || { err "--tools requires a value"; return 2; }
                tools_override="$2"; agent_mode="false"; shift ;;
            --sandbox)
                [[ $# -ge 2 ]] || { err "--sandbox requires a value"; return 2; }
                sandbox="$2"; shift ;;
            --mcp)
                [[ $# -ge 2 ]] || { err "--mcp requires a value"; return 2; }
                mcp_override="$2"; shift ;;
            --model)
                [[ $# -ge 2 ]] || { err "--model requires a value"; return 2; }
                model_query="$2"; shift ;;
            --alias)
                [[ $# -ge 2 ]] || { err "--alias requires a value"; return 2; }
                alias_override="$2"; shift ;;
            --profile)
                [[ $# -ge 2 ]] || { err "--profile requires a value"; return 2; }
                profile_override="$2"; shift ;;
            --profile=*)
                profile_override="${1#*=}" ;;
            --engine)
                [[ $# -ge 2 ]] || { err "--engine requires a value"; return 2; }
                engine_arg="$2"; shift ;;
            --engine=*)
                engine_arg="${1#*=}" ;;
            --models-max)
                [[ $# -ge 2 ]] || { err "$1 requires a value"; return 2; }
                models_max="$2"; flag_models_max=1; shift ;;
            --memory-margin)
                [[ $# -ge 2 ]] || { err "$1 requires a value"; return 2; }
                memory_margin="$2"; flag_memory_margin=1; shift ;;
            --workspace)
                [[ $# -ge 2 ]] || { err "--workspace requires a value"; return 2; }
                workspace="$2"; shift ;;
            --host)
                [[ $# -ge 2 ]] || { err "--host requires a value"; return 2; }
                host_override="$2"; shift ;;
            --port)
                [[ $# -ge 2 ]] || { err "--port requires a value"; return 2; }
                port_override="$2"; shift ;;
            --api-key)
                [[ $# -ge 2 ]] || { err "--api-key requires a value"; return 2; }
                key_override="$2"; shift ;;
            -c|--ctx|--context)
                [[ $# -ge 2 ]] || { err "$1 requires a value"; return 2; }
                CONTEXT_SIZE="$2"; CLI_OVERRIDES[CONTEXT_SIZE]="$2"; shift ;;
            --ngl|--gpu-layers)
                [[ $# -ge 2 ]] || { err "$1 requires a value"; return 2; }
                NGL="$2"; CLI_OVERRIDES[NGL]="$2"; shift ;;
            --device)
                [[ $# -ge 2 ]] || { err "$1 requires a value"; return 2; }
                DEVICE="$2"; CLI_OVERRIDES[DEVICE]="$2"; shift ;;
            --split-mode)
                [[ $# -ge 2 ]] || { err "$1 requires a value"; return 2; }
                SPLIT_MODE="$2"; CLI_OVERRIDES[SPLIT_MODE]="$2"; shift ;;
            --tensor-split)
                [[ $# -ge 2 ]] || { err "$1 requires a value"; return 2; }
                TENSOR_SPLIT="$2"; CLI_OVERRIDES[TENSOR_SPLIT]="$2"; shift ;;
            --parallel)
                [[ $# -ge 2 ]] || { err "$1 requires a value"; return 2; }
                PARALLEL="$2"; CLI_OVERRIDES[PARALLEL]="$2"; shift ;;
            --no-memory) MEMORY_ENABLED="false" ;;
            -h|--help) help_serve; return 0 ;;
            -*) err "Unknown serve option: $1"; return 2 ;;
            *)
                if [[ -n "$model_query" ]]; then
                    err "Unexpected argument: $1"
                    return 2
                fi
                model_query="$1"
                ;;
        esac
        shift
    done

    [[ -n "$host_override" ]] && SERVER_HOST="$host_override"
    [[ -n "$port_override" ]] && SERVER_PORT="$port_override"
    [[ -n "$key_override" ]] && SERVER_API_KEY="$key_override"
    [[ -n "$tools_override" ]] && SERVER_TOOLS="$tools_override"
    [[ -n "$agent_mode" ]] && SERVER_AGENT="$agent_mode"
    [[ -n "$mcp_override" ]] && MCP_CONFIG="$mcp_override"
    if (( no_tools )); then
        SERVER_TOOLS=""
        SERVER_AGENT="false"
    fi

    local engine_arg_canon="" effective_engine=""
    if [[ -n "$engine_arg" ]]; then
        engine_arg_canon="$(engine_normalize "$engine_arg")" || {
            err "Unknown engine: $engine_arg (valid: llama.cpp, strata, polystrata)"
            return 2
        }
    fi

    if (( router )); then
        if [[ -n "$model_query" ]]; then
            err "--all cannot be combined with a model name"
            return 2
        fi
        if [[ -n "$alias_override" ]]; then
            err "--alias only applies to single-model mode; use 'llm models alias' for router mode"
            return 2
        fi
        if [[ -n "$profile_override" ]]; then
            err "--profile only applies to single-model mode; router mode exposes every profile"
            return 2
        fi
        effective_engine="$(engine_resolve "$engine_arg_canon" "")" || return 2
        if ! engine_supports "$effective_engine" router; then
            err "Router mode (--all) is only supported with llama.cpp."
            return 2
        fi
    else
        [[ -n "$model_query" ]] || model_query="${DEFAULT_MODEL:-}"
        if [[ -z "$model_query" ]]; then
            err "No model selected. Set DEFAULT_MODEL or pass --model."
            return 1
        fi
    fi

    local resolved="" model_id="" model_desc=""
    if (( ! router )); then
        local query variant selection
        selection="$(resolve_profile_selection "$model_query" "$profile_override")" || return 1
        IFS=$'\t' read -r query variant <<<"$selection"
        if [[ -z "$query" ]]; then
            err "No model selected. Set DEFAULT_MODEL or pass --model."
            return 1
        fi

        resolved="$(resolve_model_or_alias "$query")" || {
            err "Model not found: $query"
            return 1
        }
        [[ -n "$resolved" ]] || return 1
        resolved="$(absolute_model_path "$resolved")" || {
            err "Unable to resolve model path: $resolved"
            return 1
        }

        local requested_variant="$variant"
        if [[ -n "$engine_arg_canon" && -z "$requested_variant" ]]; then
            local engine_variant
            engine_variant="$(engine_variant_name "$engine_arg_canon")"
            if [[ -f "$(profile_path "$resolved" "$engine_variant")" ]]; then
                requested_variant="$engine_variant"
            else
                local -a engine_variants=()
                mapfile -t engine_variants < <(profile_variants_for_engine "$resolved" "$engine_arg_canon")
                if (( ${#engine_variants[@]} == 1 )); then
                    requested_variant="${engine_variants[0]}"
                elif (( ${#engine_variants[@]} > 1 )); then
                    local -a default_variants=()
                    local _ev _is_default
                    for _ev in "${engine_variants[@]}"; do
                        _is_default="$(
                            unset ENGINE ENGINE_DEFAULT
                            load_profile "$resolved" "$_ev"
                            printf '%s\n' "${ENGINE_DEFAULT:-0}"
                        )"
                        [[ "$_is_default" == "1" || "$_is_default" == "true" ]] && default_variants+=("$_ev")
                    done
                    if (( ${#default_variants[@]} == 1 )); then
                        requested_variant="${default_variants[0]}"
                    else
                        err "Multiple profiles use engine $engine_arg_canon for ${resolved##*/}; pass --profile or @<variant>:"
                        for _ev in "${engine_variants[@]}"; do
                            err "  $_ev"
                        done
                        return 2
                    fi
                fi
            fi
        fi
        PROFILE_VARIANT="$(select_profile_variant "$resolved" "$requested_variant")" || return 1
        load_profile "$resolved"
        effective_engine="$(engine_resolve "$engine_arg_canon" "${ENGINE:-}")" || return 2
        if [[ -n "$engine_arg_canon" && "$effective_engine" != "$engine_arg_canon" ]]; then
            err "Profile for ${resolved##*/} uses engine '$effective_engine', not '$engine_arg_canon'."
            err "Create config/profiles/<model>.$(engine_variant_name "$engine_arg_canon").sh or use --engine $effective_engine."
            return 1
        fi
        apply_cli_overrides
        [[ -n "$host_override" ]] && SERVER_HOST="$host_override"
        [[ -n "$port_override" ]] && SERVER_PORT="$port_override"
        [[ -n "$key_override" ]] && SERVER_API_KEY="$key_override"
        [[ -n "$tools_override" ]] && SERVER_TOOLS="$tools_override"
        [[ -n "$agent_mode" ]] && SERVER_AGENT="$agent_mode"
        [[ -n "$mcp_override" ]] && MCP_CONFIG="$mcp_override"
        if (( no_tools )); then
            SERVER_TOOLS=""
            SERVER_AGENT="false"
        fi
        engine_validate_profile "$effective_engine" "$resolved" "$PROFILE_VARIANT" || return 1

        model_id="${alias_override:-$(alias_for_model "$resolved")}"
        if [[ -n "$alias_override" ]] && ! _alias_valid "$alias_override"; then
            err "Invalid alias '$alias_override' (use letters, numbers, dot, underscore, or dash)"
            return 2
        fi
        # An explicit --alias is used verbatim; otherwise the variant becomes
        # part of the model ID (bonsai -> bonsai.92k).
        if [[ -z "$alias_override" && -n "$PROFILE_VARIANT" ]]; then
            model_id="$model_id.$PROFILE_VARIANT"
        fi
        model_desc="$model_id ($resolved)"
    else
        engine_validate_profile "$effective_engine" "" "" || return 1
        validate_aliases || return 1
        local model_count
        model_count="$(list_models | wc -l | tr -d ' ')"
        if (( model_count == 0 )); then
            err "No .gguf models found in ${MODEL_DIR:-models}"
            return 1
        fi
        model_desc="${model_count} model(s)"
        if [[ "${SERVER_AGENT:-false}" == "true" || -n "${SERVER_TOOLS:-}" ]]; then
            warn "llama-server built-in tools are enabled."
            warn "OpenCode supplies its own tools; use --no-tools to avoid duplicate tool layers."
        fi
    fi

    if [[ -n "$sandbox" ]]; then
        case "$sandbox" in
            docker:*|podman:*|docker-container:*|podman-container:*|ssh:*) ;;
            *) sandbox="docker:$sandbox" ;;
        esac
    fi

    if [[ "$effective_engine" != "llama.cpp" ]]; then
        if [[ "${SERVER_AGENT:-false}" == "true" || -n "${SERVER_TOOLS:-}" || -n "${MCP_CONFIG:-}" ]]; then
            err "Agent/tools/MCP options are only supported with llama.cpp (engine: $effective_engine)."
            return 2
        fi
        if [[ -n "$sandbox" ]]; then
            err "--sandbox is only supported with llama.cpp (engine: $effective_engine)."
            return 2
        fi
        if (( no_ui )); then
            err "--no-ui is only supported with llama.cpp (engine: $effective_engine)."
            return 2
        fi
        if (( flag_models_max )); then
            err "--models-max is only supported with llama.cpp (engine: $effective_engine)."
            return 2
        fi
        if (( flag_memory_margin )); then
            err "--memory-margin is only supported with llama.cpp (engine: $effective_engine)."
            return 2
        fi
        local _llama_key _llama_opt
        for _llama_key in NGL DEVICE SPLIT_MODE TENSOR_SPLIT PARALLEL; do
            [[ -n "${CLI_OVERRIDES[$_llama_key]+x}" ]] || continue
            case "$_llama_key" in
                NGL) _llama_opt="--ngl" ;;
                DEVICE) _llama_opt="--device" ;;
                SPLIT_MODE) _llama_opt="--split-mode" ;;
                TENSOR_SPLIT) _llama_opt="--tensor-split" ;;
                PARALLEL) _llama_opt="--parallel" ;;
            esac
            err "$_llama_opt is only supported with llama.cpp (engine: $effective_engine)."
            return 2
        done
    fi

    if [[ ! "${SERVER_PORT:-}" =~ ^[0-9]+$ ]] ||
        (( SERVER_PORT < 1 || SERVER_PORT > 65535 )); then
        err "Invalid SERVER_PORT: ${SERVER_PORT:-unset}"
        return 1
    fi
    if ! is_loopback "$SERVER_HOST" && [[ -z "$SERVER_API_KEY" ]]; then
        err "SERVER_HOST=$SERVER_HOST is not loopback; set SERVER_API_KEY first."
        return 1
    fi
    if ! engine_precheck "$effective_engine"; then
        return 1
    fi
    if [[ -n "$MCP_CONFIG" && ! -f "$MCP_CONFIG" ]]; then
        err "MCP config not found: $MCP_CONFIG"
        return 1
    fi
    if [[ ! -d "$workspace" ]]; then
        err "Workspace does not exist: $workspace"
        return 1
    fi
    if [[ ! "$models_max" =~ ^[0-9]+$ ]]; then
        err "--models-max must be a non-negative number"
        return 2
    fi
    if [[ ! "$memory_margin" =~ ^[0-9]+$ ]]; then
        err "--memory-margin must be a non-negative number"
        return 2
    fi

    local url pidfile metafile logfile rawlog fifo preset_path
    url="$(server_url)"
    pidfile="$(server_pid_file)"
    metafile="$(server_meta_file)"
    logfile="$(server_log_file)"
    rawlog="$(server_raw_log_file)"
    fifo="$(server_fifo_file)"
    preset_path="$(server_preset_file)"

    local -a args=()
    # shellcheck disable=SC2034  # read by engine adapters
    ENGINE_WORKSPACE="$workspace"
    # shellcheck disable=SC2034
    ENGINE_DRY_RUN="$dry_run"
    if (( router )); then
        engine_prepare_router "$effective_engine" args "$preset_path" "$models_max" "$memory_margin" || return 1
    else
        engine_prepare_serve "$effective_engine" args "$resolved" "$model_id" || return 1
    fi
    if [[ "$effective_engine" == "llama.cpp" ]]; then
        (( no_ui )) && args+=(--no-webui)
        [[ -n "$sandbox" ]] && args+=(--tools-runtime "$sandbox")
    fi

    if (( dry_run )); then
        if (( router )); then
            local preview
            preview="$(mktemp "${TMPDIR:-/tmp}/llm-preset.XXXXXX")" || return 1
            if ! write_router_preset "$preview"; then
                rm -f "$preview"
                return 1
            fi
            printf '# Router preset (%s):\n' "$preset_path"
            cat "$preview"
            printf '\n'
            rm -f "$preview"
        fi
        printf 'cd %q && ' "${ENGINE_CWD:-$workspace}"
        if (( ${#ENGINE_ENV[@]} > 0 )); then
            print_argv env "${ENGINE_ENV[@]}" "$ENGINE_CMD" "${args[@]}"
        else
            print_argv "$ENGINE_CMD" "${args[@]}"
        fi
        return 0
    fi

    mkdir -p "${RUN_DIR:-$LLM_HOME/run}" "${LOG_DIR:-$LLM_HOME/logs}"
    if server_running; then
        err "Server already running (PID $(cat "$pidfile")). Use 'llm serve stop'."
        return 1
    fi
    if [[ -f "$pidfile" ]]; then
        warn "Removing stale PID file: $pidfile"
        clear_server_state
    fi

    local probe
    probe="$(probe_host "${SERVER_HOST:-127.0.0.1}")"
    if port_in_use "$SERVER_PORT" "$probe"; then
        err "Port $SERVER_PORT is already in use."
        err "Stop the other process or use 'llm serve --port <port>'."
        return 1
    fi

    if (( router )); then
        if ! write_router_preset "$preset_path"; then
            return 1
        fi
    fi

    section "Server"
    info "Mode:  $([[ $router -eq 1 ]] && echo router || echo single)"
    info "Engine: $effective_engine"
    if (( router )); then
        info "Models: $model_desc (max loaded: $models_max)"
        info "Preset: $preset_path"
    else
        info "Model: $resolved"
        info "Alias: $model_id"
        [[ -n "${PROFILE_VARIANT:-}" ]] && info "Profile: $PROFILE_VARIANT"
        if [[ "$effective_engine" != "llama.cpp" && -n "${ENGINE_INFO:-}" ]]; then
            info "Config:  $ENGINE_INFO"
        fi
    fi
    info "URL:   $url"
    if [[ "${SERVER_AGENT:-false}" == "true" ]]; then
        info "Mode:  agent (all built-in tools)"
    elif [[ -n "${SERVER_TOOLS:-}" ]]; then
        info "Mode:  tools (${SERVER_TOOLS})"
    else
        info "Mode:  chat (no tools)"
    fi
    if [[ -n "$sandbox" ]]; then
        info "Sandbox: $sandbox"
    fi
    info "Log:     $logfile"
    info "Raw log: $rawlog"
    info "Rotation: $(log_rotation_label)"

    local log_mode="clean"
    (( raw )) && log_mode="raw"

    # Older versions wrote the raw stream to server.log. Keep that history.
    if [[ ! -e "$rawlog" && -s "$logfile" ]]; then
        mv "$logfile" "$rawlog"
    fi
    # Keep both files bounded even if an earlier run grew them past the limit.
    log_rotate "$rawlog" || true
    log_rotate "$logfile" || true
    printf '===== %s =====\n' "$(date -Is)" >>"$rawlog"
    printf '===== %s =====\n' "$(date -Is)" >>"$logfile"

    rm -f "$fifo" 2>/dev/null || true
    if ! mkfifo -m 600 "$fifo" 2>/dev/null; then
        die "Unable to create log FIFO: $fifo"
    fi

    local filter_pid
    if (( background )); then
        (
            trap '' HUP
            log_tee_stream "$rawlog" <"$fifo" | log_filter_stream "$logfile" "$log_mode"
            rm -f "$fifo"
        ) >/dev/null 2>&1 &
    else
        (
            trap '' HUP
            log_tee_stream "$rawlog" <"$fifo" | log_filter_stream "$logfile" "$log_mode"
            rm -f "$fifo"
        ) &
    fi
    filter_pid=$!

    local mode_label
    mode_label="$([[ $router -eq 1 ]] && echo router || echo single)"

    if (( background )); then
        (
            cd "${ENGINE_CWD:-$workspace}" || exit 1
            if (( ENGINE_USE_PROCESS_GROUP )) && have_cmd setsid; then
                if [[ ${#ENGINE_ENV[@]} -gt 0 ]]; then
                    exec setsid env "${ENGINE_ENV[@]}" "$ENGINE_CMD" "${args[@]}"
                else
                    exec setsid "$ENGINE_CMD" "${args[@]}"
                fi
            elif have_cmd nohup; then
                if [[ ${#ENGINE_ENV[@]} -gt 0 ]]; then
                    exec nohup env "${ENGINE_ENV[@]}" "$ENGINE_CMD" "${args[@]}"
                else
                    exec nohup "$ENGINE_CMD" "${args[@]}"
                fi
            else
                if [[ ${#ENGINE_ENV[@]} -gt 0 ]]; then
                    exec env "${ENGINE_ENV[@]}" "$ENGINE_CMD" "${args[@]}"
                else
                    exec "$ENGINE_CMD" "${args[@]}"
                fi
            fi
        ) >"$fifo" 2>&1 &
        local pid=$!
        printf '%s\n' "$pid" >"$pidfile"
        write_server_meta "$mode_label" \
            "$SERVER_PORT" "$model_desc" "$url" "$logfile" "$rawlog" \
            "${PROFILE_VARIANT:-}" "$effective_engine"
        info "Started in background (PID $pid)"

        if wait_for_server "$url" "$pid" "$effective_engine"; then
            info "Server is ready."
            (( open_browser )) && open_url "$url"
        else
            err "Server did not become ready. Check $rawlog"
            engine_stop_process "$effective_engine" "$pid" 2>/dev/null || kill "$pid" 2>/dev/null || true
            clear_server_state
            tail -n 20 "$rawlog" >&2 2>/dev/null || true
            return 1
        fi
        return 0
    fi

    cd "${ENGINE_CWD:-$workspace}" || die "Unable to cd to ${ENGINE_CWD:-$workspace}"
    if (( ENGINE_USE_PROCESS_GROUP )) && have_cmd setsid; then
        if [[ ${#ENGINE_ENV[@]} -gt 0 ]]; then
            setsid env "${ENGINE_ENV[@]}" "$ENGINE_CMD" "${args[@]}" >"$fifo" 2>&1 &
        else
            setsid "$ENGINE_CMD" "${args[@]}" >"$fifo" 2>&1 &
        fi
    else
        if [[ ${#ENGINE_ENV[@]} -gt 0 ]]; then
            env "${ENGINE_ENV[@]}" "$ENGINE_CMD" "${args[@]}" >"$fifo" 2>&1 &
        else
            "$ENGINE_CMD" "${args[@]}" >"$fifo" 2>&1 &
        fi
    fi
    local fg_pid=$!
    printf '%s\n' "$fg_pid" >"$pidfile"
    write_server_meta "$mode_label" \
        "$SERVER_PORT" "$model_desc" "$url" "$logfile" "$rawlog" \
        "${PROFILE_VARIANT:-}" "$effective_engine"

    foreground_cleanup() {
        trap - INT TERM EXIT
        engine_stop_process "$effective_engine" "$fg_pid" 2>/dev/null || kill "$fg_pid" 2>/dev/null || true
        wait "$fg_pid" 2>/dev/null || true
        wait "$filter_pid" 2>/dev/null || true
        rm -f "$fifo"
        clear_server_state
    }
    trap foreground_cleanup INT TERM EXIT

    if wait_for_server "$url" "$fg_pid" "$effective_engine"; then
        info "Server is ready."
        (( open_browser )) && open_url "$url"
    else
        warn "Server did not become ready. Check $rawlog"
    fi

    local rc=0
    wait "$fg_pid" || rc=$?
    trap - INT TERM EXIT
    wait "$filter_pid" 2>/dev/null || true
    rm -f "$fifo"
    clear_server_state
    return "$rc"
}

open_url() {
    local url="$1"
    if have_cmd xdg-open; then
        xdg-open "$url" >/dev/null 2>&1 &
    elif have_cmd open; then
        open "$url" >/dev/null 2>&1 &
    else
        warn "No browser opener found; open $url manually"
    fi
}

cmd_serve_stop() {
    local pidfile
    pidfile="$(server_pid_file)"
    if ! server_running; then
        info "Server is not running"
        if [[ -f "$pidfile" ]]; then
            warn "Removing stale PID file"
        fi
        clear_server_state
        return 0
    fi

    local pid
    pid="$(cat "$pidfile")"
    read_server_meta || true
    local engine="${META_ENGINE:-llama.cpp}"
    info "Stopping server (PID $pid)..."
    engine_stop_process "$engine" "$pid" || true
    clear_server_state
    info "Server stopped"
}

cmd_serve_status() {
    section "Server status"
    read_server_meta || true

    if server_running; then
        local pid
        pid="$(cat "$(server_pid_file)")"
        info "Running (PID $pid)"
        info "Engine: ${META_ENGINE:-llama.cpp}"
        [[ -n "${META_MODE:-}" ]] && info "Mode: ${META_MODE}"
        [[ -n "${META_MODEL:-}" ]] && info "Model: ${META_MODEL}"
        [[ -n "${META_PROFILE:-}" ]] && info "Profile: ${META_PROFILE}"
        info "URL: ${META_URL:-$(server_url)}"
        local health_url
        health_url="$(engine_health_url "${META_ENGINE:-llama.cpp}" "${META_URL:-$(server_url)}")"
        if have_cmd curl && curl -fsS --max-time 2 "$health_url" >/dev/null 2>&1; then
            info "Health: ok"
        else
            warn "Health endpoint not responding"
        fi
        [[ -n "${META_LOG:-}" ]] && info "Log: ${META_LOG}"
        [[ -n "${META_LOG_RAW:-}" ]] && info "Raw: ${META_LOG_RAW}"
        if [[ "${META_MODE:-}" == "router" && -f "$(server_preset_file)" ]]; then
            info "Preset: $(server_preset_file)"
        fi
    else
        local pidfile
        pidfile="$(server_pid_file)"
        if [[ -f "$pidfile" ]]; then
            warn "Not running (removing stale PID file)"
            clear_server_state
        elif port_in_use "${SERVER_PORT:-9931}" "$(probe_host "${SERVER_HOST:-127.0.0.1}")"; then
            warn "Not managed by llm, but port ${SERVER_PORT:-9931} is in use"
        else
            info "Not running"
        fi
        [[ -n "${META_LOG:-}" && -f "${META_LOG:-}" ]] && info "Last log: $META_LOG"
        [[ -n "${META_LOG_RAW:-}" && -f "${META_LOG_RAW:-}" ]] && info "Last raw: $META_LOG_RAW"
    fi
    return 0
}

cmd_serve_logs() {
    local follow=0 raw=0 color="auto"
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -f|--follow) follow=1 ;;
            --raw) raw=1 ;;
            --color) color="always" ;;
            --color=*) color="${1#*=}" ;;
            --no-color) color="never" ;;
            -h|--help)
                printf 'Usage: llm serve logs [-f|--follow] [--raw] [--color=auto|always|never]\n'
                return 0
                ;;
            *)
                err "Unknown logs option: $1"
                return 2
                ;;
        esac
        shift
    done

    case "$color" in
        auto|always|never) ;;
        *)
            err "Invalid --color value: $color (use auto, always, or never)"
            return 2
            ;;
    esac

    local logfile
    if (( raw )); then
        logfile="$(server_raw_log_file)"
    else
        logfile="$(server_log_file)"
    fi
    [[ -f "$logfile" ]] || die "No log file at $logfile"

    local -a tail_args=()
    if (( follow )); then
        # -F reopens the file after rotation instead of following the old inode.
        tail_args=(-F "$logfile")
    else
        tail_args=(-n 200 "$logfile")
    fi

    # The raw stream is a true pass-through; color applies to the clean log.
    if (( raw )); then
        tail "${tail_args[@]}"
        return $?
    fi

    local rc=0
    tail "${tail_args[@]}" | log_display_stream "$color" || rc=$?
    # 130 is SIGINT and 141 is SIGPIPE when the reader goes away.
    if (( rc == 130 || rc == 141 )); then
        rc=0
    fi
    return "$rc"
}

help_serve() {
    cat <<EOF
${BOLD}llm serve${NC} [options]

Run the configured model with llama.cpp (default), or opt into PolyStrata or
Strata with --engine or an engine profile variant.

${BOLD}Lifecycle${NC}
  llm serve                     Run the default model in the foreground
  llm serve <model>             Run one model in the foreground (llama.cpp)
  llm serve <model>@<variant>   Run one named profile, e.g. bonsai@92k
  llm serve inkling@200k        Run the default PolyStrata 200K Inkling profile
  llm serve --engine polystrata <model>
                                Explicit engine (llama.cpp, strata, polystrata)
  llm serve <model> --profile V Run a named profile
  llm serve --all               Expose every installed model profile (router; llama.cpp only)
  llm serve --background        Run in the background
  llm serve status              Show PID, engine, mode, and health
  llm serve stop                Stop the background server
  llm serve logs [-f]           Show the clean server log
  llm serve logs --raw          Show the raw server log
  llm serve logs --color=always Force color (auto by default)
  llm serve logs --no-color     Disable color
  llm serve restart             Restart with the same arguments

Logs rotate at 50 MiB and keep three older copies (server.log.1 .. .3).
Color is applied when the log is displayed, so 'llm serve logs' matches the
live view no matter how the server was started.

${BOLD}Options${NC}
  --model NAME                  Model to serve (default: DEFAULT_MODEL)
  --engine ENGINE               Engine: llama.cpp (default), strata, polystrata
  --profile NAME                Named profile for single-model mode
  --all, --router               Router mode: load models on demand (llama.cpp)
  --alias NAME                  API model ID for single-model mode
  --models-max N                Max router models loaded at once (default: 1)
  --memory-margin MIB           Keep this much device memory free in router mode
  --host HOST                   Bind host (default: 127.0.0.1)
  --port PORT                   Bind port (default: 9931)
  --api-key KEY                 Require an API key
  --workspace DIR               CWD for tool operations
  --agent                       Enable all built-in tools (llama.cpp)
  --tools LIST                  Enable specific tools (llama.cpp)
  --no-tools                    Disable built-in tools (recommended for OpenCode)
  --mcp FILE                    MCP servers config (llama.cpp)
  --sandbox IMAGE               docker:<image> or podman:<image> (llama.cpp)
  --no-ui                       Disable the Web UI (llama.cpp)
  --open                        Open the Web UI in a browser
  --background, -b              Run in the background
  --raw                         Show raw server output (clean by default)
  --dry-run                     Print the command instead of running it
  -c, --ctx N                   Override context size
      --ngl N                   Override GPU layers (llama.cpp)
      --device LIST             Override devices (llama.cpp)
      --split-mode MODE         none | layer | row | tensor (llama.cpp)
      --tensor-split LIST       e.g. 3,1 (llama.cpp)
      --parallel N              Server slots (llama.cpp)
      --no-memory               Disable long-term memory

${DIM}Router mode reads per-model context and GPU settings from
config/profiles/<model>.sh. Edit them with 'llm models config'. Server options
such as host, port, and tools remain global. Configure aliases with
'llm models alias' and generate providers with 'llm opencode config' or
'llm pi config'.

Engine profiles set ENGINE=... in a profile variant (for example
Inkling-2-Mini-GSQ-RCO-IQ3_S.200k.sh sets ENGINE=polystrata and ENGINE_DEFAULT=1;
.256k.sh is the max variant). --engine picks an
engine-named variant or the unique variant whose ENGINE matches; @<variant>
selects explicitly. PolyStrata profiles read the engine config named by
POLYSTRATA_MODEL/POLYSTRATA_CONFIG; llama.cpp stays the default engine. Router,
tools, launch, and bench remain llama.cpp-only.${NC}

${DIM}The server binds to loopback. Set SERVER_API_KEY before exposing it.${NC}
EOF
}
