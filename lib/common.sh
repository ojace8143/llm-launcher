#!/usr/bin/env bash
# Shared helpers for the llm dispatcher and setup.sh.
# This file is meant to be sourced, not executed.

# ---------------------------------------------------------------------------
# Paths
# ---------------------------------------------------------------------------

# Resolve a script path, following symlinks. Usage: resolve_dir "/path/to/script"
resolve_dir() {
    local src="${1:-${BASH_SOURCE[0]}}"
    local dir
    while [[ -L "$src" ]]; do
        dir="$(cd -P "$(dirname "$src")" && pwd)"
        src="$(readlink "$src")"
        [[ "$src" != /* ]] && src="$dir/$src"
    done
    cd -P "$(dirname "$src")" && pwd
}

_COMMON_DIR="$(resolve_dir "${BASH_SOURCE[0]}")"
LLM_HOME="${LLM_HOME:-$(cd "$_COMMON_DIR/.." && pwd)}"
export LLM_HOME

LLM_CONFIG="${LLM_CONFIG:-$LLM_HOME/config/config.local.sh}"
VERSION="${VERSION:-0.7.0}"

PROFILE_TOOLS="read_file,file_glob_search,grep_search,get_info,write_file,edit_file"
ALL_TOOLS="read_file,file_glob_search,grep_search,get_info,write_file,edit_file,exec_shell_command"

# Keys allowed in a per-model profile (config/profiles/<model>.sh).
PROFILE_KEYS="CONTEXT_SIZE NGL THREADS THREADS_BATCH FLASH_ATTN PARALLEL TEMP TOP_P EXTRA_ARGS PI_ARGS PI_REASONING DEVICE SPLIT_MODE TENSOR_SPLIT MAIN_GPU FIT LLAMA_HOME LLAMA_BIN LLAMA_SERVER_BIN SERVER_PORT ENGINE ENGINE_DEFAULT POLYSTRATA_MODEL POLYSTRATA_CONFIG STRATA_MODEL STRATA_CONFIG ENGINE_REASONING_EFFORT"

# Runtime flags given on the command line. These are re-applied after a profile
# is loaded so CLI options beat both global config and per-model profiles.
declare -A CLI_OVERRIDES=()

# Selected named profile for the current command. Empty means the default
# <model>.sh profile. LLM_PROFILE supplies a fallback when no CLI option does.
PROFILE_VARIANT="${PROFILE_VARIANT:-}"

apply_cli_overrides() {
    local key
    for key in "${!CLI_OVERRIDES[@]}"; do
        printf -v "$key" '%s' "${CLI_OVERRIDES[$key]}"
    done
    return 0
}

print_argv() {
    local -a argv=("$@")
    printf '%q ' "${argv[@]}"
    printf '\n'
}

# ---------------------------------------------------------------------------
# Colors (only when writing to a terminal)
# ---------------------------------------------------------------------------

if [[ -t 1 ]]; then
    RED=$'\033[0;31m'
    GREEN=$'\033[0;32m'
    YELLOW=$'\033[1;33m'
    BLUE=$'\033[0;34m'
    CYAN=$'\033[0;36m'
    MAGENTA=$'\033[0;35m'
    BOLD=$'\033[1m'
    DIM=$'\033[2m'
    NC=$'\033[0m'
else
    RED='' GREEN='' YELLOW='' BLUE='' CYAN='' MAGENTA='' BOLD='' DIM='' NC=''
fi

# ---------------------------------------------------------------------------
# Output helpers
# ---------------------------------------------------------------------------

info() { printf '%s[INFO]%s %s\n' "$GREEN" "$NC" "$*"; }
warn() { printf '%s[WARN]%s %s\n' "$YELLOW" "$NC" "$*" >&2; }
err() { printf '%s[ERR]%s %s\n' "$RED" "$NC" "$*" >&2; }
section() { printf '\n%s::%s %s%s%s\n' "$CYAN" "$NC" "$BOLD" "$1" "$NC"; }
subsection() { printf '  %s->%s %s\n' "$BLUE" "$NC" "$*"; }
die() {
    err "$*"
    exit 1
}

have_cmd() { command -v "$1" >/dev/null 2>&1; }

# The llm-launcher banner used by setup and `llm version`.
llm_ascii_art() {
    cat <<'EOF'
   __    __             __                        _
  / /   / /   /\/\     / /  __ _ _   _ _ __   ___| |__   ___ _ __
 / /   / /   /    \   / /  / _` | | | | '_ \ / __| '_ \ / _ \ '__|
/ /___/ /___/ /\/\ \ / /__| (_| | |_| | | | | (__| | | |  __/ |
\____/\____/\/    \/ \____/\__,_|\__,_|_| |_|\___|_| |_|\___|_|

EOF
}

# ---------------------------------------------------------------------------
# Config helpers
# ---------------------------------------------------------------------------

# Print the current value of a config variable.
config_get() {
    local key="${1:-}"
    [[ -n "$key" ]] || return 1
    printf '%s' "${!key-}"
}

# Escape a value for a double-quoted shell assignment.
_config_escape() {
    local value="$1"
    value="${value//\\/\\\\}"
    value="${value//\"/\\\"}"
    value="${value//\$/\\\$}"
    value="${value//\`/\\\`}"
    printf '%s' "$value"
}

# Set KEY=VALUE in a config-style file, replacing an existing entry.
config_set_file() {
    local file="${1:-}"
    local key="${2:-}"
    local value="${3-}"
    local escaped tmp

    [[ -n "$file" ]] || die "config_set_file: missing file"
    [[ "$key" =~ ^[A-Z_][A-Z0-9_]*$ ]] || die "Invalid config key: $key"

    mkdir -p "$(dirname "$file")"
    escaped="$(_config_escape "$value")"
    tmp="$(mktemp "${file}.XXXXXX")" || die "Unable to create temporary file"

    if [[ -f "$file" ]] && grep -q "^${key}=" "$file"; then
        # Pass the value through the environment: awk -v would interpret
        # backslash escapes and strip the escaping we just added.
        V="$escaped" awk -v k="$key" '
            index($0, k"=") == 1 { print k"=\"" ENVIRON["V"] "\""; next }
            { print }
        ' "$file" >"$tmp" || {
            rm -f "$tmp"
            die "Failed to update $file"
        }
    else
        if [[ -f "$file" ]]; then
            cat "$file" >"$tmp" || {
                rm -f "$tmp"
                die "Failed to read $file"
            }
        else
            printf '%s\n' "# llm-launcher local settings (gitignored)" >"$tmp"
        fi
        # Make sure the existing file ends with a newline before appending.
        if [[ -s "$tmp" ]] && [[ "$(tail -c 1 "$tmp" | wc -l)" -eq 0 ]]; then
            printf '\n' >>"$tmp"
        fi
        printf '%s="%s"\n' "$key" "$escaped" >>"$tmp"
    fi

    mv "$tmp" "$file"
}

# Set KEY=VALUE in the local (global) config file.
config_set() {
    config_set_file "$LLM_CONFIG" "${1:-}" "${2-}"
}

# ---------------------------------------------------------------------------
# Model helpers
# ---------------------------------------------------------------------------

# List .gguf filenames in MODEL_DIR, one per line.
list_models() {
    [[ -n "${MODEL_DIR:-}" && -d "$MODEL_DIR" ]] || return 0
    local -a models=()
    shopt -s nullglob
    models=("$MODEL_DIR"/*.gguf)
    shopt -u nullglob
    local m name
    for m in "${models[@]}"; do
        name="${m##*/}"
        # Split GGUFs (name-00001-of-00002.gguf): list only the first part.
        # llama.cpp loads the remaining parts from the same directory.
        if [[ "$name" =~ -([0-9]{5})-of-[0-9]{5}\.gguf$ ]] && [[ "${BASH_REMATCH[1]}" != 00001 ]]; then
            continue
        fi
        printf '%s\n' "$name"
    done
}

require_fzf() {
    have_cmd fzf || die "fzf is required for interactive commands. Install fzf and try again."
}

# Interactive model picker. Prints the selected filename.
pick_model() {
    require_fzf
    local -a models=()
    mapfile -t models < <(list_models)
    if (( ${#models[@]} == 0 )); then
        warn "No .gguf models found in ${MODEL_DIR:-models}"
        return 1
    fi
    printf '%s\n' "${models[@]}" |
        fzf --height 40% --reverse --border --prompt="Select model> " || true
}

# Resolve a model name, path, or partial name to a filename/path.
# Prints the resolved name; returns 1 if nothing matched.
resolve_model() {
    local query="${1:-}"
    [[ -n "$query" ]] || return 1

    if [[ "$query" == /* && -f "$query" ]]; then
        printf '%s\n' "$query"
        return 0
    fi

    if [[ -f "${MODEL_DIR:-}/$query" ]]; then
        printf '%s\n' "$query"
        return 0
    fi

    local -a matches=() m
    while IFS= read -r m; do
        [[ "$m" == *"$query"* ]] && matches+=("$m")
    done < <(list_models)

    if (( ${#matches[@]} == 1 )); then
        printf '%s\n' "${matches[0]}"
        return 0
    fi
    if (( ${#matches[@]} > 1 )); then
        require_fzf
        printf '%s\n' "${matches[@]}" |
            fzf --height 40% --reverse --border --prompt="Multiple matches> " || true
        return 0
    fi

    return 1
}

# True when NAME is a valid named-profile variant.
_profile_variant_valid() {
    [[ "${1:-}" =~ ^[A-Za-z0-9][A-Za-z0-9_-]*$ ]]
}

# Per-model profile path. The default profile is
# config/profiles/<model-without-.gguf>.sh; a named profile is
# config/profiles/<model-without-.gguf>.<variant>.sh.
# Usage: profile_path <model> [variant]
profile_path() {
    local model="$1"
    local variant="${2-${PROFILE_VARIANT:-}}"
    local base="${model##*/}"
    base="${base%.gguf}"
    if [[ -n "$variant" && "$variant" != "default" ]]; then
        printf '%s/config/profiles/%s.%s.sh\n' "$LLM_HOME" "$base" "$variant"
    else
        printf '%s/config/profiles/%s.sh\n' "$LLM_HOME" "$base"
    fi
}

# List the named profiles installed for a model, one variant per line.
profile_variants() {
    local model="$1"
    local base="${model##*/}"
    base="${base%.gguf}"
    local dir="$LLM_HOME/config/profiles"
    local -a files=()
    shopt -s nullglob
    files=("$dir/$base".*.sh)
    shopt -u nullglob

    local file variant
    for file in "${files[@]}"; do
        variant="${file##*/}"
        variant="${variant#"$base".}"
        variant="${variant%.sh}"
        _profile_variant_valid "$variant" || continue
        printf '%s\n' "$variant"
    done
}

# Print every named profile variant for MODEL whose effective engine matches
# WANTED_ENGINE. Lets --engine find a descriptive variant such as .128k.sh.
profile_variants_for_engine() {
    local model="$1" wanted="$2" variant engine
    [[ -n "$wanted" ]] || return 0
    while IFS= read -r variant; do
        [[ -n "$variant" ]] || continue
        engine="$(
            unset ENGINE ENGINE_DEFAULT POLYSTRATA_MODEL POLYSTRATA_CONFIG STRATA_MODEL STRATA_CONFIG ENGINE_REASONING_EFFORT
            load_profile "$model" "$variant"
            engine_resolve "" "${ENGINE:-}"
        )" || continue
        [[ "$engine" == "$wanted" ]] && printf '%s\n' "$variant"
    done < <(profile_variants "$model")
}

# Print the profile variants available for a model, as an error hint.
_profile_variant_hint() {
    local model="$1"
    shift
    local id variant
    id="$(alias_for_model "$model")"
    if (( $# == 0 )); then
        err "No named profiles installed for ${model##*/}"
        return 0
    fi
    err "Available profiles for $id:"
    for variant in "$@"; do
        err "  $variant"
    done
}

# Validate a requested variant for a model and print the resolved variant name.
# Prints an empty line for the default profile. Returns 1 with an explanation
# when the request is invalid or a model with variants has no default profile.
select_profile_variant() {
    local model="$1"
    local requested="${2:-}"
    local default_profile
    default_profile="$(profile_path "$model" "")"

    local -a variants=()
    mapfile -t variants < <(profile_variants "$model")

    [[ "$requested" == "default" ]] && requested=""

    if [[ -n "$requested" ]]; then
        if ! _profile_variant_valid "$requested"; then
            err "Invalid profile name '$requested' (use letters, numbers, underscore, or dash)"
            return 1
        fi
        if [[ ! -f "$(profile_path "$model" "$requested")" ]]; then
            err "No profile '$requested' for ${model##*/}"
            _profile_variant_hint "$model" "${variants[@]}"
            return 1
        fi
        printf '%s\n' "$requested"
        return 0
    fi

    if [[ -f "$default_profile" ]]; then
        printf '\n'
        return 0
    fi
    if (( ${#variants[@]} > 0 )); then
        local id
        id="$(alias_for_model "$model")"
        err "${model##*/} has no default profile."
        err "Pick one with --profile <name> or $id@<name>:"
        _profile_variant_hint "$model" "${variants[@]}"
        return 1
    fi
    printf '\n'
    return 0
}

# Split "model@variant" into a model query and a variant name. Absolute paths
# are left alone. Prints "query<TAB>variant".
split_model_variant() {
    local query="${1:-}"
    local name="$query" variant=""
    if [[ "$query" != /* && "$query" == *@* ]]; then
        name="${query%@*}"
        variant="${query##*@}"
    fi
    printf '%s\t%s\n' "$name" "$variant"
}

# Combine a model query, an explicit --profile value, and LLM_PROFILE into the
# query and variant a command should use. Prints "query<TAB>variant". Errors
# when --profile and the @variant suffix disagree.
resolve_profile_selection() {
    local query="$1" explicit="${2:-}"
    local name variant requested
    IFS=$'\t' read -r name variant <<<"$(split_model_variant "$query")"

    if [[ -n "$explicit" && -n "$variant" && "$explicit" != "$variant" ]]; then
        err "Conflicting profiles: --profile $explicit and @$variant"
        return 1
    fi

    requested="${explicit:-$variant}"
    [[ -n "$requested" ]] || requested="${LLM_PROFILE:-}"
    printf '%s\t%s\n' "$name" "$requested"
}

load_profile() {
    local model="$1"
    local variant="${2-${PROFILE_VARIANT:-}}"
    local profile
    profile="$(profile_path "$model" "$variant")"
    PROFILE_CONTEXT_SET=0
    PROFILE_REASONING_SET=0
    if [[ -f "$profile" ]]; then
        local _prev_ctx="${CONTEXT_SIZE-__LLM_UNSET__}"
        local _prev_eff="${ENGINE_REASONING_EFFORT-__LLM_UNSET__}"
        # shellcheck source=/dev/null
        source "$profile"
        if [[ "${CONTEXT_SIZE-__LLM_UNSET__}" != "$_prev_ctx" ]] ||
            profile_has_key "$profile" CONTEXT_SIZE; then
            PROFILE_CONTEXT_SET=1
        fi
        if [[ "${ENGINE_REASONING_EFFORT-__LLM_UNSET__}" != "$_prev_eff" ]] ||
            profile_has_key "$profile" ENGINE_REASONING_EFFORT; then
            PROFILE_REASONING_SET=1
        fi
    fi
    return 0
}

# Create a profile file if it does not exist. Prints its path.
profile_init() {
    local model="$1"
    local file
    file="$(profile_path "$model")"
    if [[ -f "$file" ]]; then
        printf '%s\n' "$file"
        return 0
    fi

    mkdir -p "$(dirname "$file")"
    {
        if [[ -n "${PROFILE_VARIANT:-}" ]]; then
            printf '# Named profile %s for %s\n' "$PROFILE_VARIANT" "${model##*/}"
        else
            printf '# Per-model settings for %s\n' "${model##*/}"
        fi
        printf '# Created by llm models config. Overrides config.local.sh for this model.\n'
        printf '# Keys: %s\n\n' "$PROFILE_KEYS"
    } >"$file"
    printf '%s\n' "$file"
}

# True when KEY is explicitly set in a profile file.
profile_has_key() {
    local file="$1" key="$2"
    [[ -f "$file" ]] && grep -qE "^${key}\\+?=" "$file"
}

# Set KEY=VALUE in a model profile.
profile_set() {
    local model="$1"
    local key="${2:-}"
    shift 2 || true
    local value="$*"
    local file

    [[ " $PROFILE_KEYS " == *" $key "* ]] || {
        err "Unknown per-model key: $key"
        err "Keys: $PROFILE_KEYS"
        return 2
    }

    file="$(profile_init "$model")" || return 1
    config_set_file "$file" "$key" "$value"
}

# Remove KEY from a model profile.
profile_unset() {
    local model="$1"
    local key="${2:-}"
    local file

    [[ " $PROFILE_KEYS " == *" $key "* ]] || {
        err "Unknown per-model key: $key"
        return 2
    }

    file="$(profile_path "$model")"
    config_unset_file "$file" "$key"
}

# Delete a model profile.
profile_remove() {
    local file
    file="$(profile_path "$1")"
    rm -f "$file"
}

# Print the installed model stem matching a profile base name. A base may be
# "<stem>" or "<stem>.<variant>"; the longest installed stem wins so dotted
# model names stay unambiguous.
model_for_profile_base() {
    local base="$1"
    local -a names=()
    mapfile -t names < <(list_models)
    local best="" name stem
    for name in "${names[@]}"; do
        stem="${name%.gguf}"
        if [[ "$base" == "$stem" || "$base" == "$stem".* ]]; then
            if (( ${#stem} > ${#best} )); then
                best="$stem"
            fi
        fi
    done
    [[ -n "$best" ]] && printf '%s\n' "$best"
}

# Validate every per-model profile. Returns 1 when any profile is invalid.
validate_all_profiles() {
    local failures=0
    local -a files=()
    shopt -s nullglob
    files=("$LLM_HOME"/config/profiles/*.sh)
    shopt -u nullglob

    local file base model stem variant
    for file in "${files[@]}"; do
        base="${file##*/}"
        base="${base%.sh}"
        [[ "$base" == "example" ]] && continue

        stem="$(model_for_profile_base "$base")"
        if [[ -z "$stem" ]]; then
            warn "Profile has no matching model: ${file##*/}"
            continue
        fi
        model="${MODEL_DIR:-}/$stem.gguf"
        variant=""
        if [[ "$base" != "$stem" ]]; then
            variant="${base#"$stem".}"
        fi
        if ! ( unset ENGINE ENGINE_DEFAULT POLYSTRATA_MODEL POLYSTRATA_CONFIG STRATA_MODEL STRATA_CONFIG ENGINE_REASONING_EFFORT
            PROFILE_VARIANT="$variant"
            load_profile "$model"
            eng="$(engine_resolve "" "${ENGINE:-}")" || exit 1
            engine_validate_profile "$eng" "$model" "$variant"
        ); then
            failures=$((failures + 1))
        fi
    done

    (( failures == 0 ))
}

# Resolve a model name, path, partial name, or alias to a filename/path.
resolve_model_or_alias() {
    local query="${1:-}"
    local target

    if target="$(model_for_alias "$query")"; then
        resolve_model "$target"
        return $?
    fi
    resolve_model "$query"
}

# Resolve a model name to an absolute path. Prints the input unchanged when it
# cannot be resolved, so callers can still validate the result themselves.
absolute_model_path() {
    local model="$1"
    if [[ "$model" != /* ]]; then
        model="${MODEL_DIR:-}/$model"
    fi
    local dir
    if ! dir="$(cd "$(dirname "$model")" 2>/dev/null && pwd)"; then
        printf '%s\n' "$model"
        return 1
    fi
    printf '%s/%s\n' "$dir" "$(basename "$model")"
}

# ---------------------------------------------------------------------------
# Model aliases
#
# MODEL_ALIASES is a comma-separated list of alias=model pairs, for example:
#   MODEL_ALIASES="coder=coding-model.gguf,general=general-model.gguf"
#
# Aliases are used as llama-server --alias values, router preset section names,
# and OpenCode model IDs.
# ---------------------------------------------------------------------------

_alias_valid() {
    [[ "${1:-}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]
}

# Print alias<TAB>model for every valid entry in MODEL_ALIASES.
model_alias_entries() {
    local raw="${MODEL_ALIASES:-}"
    [[ -n "$raw" ]] || return 0

    local item alias model
    local -a items=()
    IFS=',' read -r -a items <<<"$raw"
    for item in "${items[@]}"; do
        item="${item#"${item%%[![:space:]]*}"}"
        item="${item%"${item##*[![:space:]]}"}"
        [[ -n "$item" && "$item" == *=* ]] || continue
        alias="${item%%=*}"
        model="${item#*=}"
        alias="${alias#"${alias%%[![:space:]]*}"}"
        alias="${alias%"${alias##*[![:space:]]}"}"
        model="${model#"${model%%[![:space:]]*}"}"
        model="${model%"${model##*[![:space:]]}"}"
        [[ -n "$alias" && -n "$model" ]] || continue
        printf '%s\t%s\n' "$alias" "$model"
    done
}

# Expand an alias target to a path without requiring the file to exist.
alias_model_path() {
    local model="$1"
    if [[ "$model" == /* || "$model" == */* ]]; then
        printf '%s\n' "$model"
    else
        printf '%s/%s\n' "${MODEL_DIR:-}" "$model"
    fi
}

# Turn a filename stem into a safe model ID.
sanitize_model_id() {
    local id="${1:-}"
    id="${id//[^A-Za-z0-9._-]/-}"
    id="$(printf '%s' "$id" | sed -E 's/^-+//; s/-+$//')"
    [[ -n "$id" ]] || id="model"
    printf '%s\n' "$id"
}

# Print the configured alias for a model, or its sanitized filename stem.
alias_for_model() {
    local model="$1"
    local base model_path alias target
    base="${model##*/}"
    base="${base%.gguf}"
    model_path="$(absolute_model_path "$model" 2>/dev/null)" || model_path="$model"

    while IFS=$'\t' read -r alias target; do
        local target_path
        target_path="$(alias_model_path "$target")"
        if [[ "$target" == "$base" ||
            "$target" == "$model" ||
            "$target" == "${model##*/}" ||
            "$target_path" == "$model" ||
            "$target_path" == "$model_path" ]]; then
            printf '%s\n' "$alias"
            return 0
        fi
    done < <(model_alias_entries)

    sanitize_model_id "$base"
}

# Print the model configured for an alias.
model_for_alias() {
    local wanted="$1" alias target
    while IFS=$'\t' read -r alias target; do
        if [[ "$alias" == "$wanted" ]]; then
            printf '%s\n' "$target"
            return 0
        fi
    done < <(model_alias_entries)
    return 1
}

# Validate MODEL_ALIASES, or the value passed as the first argument.
validate_aliases() {
    local raw="${1:-${MODEL_ALIASES:-}}"
    local failures=0
    local -A seen=()

    if [[ -z "$raw" ]]; then
        return 0
    fi

    local item alias target path
    local -a items=()
    IFS=',' read -r -a items <<<"$raw"
    for item in "${items[@]}"; do
        item="${item#"${item%%[![:space:]]*}"}"
        item="${item%"${item##*[![:space:]]}"}"
        [[ -n "$item" ]] || continue
        if [[ "$item" != *=* ]]; then
            err "Invalid MODEL_ALIASES entry (expected alias=model): $item"
            failures=$((failures + 1))
            continue
        fi
        alias="${item%%=*}"
        target="${item#*=}"
        alias="${alias#"${alias%%[![:space:]]*}"}"
        alias="${alias%"${alias##*[![:space:]]}"}"
        target="${target#"${target%%[![:space:]]*}"}"
        target="${target%"${target##*[![:space:]]}"}"

        if ! _alias_valid "$alias"; then
            err "Invalid model alias '$alias' (use letters, numbers, dot, underscore, or dash)"
            failures=$((failures + 1))
        elif [[ -n "${seen[$alias]:-}" ]]; then
            err "Duplicate model alias: $alias"
            failures=$((failures + 1))
        else
            seen[$alias]=1
        fi

        path="$(alias_model_path "$target")"
        if [[ -z "$target" || ! -f "$path" ]]; then
            err "Alias '$alias' points to a missing model: ${path:-$target}"
            failures=$((failures + 1))
        fi
    done

    (( failures == 0 ))
}

# Read the context size for a model, honoring its profile.
# Usage: context_for_model <model> [variant]
context_for_model() {
    local model="$1"
    local variant="${2-${PROFILE_VARIANT:-}}"
    (
        PROFILE_VARIANT="$variant"
        load_profile "$model"
        printf '%s' "${CONTEXT_SIZE:-}"
    )
}

# Print one row per model profile:
#   id<TAB>display<TAB>context<TAB>model-path<TAB>variant
# The default profile uses the plain alias. A model with named profiles yields
# one row per variant; when the model also has a default profile, that row
# comes first. A model with no profile at all yields one plain row.
list_model_entries() {
    local query="${1:-}"
    local query_variant=""
    local -a files=()
    local model_dir="${MODEL_DIR:-}"

    if [[ -n "$query" ]]; then
        IFS=$'\t' read -r query query_variant <<<"$(split_model_variant "$query")"
        local resolved
        resolved="$(resolve_model_or_alias "$query")" || return 1
        [[ -n "$resolved" ]] || return 1
        resolved="$(absolute_model_path "$resolved")" || return 1
        [[ -f "$resolved" ]] || {
            err "Model not found: $resolved"
            return 1
        }
        files=("$resolved")
    else
        local -a names=()
        mapfile -t names < <(list_models)
        if (( ${#names[@]} == 0 )); then
            err "No .gguf models found in ${MODEL_DIR:-models}"
            return 1
        fi
        if [[ "$model_dir" != /* ]]; then
            model_dir="$(cd "$model_dir" 2>/dev/null && pwd)" || {
                err "Unable to resolve model directory: $MODEL_DIR"
                return 1
            }
        fi
        local name
        for name in "${names[@]}"; do
            files+=("$model_dir/$name")
        done
    fi

    local -A seen=()
    local file base_id id stem variant context display
    local -a variants=()
    for file in "${files[@]}"; do
        base_id="$(alias_for_model "$file")"
        stem="${file##*/}"
        stem="${stem%.gguf}"

        mapfile -t variants < <(profile_variants "$file")

        # An explicit model@variant selection narrows the output to that one
        # profile instead of expanding every variant.
        if [[ -n "$query_variant" ]]; then
            if ! _profile_variant_valid "$query_variant" ||
                [[ ! -f "$(profile_path "$file" "$query_variant")" ]]; then
                err "No profile '$query_variant' for ${file##*/}"
                _profile_variant_hint "$file" "${variants[@]}"
                return 1
            fi
            id="$base_id.$query_variant"
            if [[ -n "${seen[$id]:-}" ]]; then
                err "Duplicate model ID '$id' for $file and ${seen[$id]}"
                return 1
            fi
            seen[$id]="$file"
            context="$(context_for_model "$file" "$query_variant")"
            [[ "$context" =~ ^[0-9]+$ ]] || context=""
            printf '%s\t%s\t%s\t%s\t%s\n' \
                "$id" "$id ($stem)" "$context" "$file" "$query_variant"
            continue
        fi

        if [[ -f "$(profile_path "$file" "")" || ${#variants[@]} -eq 0 ]]; then
            id="$base_id"
            if [[ "$id" == "$stem" ]]; then
                display="$stem"
            else
                display="$id ($stem)"
            fi
            if [[ -n "${seen[$id]:-}" ]]; then
                err "Duplicate model ID '$id' for $file and ${seen[$id]}"
                return 1
            fi
            seen[$id]="$file"
            context="$(context_for_model "$file" "")"
            [[ "$context" =~ ^[0-9]+$ ]] || context=""
            printf '%s\t%s\t%s\t%s\t%s\n' "$id" "$display" "$context" "$file" ""
        fi

        for variant in "${variants[@]}"; do
            id="$base_id.$variant"
            if [[ -n "${seen[$id]:-}" ]]; then
                err "Duplicate model ID '$id' for $file and ${seen[$id]}"
                return 1
            fi
            seen[$id]="$file"
            context="$(context_for_model "$file" "$variant")"
            [[ "$context" =~ ^[0-9]+$ ]] || context=""
            printf '%s\t%s\t%s\t%s\t%s\n' \
                "$id" "$id ($stem)" "$context" "$file" "$variant"
        done
    done
}

# Build a router preset exposing every installed model profile. Alias entries
# become preset section names; named profiles add a .<variant> suffix.
write_router_preset() {
    local path="$1"

    local entries
    entries="$(list_model_entries)" || return 1

    local tmp
    tmp="$(mktemp "${path}.XXXXXX")" || {
        err "Unable to create temporary file for $path"
        return 1
    }

    local id display context resolved variant body profile body_rc
    {
        printf '# Generated by llm-launcher. Do not edit.\n'
        printf 'version = 1\n\n'
        while IFS=$'\t' read -r id display context resolved variant; do
            [[ -n "$id" ]] || continue
            profile="$(profile_path "$resolved" "$variant")"
            # Each section is self-contained so a profile override cannot
            # inherit an incompatible global split setting. Non-llama.cpp
            # profiles are served separately and are not router entries.
            body_rc=0
            body="$(
                unset ENGINE ENGINE_DEFAULT POLYSTRATA_MODEL POLYSTRATA_CONFIG STRATA_MODEL STRATA_CONFIG ENGINE_REASONING_EFFORT
                PROFILE_VARIANT="$variant"
                load_profile "$resolved"
                eng="$(engine_resolve "" "${ENGINE:-}")" || exit 1
                [[ "$eng" == "llama.cpp" ]] || exit 2
                apply_cli_overrides
                validate_gpu_config || exit 1
                preset_runtime_lines || exit 1
            )" || body_rc=$?
            if (( body_rc == 2 )); then
                continue
            fi
            if (( body_rc != 0 )); then
                err "Invalid runtime settings for $id"
                [[ -f "$profile" ]] && err "Check profile: $profile"
                rm -f "$tmp"
                return 1
            fi

            printf '[%s]\n' "$id"
            printf 'model = %s\n' "$resolved"
            if [[ -n "$body" ]]; then
                printf '%s\n' "$body"
            fi
            printf '\n'
        done <<<"$entries"
    } >"$tmp" || {
        rm -f "$tmp"
        return 1
    }

    mv -- "$tmp" "$path"
}

# ---------------------------------------------------------------------------
# Device helpers
# ---------------------------------------------------------------------------

# Print device rows: ID<TAB>description<TAB>free_mib<TAB>total_mib
# Set LLM_DEVICES_FIXTURE to a file to test parsing without GPU hardware.
llama_devices() {
    local input=""
    if [[ -n "${LLM_DEVICES_FIXTURE:-}" && -f "$LLM_DEVICES_FIXTURE" ]]; then
        input="$(cat "$LLM_DEVICES_FIXTURE")"
    elif [[ -x "${LLAMA_BIN:-}" ]]; then
        input="$("$LLAMA_BIN" --list-devices 2>/dev/null || true)"
    fi

    local line id desc free total
    while IFS= read -r line; do
        [[ "$line" =~ ^[[:space:]]+([A-Za-z0-9_.-]+):[[:space:]]*(.*)$ ]] || continue
        id="${BASH_REMATCH[1]}"
        desc="${BASH_REMATCH[2]}"
        free=""
        total=""
        if [[ "$desc" =~ \(([0-9]+)[[:space:]]*MiB,[[:space:]]*([0-9]+)[[:space:]]*MiB[[:space:]]+free\) ]]; then
            total="${BASH_REMATCH[1]}"
            free="${BASH_REMATCH[2]}"
        fi
        printf '%s\t%s\t%s\t%s\n' "$id" "$desc" "$free" "$total"
    done <<<"$input"
}

# True when the device value means CPU-only offload.
device_is_cpu() {
    [[ "${1:-}" == "none" || "${1:-}" == "cpu" ]]
}

# True when every comma-separated device ID is known.
validate_device_list() {
    local csv="${1:-}"
    [[ -z "$csv" ]] && return 0
    device_is_cpu "$csv" && return 0

    local -a known=() ids=()
    mapfile -t known < <(llama_devices | cut -f1)
    IFS=',' read -r -a ids <<<"$csv"
    local id k found
    for id in "${ids[@]}"; do
        found=0
        for k in "${known[@]}"; do
            [[ "$id" == "$k" ]] && found=1
        done
        (( found )) || return 1
    done
    return 0
}

# Compute a tensor split proportional to free VRAM, e.g. "3,1".
auto_tensor_split() {
    local csv="${1:-}"
    [[ -n "$csv" ]] || return 1

    local -A free_map=()
    local id desc free total
    while IFS=$'\t' read -r id desc free total; do
        free_map["$id"]="$free"
    done < <(llama_devices)

    local -a ids=() frees=() parts=()
    IFS=',' read -r -a ids <<<"$csv"
    local min=0 f
    for id in "${ids[@]}"; do
        f="${free_map[$id]:-}"
        [[ "$f" =~ ^[0-9]+$ ]] || return 1
        frees+=("$f")
        if (( min == 0 || f < min )); then
            min="$f"
        fi
    done
    (( min > 0 )) || return 1

    for f in "${frees[@]}"; do
        local ratio=$(( (f + min / 2) / min ))
        (( ratio < 1 )) && ratio=1
        parts+=("$ratio")
    done

    local IFS=','
    printf '%s' "${parts[*]}"
}

# Interactive device picker. Prints a comma-separated device list, or "none"
# for CPU only. Returns 1 when no devices exist or the selection is cancelled.
select_devices() {
    require_fzf
    local -a rows=() choices=()
    mapfile -t rows < <(llama_devices)
    if (( ${#rows[@]} == 0 )); then
        warn "No devices reported by llama.cpp (CPU-only build or no GPU)."
        return 1
    fi

    choices+=("CPU only")
    local row id desc free total
    for row in "${rows[@]}"; do
        IFS=$'\t' read -r id desc free total <<<"$row"
        choices+=("$id|$desc")
    done

    local -a selection=()
    mapfile -t selection < <(
        printf '%s\n' "${choices[@]}" |
            fzf --multi --height 40% --reverse --border --prompt="Devices (TAB to multi-select)> " || true
    )
    (( ${#selection[@]} > 0 )) || return 1

    local -a ids=()
    local choice
    for choice in "${selection[@]}"; do
        [[ "$choice" == "CPU only" ]] && { ids=(); break; }
        ids+=("${choice%%|*}")
    done

    if (( ${#ids[@]} == 0 )); then
        printf 'none\n'
    else
        local IFS=','
        printf '%s\n' "${ids[*]}"
    fi
    return 0
}

# Validate split-related settings. Prints an error and returns 1 on failure.
validate_gpu_config() {
    local csv="${DEVICE:-}"
    local split="${SPLIT_MODE:-layer}"

    case "$split" in
        none|layer|row|tensor) ;;
        *)
            err "Invalid SPLIT_MODE: $split (use none, layer, row, or tensor)"
            return 1
            ;;
    esac

    if [[ -n "$csv" ]] && ! validate_device_list "$csv"; then
        err "Unknown device in DEVICE: $csv"
        # The device listing drops backend stderr; surface a load failure so a
        # wedged or broken backend is not mistaken for a bad device name.
        local backend_err
        backend_err="$("$LLAMA_BIN" --list-devices 2>&1 >/dev/null | grep -iE "failed to initialize|error" | head -3 || true)"
        [[ -n "$backend_err" ]] && err "$backend_err"
        return 1
    fi

    # Split settings only apply when more than one device is selected.
    if [[ -n "${TENSOR_SPLIT:-}" && "$csv" == *,* ]]; then
        local -a ids=() parts=()
        IFS=',' read -r -a ids <<<"$csv"
        IFS=',' read -r -a parts <<<"$TENSOR_SPLIT"
        local p
        for p in "${parts[@]}"; do
            [[ "$p" =~ ^[0-9]+([.][0-9]+)?$ ]] || {
                err "TENSOR_SPLIT must be a comma-separated number list: $TENSOR_SPLIT"
                return 1
            }
        done
        if (( ${#ids[@]} > 0 && ${#ids[@]} != ${#parts[@]} )); then
            err "TENSOR_SPLIT has ${#parts[@]} values but DEVICE has ${#ids[@]} devices"
            return 1
        fi
    fi

    if [[ -n "${MAIN_GPU:-}" && ! "$MAIN_GPU" =~ ^[0-9]+$ ]]; then
        err "MAIN_GPU must be a number"
        return 1
    fi

    validate_reasoning_args
}

# Thinking can consume the whole output budget, leaving no answer. The floor
# guarantees a minimum output length, so the thinking budget must be lower than
# that floor. Unrestricted (-1) thinking with a floor is the same trap.
# Usage: called by validate_gpu_config; reads EXTRA_ARGS.
validate_reasoning_args() {
    local -a extra=()
    collect_extra_args extra
    (( ${#extra[@]} > 0 )) || return 0

    local budget="" floor="" have_budget=0 thinking_off=0 i
    for (( i = 0; i < ${#extra[@]}; i++ )); do
        case "${extra[$i]}" in
            --reasoning-budget)
                have_budget=1
                budget="${extra[$((i + 1))]:-}"
                ;;
            --reasoning-budget=*)
                have_budget=1
                budget="${extra[$i]#*=}"
                ;;
            --reasoning-max-tokens-floor)
                floor="${extra[$((i + 1))]:-}"
                ;;
            --reasoning-max-tokens-floor=*)
                floor="${extra[$i]#*=}"
                ;;
            --reasoning)
                [[ "${extra[$((i + 1))]:-}" == "off" ]] && thinking_off=1
                ;;
            --reasoning=off)
                thinking_off=1
                ;;
        esac
    done

    (( thinking_off )) && return 0
    [[ "$floor" =~ ^[0-9]+$ ]] || return 0
    (( floor > 0 )) || return 0

    if (( ! have_budget )) || [[ "$budget" == "-1" ]] || [[ -z "$budget" ]]; then
        err "--reasoning-max-tokens-floor $floor requires a --reasoning-budget lower than $floor"
        err "Unrestricted thinking can consume the guaranteed output and return no answer."
        return 1
    fi
    if [[ ! "$budget" =~ ^[0-9]+$ ]]; then
        err "Invalid --reasoning-budget value: $budget"
        return 1
    fi
    if (( budget >= floor )); then
        err "--reasoning-budget $budget must be lower than --reasoning-max-tokens-floor $floor"
        err "Thinking would consume the guaranteed output and return no answer."
        return 1
    fi
    return 0
}

# ---------------------------------------------------------------------------
# Argument builders
# ---------------------------------------------------------------------------

# Expand EXTRA_ARGS into an array, accepting either a string or a bash array.
collect_extra_args() {
    local out_var="$1"
    local -n out="$out_var"
    out=()

    if [[ "$(declare -p EXTRA_ARGS 2>/dev/null)" == declare\ -a* ]]; then
        out=("${EXTRA_ARGS[@]}")
    elif [[ -n "${EXTRA_ARGS:-}" ]]; then
        local -a parsed=()
        read -r -a parsed <<<"$EXTRA_ARGS"
        out=("${parsed[@]}")
    fi
    return 0
}

# Print EXTRA_ARGS as one space-separated string.
extra_args_string() {
    local -a extra=()
    collect_extra_args extra
    local IFS=' '
    printf '%s' "${extra[*]}"
}

# Convert EXTRA_ARGS entries to router preset keys.
# Examples: "-ctk q4_0" -> "ctk = q4_0", "--no-mmap" -> "no-mmap = true".
preset_extra_lines() {
    local -a extra=("$@")
    local -A seen=()
    local i=0 token key value next

    while (( i < ${#extra[@]} )); do
        token="${extra[$i]}"
        case "$token" in
            --*=*)
                key="${token%%=*}"
                key="${key#--}"
                value="${token#*=}"
                ;;
            -*)
                key="${token#-}"
                key="${key#-}"
                value="true"
                if (( i + 1 < ${#extra[@]} )); then
                    next="${extra[$((i + 1))]}"
                    if [[ "$next" != -* || "$next" =~ ^-[0-9] ]]; then
                        value="$next"
                        i=$((i + 1))
                    fi
                fi
                ;;
            *)
                err "EXTRA_ARGS: cannot convert '$token' to a router preset option"
                return 1
                ;;
        esac

        if [[ -z "$key" ]]; then
            err "EXTRA_ARGS: empty option name in '$token'"
            return 1
        fi
        if [[ -n "${seen[$key]:-}" ]]; then
            err "EXTRA_ARGS: repeated option '$key' is not supported in router mode"
            return 1
        fi
        seen["$key"]=1
        printf '%s = %s\n' "$key" "$value"
        i=$((i + 1))
    done
    return 0
}

# Emit the current runtime settings as router preset INI lines.
preset_runtime_lines() {
    [[ -n "${NGL:-}" ]] && printf 'n-gpu-layers = %s\n' "$NGL"
    [[ -n "${CONTEXT_SIZE:-}" ]] && printf 'c = %s\n' "$CONTEXT_SIZE"
    [[ -n "${THREADS:-}" ]] && printf 'threads = %s\n' "$THREADS"
    [[ -n "${THREADS_BATCH:-}" ]] && printf 'threads-batch = %s\n' "$THREADS_BATCH"
    [[ -n "${FLASH_ATTN:-}" ]] && printf 'flash-attn = %s\n' "$FLASH_ATTN"
    [[ -n "${PARALLEL:-}" ]] && printf 'parallel = %s\n' "$PARALLEL"

    if [[ -n "${DEVICE:-}" ]]; then
        if device_is_cpu "$DEVICE"; then
            printf 'device = none\n'
        else
            printf 'device = %s\n' "$DEVICE"
            if [[ "$DEVICE" == *,* ]]; then
                [[ -n "${SPLIT_MODE:-}" ]] && printf 'split-mode = %s\n' "$SPLIT_MODE"
                [[ -n "${TENSOR_SPLIT:-}" ]] && printf 'tensor-split = %s\n' "$TENSOR_SPLIT"
                [[ -n "${MAIN_GPU:-}" ]] && printf 'main-gpu = %s\n' "$MAIN_GPU"
            fi
        fi
    fi
    [[ -n "${FIT:-}" ]] && printf 'fit = %s\n' "$FIT"

    [[ -n "${TEMP:-}" ]] && printf 'temp = %s\n' "$TEMP"
    [[ -n "${TOP_P:-}" ]] && printf 'top-p = %s\n' "$TOP_P"

    local -a extra=()
    collect_extra_args extra
    if (( ${#extra[@]} > 0 )); then
        preset_extra_lines "${extra[@]}" || return 1
    fi
    return 0
}

# build_runtime_args <out-array-name>
# Model/runtime options shared by llama-cli, and single-model llama-server.
build_runtime_args() {
    local out_var="$1"
    local -n out="$out_var"

    out=()

    [[ -n "${NGL:-}" ]] && out+=(-ngl "$NGL")
    [[ -n "${CONTEXT_SIZE:-}" ]] && out+=(-c "$CONTEXT_SIZE")
    [[ -n "${THREADS:-}" ]] && out+=(-t "$THREADS")
    [[ -n "${THREADS_BATCH:-}" ]] && out+=(-tb "$THREADS_BATCH")
    [[ -n "${FLASH_ATTN:-}" ]] && out+=(-fa "$FLASH_ATTN")
    [[ -n "${PARALLEL:-}" && "${PARALLEL}" != "1" ]] && out+=(-np "$PARALLEL")

    if [[ -n "${DEVICE:-}" ]]; then
        if device_is_cpu "$DEVICE"; then
            out+=(--device none)
        else
            out+=(--device "$DEVICE")
            if [[ "$DEVICE" == *,* ]]; then
                [[ -n "${SPLIT_MODE:-}" ]] && out+=(--split-mode "$SPLIT_MODE")
                [[ -n "${TENSOR_SPLIT:-}" ]] && out+=(--tensor-split "$TENSOR_SPLIT")
                [[ -n "${MAIN_GPU:-}" ]] && out+=(--main-gpu "$MAIN_GPU")
            fi
        fi
    fi
    [[ -n "${FIT:-}" ]] && out+=(--fit "$FIT")

    [[ -n "${TEMP:-}" ]] && out+=(--temp "$TEMP")
    [[ -n "${TOP_P:-}" ]] && out+=(--top-p "$TOP_P")

    local -a extra=()
    collect_extra_args extra
    if (( ${#extra[@]} > 0 )); then
        out+=("${extra[@]}")
    fi
    return 0
}

# build_llama_args <out-array-name> <model-path>
build_llama_args() {
    local out_var="$1"
    local model="$2"
    local -n out="$out_var"

    local -a runtime=()
    build_runtime_args runtime
    out=(-m "$model" "${runtime[@]}")
}

# build_server_args <out-array-name> <model-path>
build_server_args() {
    local out_var="$1"
    local model="$2"
    local -n out="$out_var"

    build_llama_args "$out_var" "$model"

    # build_runtime_args skips -np for 1 because llama-cli has no slots.
    [[ "${PARALLEL:-}" == "1" ]] && out+=(-np 1)

    out+=(--host "${SERVER_HOST:-127.0.0.1}" --port "${SERVER_PORT:-9931}")
    [[ -n "${SERVER_API_KEY:-}" ]] && out+=(--api-key "$SERVER_API_KEY")

    if [[ "${SERVER_AGENT:-false}" == "true" ]]; then
        out+=(--agent)
    elif [[ -n "${SERVER_TOOLS:-}" ]]; then
        out+=(--tools "$SERVER_TOOLS")
    fi

    [[ -n "${MCP_CONFIG:-}" ]] && out+=(--mcp-servers-config "$MCP_CONFIG")
    return 0
}

# ---------------------------------------------------------------------------
# Launch helper
# ---------------------------------------------------------------------------

# Build the full llama-cli argv for a model.
# prepare_launch <args-var> <resolved-model-var> <model-query> [profile]
prepare_launch() {
    local args_var="$1"
    local model_var="$2"
    local query="$3"
    local explicit="${4:-}"
    local -n _args="$args_var"
    local -n _resolved="$model_var"

    local name variant selection
    selection="$(resolve_profile_selection "$query" "$explicit")" || return 1
    IFS=$'\t' read -r name variant <<<"$selection"
    [[ -n "$name" ]] || {
        err "No model selected."
        return 1
    }

    local resolved
    resolved="$(resolve_model_or_alias "$name")" || return 1
    [[ -n "$resolved" ]] || return 1

    if [[ "$resolved" != /* ]]; then
        resolved="${MODEL_DIR:-}/$resolved"
    fi
    [[ -f "$resolved" ]] || return 1
    [[ -x "${LLAMA_BIN:-}" ]] || {
        err "llama.cpp is not built. Run ./setup.sh"
        return 1
    }

    PROFILE_VARIANT="$(select_profile_variant "$resolved" "$variant")" || return 1
    load_profile "$resolved"
    apply_cli_overrides
    local effective_engine
    effective_engine="$(engine_resolve "" "${ENGINE:-}")" || return 1
    if [[ "$effective_engine" != "llama.cpp" ]]; then
        err "llm launch only supports llama.cpp profiles (this profile uses $effective_engine)."
        err "Use 'llm serve' for the $effective_engine engine."
        return 1
    fi
    validate_gpu_config || return 1

    local -a built=()
    build_llama_args built "$resolved"

    if [[ "${MEMORY_ENABLED:-false}" == "true" ]]; then
        [[ -f "${MEMORY_FILE:-}" ]] || {
            err "Memory is enabled but the file is missing: ${MEMORY_FILE:-unset}"
            return 1
        }
        built+=(--system-prompt-file "$MEMORY_FILE")
    fi

    _resolved="$resolved"
    _args=("${built[@]}")
}

# launch_model <name-or-path> [extra llama-cli args...]
launch_model() {
    [[ $# -ge 1 ]] || die "launch_model: missing model"
    local query="$1"
    shift

    local resolved=""
    local -a args=()
    prepare_launch args resolved "$query" || die "Unable to launch model: $query"

    exec "$LLAMA_BIN" "${args[@]}" "$@"
}

# Remove a key from a config-style file.
config_unset_file() {
    local file="${1:-}"
    local key="${2:-}"
    [[ -n "$file" ]] || die "config_unset_file: missing file"
    [[ "$key" =~ ^[A-Z_][A-Z0-9_]*$ ]] || die "Invalid config key: $key"
    [[ -f "$file" ]] || return 0

    local tmp
    tmp="$(mktemp "${file}.XXXXXX")" || die "Unable to create temporary file"
    grep -v "^${key}=" "$file" >"$tmp" || true
    mv "$tmp" "$file"
}

# Remove a key from the local (global) config file.
config_unset() {
    config_unset_file "$LLM_CONFIG" "${1:-}"
}

config_is_set() {
    [[ -f "$LLM_CONFIG" ]] && grep -q "^${1}=" "$LLM_CONFIG"
}

# Load engine adapters so tests and helpers that source common.sh directly
# also have engine_* dispatch available (llm sources them again after config).
if [[ -d "$_COMMON_DIR/engines" ]]; then
    for _llm_engine_file in "$_COMMON_DIR"/engines/*.sh; do
        [[ -e "$_llm_engine_file" ]] || continue
        # shellcheck source=/dev/null
        source "$_llm_engine_file"
    done
    unset _llm_engine_file
fi
