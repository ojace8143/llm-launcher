#!/usr/bin/env bash
# `llm pi` — generate a pi (pi.dev) provider for the local llama-server.

pi_json_escape() {
    local value="$1"
    value="${value//\\/\\\\}"
    value="${value//\"/\\\"}"
    value="${value//$'\n'/\\n}"
    value="${value//$'\r'/\\r}"
    value="${value//$'\t'/\\t}"
    printf '%s' "$value"
}

pi_base_url() {
    local host="${1:-${SERVER_HOST:-127.0.0.1}}"
    local port="${2:-${SERVER_PORT:-9931}}"
    case "$host" in
        0.0.0.0|"") host="127.0.0.1" ;;
        ::|"[::]"|::1) host="[::1]" ;;
    esac
    printf 'http://%s:%s/v1' "$host" "$port"
}

pi_agent_dir() {
    local dir="${PI_CODING_AGENT_DIR:-}"
    if [[ -n "$dir" ]]; then
        # Match a literal leading "~" the way pi expands it.
        # shellcheck disable=SC2088
        case "$dir" in
            "~") dir="$HOME" ;;
            "~/"*) dir="$HOME/${dir:2}" ;;
        esac
        printf '%s\n' "$dir"
    else
        printf '%s/.pi/agent\n' "$HOME"
    fi
}

pi_default_config_path() {
    printf '%s/models.json\n' "$(pi_agent_dir)"
}

# Provider name for a model endpoint: <base> for the default port, otherwise
# <base>-<port>. Keeps providers whose models live on different servers apart.
pi_provider_for_port() {
    local base="$1" port="$2" default_port="$3"
    if [[ "$port" == "$default_port" ]]; then
        printf '%s\n' "$base"
    else
        printf '%s-%s\n' "$base" "$port"
    fi
}

# Effective server port for one profile entry ($3 is the default port).
pi_entry_port() {
    local model="$1" variant="$2" base_port="$3"
    (
        SERVER_PORT="$base_port"
        PROFILE_VARIANT="$variant"
        load_profile "$model" "$variant" >/dev/null 2>&1 || exit 1
        printf '%s\n' "${SERVER_PORT:-$base_port}"
    )
}

# Whether a profile marks its model as reasoning-capable for pi.
pi_entry_reasoning() {
    local model="$1" variant="$2" value
    value="$(
        unset PI_REASONING
        PROFILE_VARIANT="$variant"
        load_profile "$model" "$variant" >/dev/null 2>&1 || exit 0
        printf '%s' "${PI_REASONING:-}"
    )"
    case "$value" in
        1|true|TRUE|yes|YES|on|ON) printf '1\n' ;;
        *) printf '0\n' ;;
    esac
}

pi_existing_config_path() {
    local path
    path="$(pi_default_config_path)"
    if [[ -f "$path" ]]; then
        printf '%s\n' "$path"
        return 0
    fi
    return 1
}

cmd_pi() {
    local sub="${1:-}"
    [[ $# -gt 0 ]] && shift

    case "$sub" in
        run) pi_run "$@" ;;
        config) pi_config "$@" ;;
        merge) pi_config --merge "$@" ;;
        ""|help|-h|--help) help_pi ;;
        *)
            err "Unknown pi option: $sub"
            help_pi
            return 2
            ;;
    esac
}

pi_config() {
    local write=0 merge=0 assume_yes=0 dry_run=0 reasoning=0 prune=0
    local output="" model_query=""
    local provider="${PI_PROVIDER_ID:-local}"
    local provider_name="llama.cpp (local)"
    local host="${SERVER_HOST:-127.0.0.1}"
    local port="${SERVER_PORT:-9931}"
    local max_output="${PI_MAX_OUTPUT:-8192}"

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --write) write=1 ;;
            --merge) merge=1 ;;
            --yes|-y) assume_yes=1 ;;
            --dry-run) dry_run=1 ;;
            --reasoning) reasoning=1 ;;
            --prune) prune=1 ;;
            --output)
                [[ $# -ge 2 ]] || { err "--output requires a value"; return 2; }
                output="$2"; shift ;;
            --model)
                [[ $# -ge 2 ]] || { err "--model requires a value"; return 2; }
                model_query="$2"; shift ;;
            --provider)
                [[ $# -ge 2 ]] || { err "--provider requires a value"; return 2; }
                provider="$2"; shift ;;
            --name)
                [[ $# -ge 2 ]] || { err "--name requires a value"; return 2; }
                provider_name="$2"; shift ;;
            --host)
                [[ $# -ge 2 ]] || { err "--host requires a value"; return 2; }
                host="$2"; shift ;;
            --port)
                [[ $# -ge 2 ]] || { err "--port requires a value"; return 2; }
                port="$2"; shift ;;
            --max-output)
                [[ $# -ge 2 ]] || { err "--max-output requires a value"; return 2; }
                max_output="$2"; shift ;;
            -h|--help) help_pi; return 0 ;;
            *)
                err "Unknown pi config option: $1"
                return 2
                ;;
        esac
        shift
    done

    if ! [[ "$provider" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
        err "Invalid provider ID '$provider' (use letters, numbers, dot, underscore, or dash)"
        return 2
    fi
    if ! [[ "$port" =~ ^[0-9]+$ ]] || (( port < 1 || port > 65535 )); then
        err "Invalid port: $port"
        return 2
    fi
    if ! [[ "$max_output" =~ ^[0-9]+$ ]] || (( max_output < 1 )); then
        err "Invalid --max-output: $max_output"
        return 2
    fi
    if (( write && merge )); then
        err "--write and --merge cannot be used together"
        return 2
    fi
    if (( dry_run && ! merge )); then
        err "--dry-run requires --merge"
        return 2
    fi
    if (( assume_yes && ! merge )); then
        err "--yes requires --merge"
        return 2
    fi
    if (( prune && ! merge )); then
        err "--prune requires --merge"
        return 2
    fi

    validate_aliases || return 1

    if (( merge )); then
        if [[ -n "$output" ]]; then
            if [[ -d "$output" ]]; then
                err "Merge target is a directory: $output"
                return 1
            fi
            if [[ ! -f "$output" ]]; then
                err "No existing config to merge: $output"
                err "Use --write or --output to create a new config instead."
                return 1
            fi
        else
            output="$(pi_existing_config_path)" || {
                err "No existing pi config found."
                err "Use --write or --output to create a new config instead."
                return 1
            }
        fi
        pi_merge_config "$output" "$provider" "$provider_name" \
            "$host" "$port" "$model_query" "$max_output" "$reasoning" \
            "$assume_yes" "$dry_run" "$prune"
        return $?
    fi

    if (( write )) && [[ -z "$output" ]]; then
        output="$(pi_default_config_path)"
    fi

    if [[ -n "$output" ]]; then
        if [[ -d "$output" ]]; then
            err "Output path is a directory: $output"
            return 1
        fi

        mkdir -p "$(dirname "$output")" || {
            err "Unable to create directory: $(dirname "$output")"
            return 1
        }
        local tmp
        tmp="$(mktemp "${output}.XXXXXX")" || {
            err "Unable to create a temporary file next to $output"
            return 1
        }
        if ! pi_render_config "$provider" "$provider_name" "$host" "$port" \
            "$model_query" "$max_output" "$reasoning" >"$tmp"; then
            rm -f "$tmp"
            return 1
        fi

        if [[ -e "$output" ]]; then
            if cmp -s "$tmp" "$output"; then
                rm -f "$tmp"
                info "pi config is already up to date: $output"
                return 0
            fi
            err "Refusing to overwrite existing pi config: $output"
            err "The generated snippet follows on stdout; merge it manually."
            cat "$tmp"
            rm -f "$tmp"
            return 1
        fi

        mv -- "$tmp" "$output" || {
            rm -f "$tmp"
            err "Unable to write $output"
            return 1
        }
        info "Wrote pi config: $output"
        info "Start pi with: pi --provider $provider --model <id>"
        return 0
    fi

    pi_render_config "$provider" "$provider_name" "$host" "$port" \
        "$model_query" "$max_output" "$reasoning"
}

pi_merge_config() {
    local output="$1" provider="$2" provider_name="$3" host="$4" default_port="$5"
    local model_query="$6" max_output="$7" reasoning="$8"
    local assume_yes="$9" dry_run="${10}" prune="${11:-0}"

    if ! have_cmd python3; then
        err "python3 is required for --merge"
        return 1
    fi

    local generated
    generated="$(mktemp "${TMPDIR:-/tmp}/llm-pi.XXXXXX")" || {
        err "Unable to create a temporary file for the generated config"
        return 1
    }
    if ! pi_render_config "$provider" "$provider_name" "$host" "$default_port" \
        "$model_query" "$max_output" "$reasoning" >"$generated"; then
        rm -f "$generated"
        return 1
    fi

    if (( ! dry_run && ! assume_yes )); then
        if [[ ! -t 0 ]]; then
            rm -f "$generated"
            err "Refusing to merge without confirmation; use --yes"
            return 1
        fi
        local answer=""
        printf 'Merge generated pi providers into %s? [y/N] ' "$output" >&2
        read -r answer || answer=""
        case "$answer" in
            y|Y|yes|YES) ;;
            *)
                rm -f "$generated"
                info "Aborted"
                return 0
                ;;
        esac
    fi

    local rc=0
    if ! python3 - "$output" "$generated" "$provider" "$dry_run" "$prune" <<'PY'
import copy
import datetime
import json
import os
import re
import shutil
import stat
import sys
import tempfile


def deep_merge(existing, generated):
    if isinstance(existing, dict) and isinstance(generated, dict):
        merged = dict(existing)
        for key, value in generated.items():
            if key in merged:
                merged[key] = deep_merge(merged[key], value)
            else:
                merged[key] = copy.deepcopy(value)
        return merged
    return copy.deepcopy(generated)


def merge_models(existing, generated, prune):
    existing = existing if isinstance(existing, list) else []
    generated = generated if isinstance(generated, list) else []

    if prune:
        old_by_id = {}
        old_order = []
        for entry in existing:
            if isinstance(entry, dict) and isinstance(entry.get("id"), str):
                old_by_id[entry["id"]] = entry
                old_order.append(entry["id"])
        gen_by_id = {}
        gen_order = []
        for entry in generated:
            if isinstance(entry, dict) and isinstance(entry.get("id"), str):
                gen_by_id[entry["id"]] = copy.deepcopy(entry)
                gen_order.append(entry["id"])
        result = [gen_by_id[mid] for mid in gen_order]
        added = [mid for mid in gen_order if mid not in old_by_id]
        updated = [
            mid for mid in gen_order
            if mid in old_by_id and old_by_id[mid] != gen_by_id[mid]
        ]
        removed = [mid for mid in old_order if mid not in gen_by_id]
        return result, added, updated, removed

    by_id = {}
    order = []
    for entry in existing:
        if isinstance(entry, dict) and isinstance(entry.get("id"), str):
            by_id[entry["id"]] = entry
            order.append(entry["id"])
        else:
            order.append(None)

    added = []
    updated = []
    for entry in generated:
        if not isinstance(entry, dict) or not isinstance(entry.get("id"), str):
            continue
        model_id = entry["id"]
        if model_id in by_id:
            by_id[model_id] = deep_merge(by_id[model_id], entry)
            updated.append(model_id)
        else:
            by_id[model_id] = copy.deepcopy(entry)
            order.append(model_id)
            added.append(model_id)

    result = []
    for model_id in order:
        if model_id is None:
            continue
        if model_id in by_id:
            result.append(by_id[model_id])
            del by_id[model_id]
    return result, added, updated, []


def fail(message):
    print(f"llm pi: {message}", file=sys.stderr)
    raise SystemExit(1)


def main():
    path = os.path.realpath(sys.argv[1])
    generated_path = sys.argv[2]
    base_provider = sys.argv[3]
    dry_run = sys.argv[4] == "1"
    prune = sys.argv[5] == "1"

    if not os.path.isfile(path):
        fail(f"merge target is not a file: {sys.argv[1]}")

    try:
        with open(path, "r", encoding="utf-8") as handle:
            raw = handle.read()
    except OSError as exc:
        fail(f"unable to read {path}: {exc}")

    try:
        existing = json.loads(raw)
    except json.JSONDecodeError as exc:
        fail(f"invalid JSON in {path}: {exc}")
    except Exception as exc:
        fail(f"unable to parse {path}: {exc}")

    if not isinstance(existing, dict):
        fail(f"expected a top-level object in {path}")

    try:
        with open(generated_path, "r", encoding="utf-8") as handle:
            generated = json.load(handle)
    except (OSError, json.JSONDecodeError) as exc:
        fail(f"unable to read generated config: {exc}")

    generated_providers = generated.get("providers")
    if not isinstance(generated_providers, dict) or not generated_providers:
        fail("generated config is missing providers")
    for pid, pdata in generated_providers.items():
        if not isinstance(pdata, dict):
            fail(f"generated provider {pid!r} is not an object")

    providers = existing.get("providers")
    if providers is None:
        providers = {}
    elif not isinstance(providers, dict):
        fail("existing 'providers' value is not an object")

    removed_providers = []
    if prune:
        name_re = re.compile("^" + re.escape(base_provider) + r"(?:-[0-9]+)?$")
        for name in list(providers):
            if name not in generated_providers and name_re.match(name):
                del providers[name]
                removed_providers.append(name)

    summaries = []
    for pid, pdata in generated_providers.items():
        old = providers.get(pid)
        if old is not None and not isinstance(old, dict):
            fail(f"existing provider {pid!r} is not an object")
        old = old or {}
        merged = deep_merge(old, pdata)
        models, added, updated, removed = merge_models(
            old.get("models"), pdata.get("models"), prune
        )
        merged["models"] = models
        providers[pid] = merged
        summaries.append((pid, added, updated, removed))

    existing["providers"] = providers
    if "$schema" not in existing and "$schema" in generated:
        existing["$schema"] = generated["$schema"]

    merged_text = json.dumps(existing, indent=2, ensure_ascii=False) + "\n"
    try:
        json.loads(merged_text)
    except json.JSONDecodeError as exc:
        fail(f"merged result is not valid JSON: {exc}")

    def summary(backup=None):
        for pid, added, updated, removed in summaries:
            print(f"provider: {pid}", file=sys.stderr)
            if added:
                print("models added: " + ", ".join(added), file=sys.stderr)
            if updated:
                print("models updated: " + ", ".join(updated), file=sys.stderr)
            if removed:
                print("models removed: " + ", ".join(removed), file=sys.stderr)
            if not added and not updated and not removed:
                print("models: no generated model changes", file=sys.stderr)
        if removed_providers:
            print("providers removed: " + ", ".join(removed_providers), file=sys.stderr)
        if backup:
            print(f"backup: {backup}", file=sys.stderr)

    if dry_run:
        sys.stdout.write(merged_text)
        summary()
        return 0

    if merged_text == raw:
        print(f"pi config is already up to date: {path}", file=sys.stderr)
        return 0

    timestamp = datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
    backup = f"{path}.bak.{timestamp}"
    if os.path.exists(backup):
        counter = 1
        while os.path.exists(f"{backup}.{counter}"):
            counter += 1
        backup = f"{backup}.{counter}"

    try:
        shutil.copy2(path, backup)
    except OSError as exc:
        fail(f"unable to create backup {backup}: {exc}")

    directory = os.path.dirname(path) or "."
    try:
        fd, tmp_path = tempfile.mkstemp(prefix=".pi-merge.", dir=directory)
    except OSError as exc:
        fail(f"unable to create a temporary file in {directory}: {exc}")

    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(merged_text)
            handle.flush()
            os.fsync(handle.fileno())
        os.chmod(tmp_path, stat.S_IMODE(os.stat(path).st_mode))
        os.replace(tmp_path, path)
    except Exception as exc:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        fail(f"unable to write {path}: {exc}")

    summary(backup)
    return 0


try:
    raise SystemExit(main())
except KeyboardInterrupt:
    print("llm pi: interrupted", file=sys.stderr)
    raise SystemExit(130)
PY
    then
        rc=1
    fi
    rm -f "$generated"
    if (( rc != 0 )); then
        return "$rc"
    fi
    if (( dry_run )); then
        info "Dry run: no files were changed" >&2
    else
        info "Merge complete: provider family '$provider' -> $output"
        info "Start pi with: pi --provider <provider> --model <id>"
    fi
    return 0
}

pi_render_config() {
    local provider="$1" provider_name="$2" host="$3" default_port="$4"
    local model_query="$5" max_output="$6" reasoning="$7"

    local entries
    entries="$(list_model_entries "$model_query")" || return 1
    [[ -n "$entries" ]] || {
        err "No models found for ${model_query:-${MODEL_DIR:-models}}"
        return 1
    }

    local -a ids=() displays=() contexts=() ports=() reasonings=()
    local id display context resolved variant port entry_reasoning
    while IFS=$'\t' read -r id display context resolved variant _; do
        [[ -n "$id" ]] || continue
        port="$(pi_entry_port "$resolved" "$variant" "$default_port")" || port="$default_port"
        [[ "$port" =~ ^[0-9]+$ ]] || port="$default_port"
        entry_reasoning="$(pi_entry_reasoning "$resolved" "$variant")"
        ids+=("$id")
        displays+=("$display")
        contexts+=("$context")
        ports+=("$port")
        reasonings+=("$entry_reasoning")
    done <<<"$entries"

    local -a group_ports=()
    local p seen
    for port in "${ports[@]}"; do
        seen=0
        for p in "${group_ports[@]}"; do
            if [[ "$p" == "$port" ]]; then seen=1; break; fi
        done
        (( seen )) || group_ports+=("$port")
    done
    mapfile -t group_ports < <(printf '%s\n' "${group_ports[@]}" | sort -n)

    printf '{\n'
    # "$schema" is a literal JSON key.
    # shellcheck disable=SC2016
    printf '  "$schema": "https://pi.dev/schemas/models.schema.json",\n'
    printf '  "providers": {\n'

    local first_provider=1 provider_id provider_display group_port i first_model
    local output_limit context_limit context_cap model_reasoning model_level_map
    for group_port in "${group_ports[@]}"; do
        (( first_provider )) || printf ',\n'
        first_provider=0
        provider_id="$(pi_provider_for_port "$provider" "$group_port" "$default_port")"
        provider_display="$provider_name"
        if [[ "$group_port" != "$default_port" ]]; then
            provider_display="$provider_name (port $group_port)"
        fi

        printf '    "%s": {\n' "$(pi_json_escape "$provider_id")"
        printf '      "name": "%s",\n' "$(pi_json_escape "$provider_display")"
        printf '      "baseUrl": "%s",\n' "$(pi_json_escape "$(pi_base_url "$host" "$group_port")")"
        printf '      "api": "openai-completions",\n'
        if [[ -n "${SERVER_API_KEY:-}" ]]; then
            # pi interpolates this literal at runtime.
            # shellcheck disable=SC2016
            printf '      "apiKey": "$LLM_LOCAL_API_KEY",\n'
            printf '      "authHeader": true,\n'
        else
            printf '      "apiKey": "llm-local",\n'
        fi
        printf '      "models": [\n'

        first_model=1
        for (( i = 0; i < ${#ids[@]}; i++ )); do
            [[ "${ports[$i]}" == "$group_port" ]] || continue
            (( first_model )) || printf ',\n'
            first_model=0
            printf '        {\n'
            printf '          "id": "%s",\n' "$(pi_json_escape "${ids[$i]}")"
            printf '          "name": "%s",\n' "$(pi_json_escape "${displays[$i]}")"
            model_reasoning=0
            model_level_map=0
            if (( reasoning )); then
                model_reasoning=1
            fi
            if [[ "${reasonings[$i]}" == "1" ]]; then
                model_reasoning=1
                model_level_map=1
            fi
            if (( model_reasoning )); then
                printf '          "reasoning": true,\n'
            fi
            if (( model_level_map )); then
                printf '          "thinkingLevelMap": {\n'
                printf '            "off": "none",\n'
                printf '            "minimal": "minimal",\n'
                printf '            "low": "low",\n'
                printf '            "medium": "medium",\n'
                printf '            "high": "high",\n'
                printf '            "xhigh": "xhigh",\n'
                printf '            "max": "max"\n'
                printf '          },\n'
            fi
            printf '          "input": ["text"]'
            output_limit="$max_output"
            if [[ -n "${contexts[$i]}" ]]; then
                context_limit="${contexts[$i]}"
                context_cap=$(( context_limit / 4 ))
                # pi reserves a fixed 4096 tokens for safety. On a 16K window a
                # quarter of the context leaves only 4096 for the answer, so
                # small windows get half instead.
                if (( context_limit <= 32768 )); then
                    context_cap=$(( context_limit / 2 ))
                fi
                (( context_cap < 512 )) && context_cap=512
                if (( output_limit > context_cap )); then
                    output_limit="$context_cap"
                fi
                printf ',\n          "contextWindow": %s' "$context_limit"
            fi
            printf ',\n          "maxTokens": %s\n' "$output_limit"
            printf '        }'
        done
        printf '\n      ]\n'
        printf '    }'
    done
    printf '\n  }\n}\n'
}

# Launch pi against a local model and apply that profile's PI_ARGS.
pi_run() {
    local dry_run=0 model_query="" provider="${PI_PROVIDER_ID:-local}"
    local default_port="${SERVER_PORT:-9931}"
    local -a forward=()

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --dry-run) dry_run=1 ;;
            --provider)
                [[ $# -ge 2 ]] || { err "--provider requires a value"; return 2; }
                provider="$2"; shift ;;
            --) shift; forward+=("$@"); break ;;
            -h|--help) help_pi; return 0 ;;
            -*) err "Unknown pi run option: $1 (pass pi flags after --)"; return 2 ;;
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

    model_query="${model_query:-${DEFAULT_MODEL:-}}"
    if [[ -z "$model_query" ]]; then
        err "No model selected. Set DEFAULT_MODEL or pass a model."
        return 1
    fi

    local selection query variant resolved
    selection="$(resolve_profile_selection "$model_query" "")" || return 1
    IFS=$'\t' read -r query variant <<<"$selection"

    resolved="$(resolve_model_or_alias "$query")" || {
        err "Model not found: $query"
        return 1
    }
    [[ -n "$resolved" ]] || return 1
    resolved="$(absolute_model_path "$resolved")" || {
        err "Unable to resolve model path: $resolved"
        return 1
    }

    if ! PROFILE_VARIANT="$(select_profile_variant "$resolved" "$variant")"; then
        return 1
    fi
    load_profile "$resolved"

    local model_port="${SERVER_PORT:-$default_port}"
    if [[ "$model_port" != "$default_port" ]]; then
        provider="$provider-$model_port"
    fi

    local model_id
    model_id="$(alias_for_model "$resolved")"
    if [[ -n "$PROFILE_VARIANT" ]]; then
        model_id="$model_id.$PROFILE_VARIANT"
    fi

    local -a pi_extra=()
    if [[ "$(declare -p PI_ARGS 2>/dev/null)" == declare\ -a* ]]; then
        pi_extra=("${PI_ARGS[@]}")
    elif [[ -n "${PI_ARGS:-}" ]]; then
        read -r -a pi_extra <<<"$PI_ARGS"
    fi

    local -a cmd=(pi --provider "$provider" --model "$model_id")
    cmd+=("${pi_extra[@]}")
    cmd+=("${forward[@]}")

    if (( dry_run )); then
        printf 'cd %q && ' "$PWD"
        print_argv "${cmd[@]}"
        return 0
    fi

    have_cmd pi || die "pi not found. Install it from https://pi.dev"
    exec "${cmd[@]}"
}

help_pi() {
    cat <<EOF
${BOLD}llm pi${NC} <subcommand>

Generate a pi (pi.dev) provider configuration for the local llama-server.

  llm pi run [model]            Start pi with one model and its PI_ARGS
  llm pi run --dry-run [model]  Print the command instead of running it
  llm pi config                 Print a provider snippet for all models
  llm pi config --model NAME    Generate a snippet for one model
  llm pi config --model N@V     Limit to one named profile
  llm pi config --write         Write to ~/.pi/agent/models.json
  llm pi config --merge         Merge into ~/.pi/agent/models.json
  llm pi config --output PATH   Write or merge at PATH
  llm pi config --provider ID   Base provider ID (default: local)
  llm pi config --port PORT     Default server port (default: 9931)
  llm pi config --max-output N  Output-token limit (default: 8192)
  llm pi config --reasoning     Mark every model as supporting thinking
  llm pi merge                  Alias for config --merge

${BOLD}Providers by port${NC}
  Profiles with their own SERVER_PORT get their own provider:
  the default port uses <provider> (local), and other ports use
  <provider>-<port> (for example local-9932, local-9933, local-9934).
  Each provider's baseUrl points at that port's server. 'llm pi run'
  picks the matching provider automatically.

${BOLD}Merge options${NC}
  --yes, -y                     Skip the confirmation prompt
  --dry-run                     Print the merged config, write nothing
  --prune                       Replace the generated providers' model lists
                                with the current ones and remove stale
                                <provider>-<port> providers. Unrelated
                                providers and their models are preserved.

${BOLD}Recommended setup${NC}
  llm models alias fast my-fast.gguf
  llm serve fast --background
  llm pi merge
  llm pi run fast

${BOLD}Per-model pi flags${NC}
  PI_ARGS in a profile is passed to pi for that model, for example:
    PI_ARGS="--exclude-tools SubagentWorkflow,Agent,get_subagent_result"
  Set it with 'llm models config <model>@<variant> set PI_ARGS ...'.
  'llm pi run <model>' applies it; 'llm pi run <model> -- <args>' adds more.

  PI_REASONING=true in a profile marks that model as reasoning-capable in
  generated pi config, with off/none plus minimal through max levels:
    llm models config inkling@200k set PI_REASONING true
  Set it only when the server accepts reasoning_effort for that model.

${DIM}pi reads providers from ~/.pi/agent/models.json. Each model is listed
explicitly with its server alias, context window, and output limit. Models
are grouped into one provider per server port so PolyStrata and llama.cpp
profiles point at the right server.

If SERVER_API_KEY is set, the snippet uses \$LLM_LOCAL_API_KEY and enables
authHeader; export it before starting pi. Otherwise a literal placeholder key
is written, which pi requires even though llama-server ignores it.

pi reads models.json at startup, so rerun this after changing aliases or
profiles. Set PI_CODING_AGENT_DIR to use a different agent directory.

--write never overwrites an existing config. --merge preserves unrelated
providers and models, creates a timestamped backup, and writes atomically.${NC}
EOF
}
