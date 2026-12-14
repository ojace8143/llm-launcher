#!/usr/bin/env bash
# `llm models` — list and fetch models.

cmd_models() {
    local sub="${1:-list}"
    [[ $# -gt 0 ]] && shift

    case "$sub" in
        -h|--help|help) help_models ;;
        list|"") models_list ;;
        default) config_default ;;
        download) models_download "$@" ;;
        add) models_add "$@" ;;
        remove|rm) models_remove "$@" ;;
        info) models_info "$@" ;;
        config|profile) models_config "$@" ;;
        alias) models_alias "$@" ;;
        aliases) models_aliases ;;
        *)
            err "Unknown models option: $sub"
            help_models
            return 2
            ;;
    esac
}

models_list() {
    local -a models=()
    mapfile -t models < <(list_models)

    section "Models"
    printf '  %-18s %s\n' "Directory" "${MODEL_DIR:-unset}"
    if (( ${#models[@]} == 0 )); then
        warn "No .gguf models found."
        return 0
    fi

    # Map model filename to its configured codename (alias).
    local -A codenames=()
    local alias target
    while IFS=$'\t' read -r alias target; do
        [[ -n "$alias" && -n "$target" ]] || continue
        codenames["${target##*/}"]="$alias"
    done < <(model_alias_entries)

    local default="${DEFAULT_MODEL:-(none)}"
    local default_name=""
    local default_model="${DEFAULT_MODEL%@*}"
    if [[ -n "$default_model" ]]; then
        default_name="${codenames[$default_model]:-}"
    fi
    [[ -n "$default_name" ]] && default+=" [$default_name]"
    printf '  %-18s %s\n' "Default" "$default"
    echo

    local m marker v
    local -a variants=()
    for m in "${models[@]}"; do
        marker=""
        if [[ -n "${codenames[$m]:-}" ]]; then
            marker+=" ${CYAN}[${codenames[$m]}]${NC}"
        fi
        [[ -f "$(profile_path "$m" "")" ]] && marker+=" ${DIM}[profile]${NC}"
        if [[ "$m" == "$default_model" ]]; then
            printf '  %s* %s%s%s\n' "$GREEN" "$m" "$NC" "$marker"
        else
            printf '    %s%s\n' "$m" "$marker"
        fi

        mapfile -t variants < <(profile_variants "$m")
        for v in "${variants[@]}"; do
            printf '        %s- %s%s\n' "$DIM" "$v" "$NC"
        done
    done
    printf '\n  %sNamed profiles: <model>@<variant> or llm serve <model> --profile <variant>%s\n' "$DIM" "$NC"
    printf '  %sConfigure per model with: llm models config <model>%s\n' "$DIM" "$NC"
}

models_download() {
    local url="${1:-}"
    if [[ -z "$url" ]]; then
        err "Usage: llm models download <url>"
        return 2
    fi

    local filename="${url##*/}"
    filename="${filename%%\?*}"
    [[ "$filename" == *.gguf ]] || {
        err "URL does not look like a .gguf file: $filename"
        return 2
    }

    mkdir -p "$MODEL_DIR" || die "Unable to create $MODEL_DIR"
    info "Downloading $filename"
    curl -fL --retry 3 --progress-bar -o "$MODEL_DIR/$filename" "$url" ||
        die "Download failed"
    info "Saved to $MODEL_DIR/$filename"
}

models_add() {
    local link=0 path=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --link|-l) link=1 ;;
            -h|--help) help_models; return 0 ;;
            *) path="$1" ;;
        esac
        shift
    done

    [[ -n "$path" ]] || { err "Usage: llm models add <path> [--link]"; return 2; }
    [[ -f "$path" ]] || { err "File not found: $path"; return 1; }
    [[ "$path" == *.gguf ]] || { err "Not a .gguf file: $path"; return 2; }

    mkdir -p "$MODEL_DIR" || die "Unable to create $MODEL_DIR"
    local name="${path##*/}"
    local dest="$MODEL_DIR/$name"
    [[ ! -e "$dest" ]] || { err "Already exists: $dest"; return 1; }

    if (( link )); then
        ln -s "$(cd "$(dirname "$path")" && pwd)/$name" "$dest"
        info "Linked: $dest"
    else
        info "Copying $name..."
        cp "$path" "$dest" || die "Copy failed"
        info "Added: $dest"
    fi
}

models_remove() {
    local assume_yes=0 keep_profiles=0
    local -a targets=()
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help) help_models; return 0 ;;
            -y|--yes) assume_yes=1 ;;
            --keep-profiles) keep_profiles=1 ;;
            -*) err "Unknown remove option: $1"; return 2 ;;
            *) targets+=("$1") ;;
        esac
        shift
    done

    if (( ${#targets[@]} == 0 )); then
        if [[ ! -t 0 || ! -t 1 ]]; then
            err "Usage: llm models remove <model>[@<variant>] [...]"
            err "Run it in a terminal for the interactive picker."
            return 2
        fi
        models_remove_pick "$keep_profiles" "$assume_yes"
        return $?
    fi

    local rc=0 target
    for target in "${targets[@]}"; do
        models_remove_target "$target" "$keep_profiles" || rc=1
    done
    return "$rc"
}

# Resolve without ever opening the fzf picker. Used while probing dotted names.
_models_remove_resolve_quiet() {
    local out
    out="$(resolve_model_or_alias "$1" </dev/null 2>/dev/null)" || return 1
    [[ -n "$out" ]] || return 1
    printf '%s\n' "$out"
}

# Interpret TARGET as "<model>.<variant>" when it did not resolve directly.
# Prints "<model-path>\t<variant>", but only when that exact profile exists.
_models_remove_dotted() {
    local target="$1"
    [[ "$target" != /* && "$target" == *.* ]] || return 1

    local rest="$target" base variant resolved
    local -a matches=()
    while [[ "$rest" == *.* ]]; do
        base="${rest%.*}"
        variant="${rest##*.}"
        rest="$base"
        [[ -n "$base" && -n "$variant" ]] || continue
        _profile_variant_valid "$variant" || continue
        resolved="$(_models_remove_resolve_quiet "$base")" || continue
        resolved="$(absolute_model_path "$resolved")" || continue
        [[ -f "$(profile_path "$resolved" "$variant")" ]] || continue
        matches+=("$resolved"$'\t'"$variant")
    done

    if (( ${#matches[@]} == 0 )); then
        return 1
    fi
    if (( ${#matches[@]} > 1 )); then
        err "Ambiguous profile target: $target"
        local m
        for m in "${matches[@]}"; do
            IFS=$'\t' read -r resolved variant <<<"$m"
            err "  $(alias_for_model "$resolved").$variant"
        done
        return 2
    fi
    printf '%s\n' "${matches[0]}"
}

models_remove_target() {
    local target="$1" keep_profiles="${2:-0}"
    local name variant resolved line rc=0

    IFS=$'\t' read -r name variant <<<"$(split_model_variant "$target")"

    if resolved="$(resolve_model_or_alias "$name")" && [[ -n "$resolved" ]]; then
        resolved="$(absolute_model_path "$resolved")" || {
            err "Unable to resolve model path: $resolved"
            return 1
        }
        if [[ -n "$variant" ]]; then
            models_remove_profile "$resolved" "$variant"
        else
            models_remove_model "$resolved" "$keep_profiles"
        fi
        return $?
    fi

    line="$(_models_remove_dotted "$target")" || rc=$?
    if (( rc == 0 )); then
        IFS=$'\t' read -r resolved variant <<<"$line"
        models_remove_profile "$resolved" "$variant"
        return $?
    fi
    if (( rc == 2 )); then
        return 1
    fi

    err "Model not found: $target"
    return 1
}

# Warn when the running server is using the model or profile being removed.
_models_remove_active_warning() {
    local model="$1" variant="${2-}"
    local metafile="${RUN_DIR:-$LLM_HOME/run}/server.meta"
    [[ -f "$metafile" ]] || return 0

    local mode desc profile
    IFS=$'\t' read -r mode _ desc _ _ _ profile <"$metafile" || true
    [[ "${mode:-}" == "single" ]] || return 0
    [[ -n "${desc:-}" && "$desc" == *"${model##*/}"* ]] || return 0

    local wanted="$variant"
    [[ "$wanted" == "default" ]] && wanted=""
    if [[ -n "$wanted" && "${profile:-}" != "$wanted" ]]; then
        return 0
    fi

    if [[ -n "${profile:-}" ]]; then
        warn "The running server is using profile '${profile}' of this model."
    else
        warn "The running server is using this model."
    fi
    warn "It keeps the loaded weights until 'llm serve restart'."
    return 0
}

models_remove_profile() {
    local model="$1" variant="$2"
    local file

    if ! _profile_variant_valid "$variant"; then
        err "Invalid profile name '$variant' (use letters, numbers, underscore, or dash)"
        return 2
    fi

    file="$(profile_path "$model" "$variant")"
    if [[ ! -f "$file" ]]; then
        if [[ "$variant" == "default" ]]; then
            err "No default profile for ${model##*/}"
        else
            err "No profile '$variant' for ${model##*/}"
        fi
        local -a variants=()
        mapfile -t variants < <(profile_variants "$model")
        local v
        if (( ${#variants[@]} > 0 )); then
            err "Available profiles for $(alias_for_model "$model"):"
            for v in "${variants[@]}"; do
                err "  $v"
            done
        fi
        if [[ -f "$(profile_path "$model" "")" ]]; then
            err "  default"
        fi
        return 1
    fi

    _models_remove_active_warning "$model" "$variant"

    rm -f "$file" || die "Unable to remove $file"
    info "Removed profile: $file"

    local base="${model##*/}" wanted="$variant"
    [[ "$wanted" == "default" ]] && wanted=""

    local default_hit=0
    if [[ -n "$wanted" ]]; then
        if [[ "${DEFAULT_MODEL:-}" == "$base@$wanted" ||
            "${DEFAULT_MODEL:-}" == "$base.$wanted" ]]; then
            default_hit=1
        fi
    elif [[ "${DEFAULT_MODEL:-}" == "$base" ]]; then
        default_hit=1
    fi
    if (( default_hit )); then
        config_set DEFAULT_MODEL ""
        info "Default model cleared"
    fi

    if [[ -z "$wanted" ]]; then
        local -a remaining=()
        mapfile -t remaining < <(profile_variants "$model")
        if (( ${#remaining[@]} > 0 )); then
            warn "No default profile left for ${model##*/}; select a variant with @<variant>."
        fi
    fi
}

# List every profile file that belongs to MODEL, default first.
models_remove_profile_files() {
    local model="$1" variant
    local default_file
    default_file="$(profile_path "$model" "")"
    if [[ -f "$default_file" ]]; then
        printf '%s\n' "$default_file"
    fi
    while IFS= read -r variant; do
        [[ -n "$variant" ]] || continue
        printf '%s\n' "$(profile_path "$model" "$variant")"
    done < <(profile_variants "$model")
}

models_remove_model() {
    local model="$1" keep_profiles="${2:-0}"
    [[ -f "$model" ]] || { err "Model not found: $model"; return 1; }

    _models_remove_active_warning "$model" ""

    local -a profiles=()
    mapfile -t profiles < <(models_remove_profile_files "$model")

    rm -f "$model" || die "Unable to remove $model"
    info "Removed: $model"

    local -a pairs=()
    local -a removed_aliases=()
    local alias target target_path pair joined=""
    while IFS=$'\t' read -r alias target; do
        target_path="$(alias_model_path "$target")"
        if [[ "$target_path" == "$model" ||
            "$target" == "${model##*/}" ]]; then
            removed_aliases+=("$alias")
        else
            pairs+=("$alias=$target")
        fi
    done < <(model_alias_entries)

    if (( ${#removed_aliases[@]} > 0 )); then
        for pair in "${pairs[@]}"; do
            [[ -n "$joined" ]] && joined="$joined,$pair" || joined="$pair"
        done
        config_set MODEL_ALIASES "$joined"
        info "Removed alias(es): ${removed_aliases[*]}"
    fi

    if [[ "${DEFAULT_MODEL:-}" != "" && "${DEFAULT_MODEL%%@*}" == "${model##*/}" ]]; then
        config_set DEFAULT_MODEL ""
        info "Default model cleared"
    fi

    if (( ${#profiles[@]} == 0 )); then
        return 0
    fi
    if (( keep_profiles )); then
        info "Kept ${#profiles[@]} profile(s)"
        return 0
    fi

    local profile_file
    for profile_file in "${profiles[@]}"; do
        rm -f "$profile_file" || die "Unable to remove $profile_file"
        info "Removed profile: $profile_file"
    done
    return 0
}

# Build fzf rows: kind, model path, variant, profile path, display label.
models_remove_rows() {
    local model_dir="${MODEL_DIR:-}"
    if [[ -n "$model_dir" && "$model_dir" != /* ]]; then
        model_dir="$(cd "$model_dir" 2>/dev/null && pwd)" || model_dir="${MODEL_DIR:-}"
    fi

    local m stem id variant context label profile_file
    while IFS= read -r m; do
        [[ -n "$m" ]] || continue
        stem="${m%.gguf}"
        id="$(alias_for_model "$model_dir/$m")"
        label="$m"
        if [[ -n "$id" && "$id" != "$stem" ]]; then
            label="$id ($m)"
        fi
        printf 'model\t%s\t\t\t%s\n' "$model_dir/$m" "$label"

        while IFS= read -r variant; do
            [[ -n "$variant" ]] || continue
            profile_file="$(profile_path "$model_dir/$m" "$variant")"
            context="$(context_for_model "$model_dir/$m" "$variant")"
            label="    - $variant ($id.$variant)"
            [[ "$context" =~ ^[0-9]+$ ]] && label+="  ctx $context"
            printf 'profile\t%s\t%s\t%s\t%s\n' \
                "$model_dir/$m" "$variant" "$profile_file" "$label"
        done < <(profile_variants "$model_dir/$m")
    done < <(list_models)
}

models_remove_confirm() {
    local assume_yes="${1:-0}"
    shift || true
    local -a picks=("$@")
    local line kind model variant profile label
    local count=0

    section "Remove"
    for line in "${picks[@]}"; do
        [[ -n "$line" ]] || continue
        IFS=$'\t' read -r kind model variant profile label <<<"$line"
        if [[ "$kind" == "profile" ]]; then
            printf '  %sprofile%s %s\n' "$YELLOW" "$NC" "$profile"
        else
            printf '  %smodel%s   %s\n' "$RED" "$NC" "$model"
        fi
        count=$((count + 1))
    done
    if (( count == 0 )); then
        return 1
    fi
    if (( assume_yes )); then
        return 0
    fi

    local answer=""
    printf '\nDelete %d item(s)? [y/N] ' "$count" >&2
    read -r answer || answer=""
    case "$answer" in
        y|Y|yes|YES) return 0 ;;
    esac
    return 1
}

# shellcheck disable=SC2016  # fzf expands {2} and {4} itself.
models_remove_pick() {
    local keep_profiles="${1:-0}" assume_yes="${2:-0}"
    require_fzf

    local rows
    rows="$(models_remove_rows)"
    if [[ -z "$rows" ]]; then
        warn "No .gguf models found in ${MODEL_DIR:-models}"
        return 0
    fi

    local selection
    selection="$(
        printf '%s\n' "$rows" |
            fzf --multi --height 70% --reverse --border \
                --delimiter=$'\t' --with-nth=5 \
                --prompt='Remove> ' \
                --header='TAB selects multiple. Model rows delete the .gguf and its profiles.' \
                --preview='f={4}; if [ -n "$f" ]; then echo "$f"; echo; cat "$f"; else du -h "{2}" 2>/dev/null; fi' \
                || true
    )"

    [[ -n "$selection" ]] || return 0

    local -a picks=()
    mapfile -t picks <<<"$selection"

    if ! models_remove_confirm "$assume_yes" "${picks[@]}"; then
        info "Aborted"
        return 0
    fi

    local line kind model variant profile label rc=0
    for line in "${picks[@]}"; do
        [[ -n "$line" ]] || continue
        IFS=$'\t' read -r kind model variant profile label <<<"$line"
        if [[ "$kind" == "profile" ]]; then
            models_remove_profile "$model" "$variant" || rc=1
        else
            models_remove_model "$model" "$keep_profiles" || rc=1
        fi
    done
    return "$rc"
}

models_info() {
    local name="${1:-}"
    [[ -n "$name" ]] || { err "Usage: llm models info <name>[@<variant>]"; return 2; }

    local query variant
    IFS=$'\t' read -r query variant <<<"$(split_model_variant "$name")"

    local resolved
    resolved="$(resolve_model_or_alias "$query")" || { err "Model not found: $query"; return 1; }
    [[ -n "$resolved" ]] || return 1
    [[ "$resolved" != /* ]] && resolved="$MODEL_DIR/$resolved"
    [[ -f "$resolved" ]] || { err "Model not found: $resolved"; return 1; }

    local -a variants=()
    mapfile -t variants < <(profile_variants "$resolved")
    if [[ -n "$variant" ]]; then
        PROFILE_VARIANT="$(select_profile_variant "$resolved" "$variant")" || return 1
    else
        PROFILE_VARIANT=""
    fi

    local size
    size="$(du -h "$resolved" | cut -f1)"
    section "Model"
    printf '  %-18s %s\n' "Name" "${resolved##*/}"
    printf '  %-18s %s\n' "Path" "$resolved"
    printf '  %-18s %s\n' "Size" "$size"
    printf '  %-18s %s\n' "Default" "$([[ "${resolved##*/}" == "${DEFAULT_MODEL%@*}" ]] && echo yes || echo no)"
    printf '  %-18s %s\n' "API alias" "$([[ -n "$PROFILE_VARIANT" ]] && printf '%s.%s' "$(alias_for_model "$resolved")" "$PROFILE_VARIANT" || alias_for_model "$resolved")"
    local profile
    profile="$(profile_path "$resolved")"
    printf '  %-18s %s\n' "Profile" "$([[ -f "$profile" ]] && echo "$profile" || echo "(none)")"
    if (( ${#variants[@]} > 0 )); then
        local joined="" v
        for v in "${variants[@]}"; do
            [[ -n "$joined" ]] && joined+=", "
            joined+="$v"
        done
        printf '  %-18s %s\n' "Variants" "$joined"
    fi

    (
        PROFILE_VARIANT="${PROFILE_VARIANT:-}"
        load_profile "$resolved"
        local devices="${DEVICE:-(CPU / auto)}"
        [[ "$devices" == "none" || "$devices" == "cpu" ]] && devices="CPU only"
        local split="${SPLIT_MODE:-layer}"
        local tensor="${TENSOR_SPLIT:-(auto / even)}"
        if [[ -n "${DEVICE:-}" && "$DEVICE" != *,* ]]; then
            split="(single device)"
            tensor="(ignored)"
        fi
        printf '  %-18s %s\n' "Context" "${CONTEXT_SIZE:-(unset)}"
        printf '  %-18s %s\n' "GPU layers" "${NGL:-auto}"
        printf '  %-18s %s\n' "Devices" "$devices"
        printf '  %-18s %s\n' "Split mode" "$split"
        printf '  %-18s %s\n' "Tensor split" "$tensor"
    )
}

models_config() {
    local profile="" all=0
    local -a positional=()
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help|help) help_models; return 0 ;;
            --profile)
                [[ $# -ge 2 ]] || { err "--profile requires a value"; return 2; }
                profile="$2"; shift ;;
            --profile=*) profile="${1#*=}" ;;
            --all|-a) all=1 ;;
            *) positional+=("$1") ;;
        esac
        shift
    done

    local query="${positional[0]:-}"
    local action="${positional[1]:-interactive}"
    local -a action_args=()
    if (( ${#positional[@]} > 2 )); then
        action_args=("${positional[@]:2}")
    fi

    if [[ -z "$query" ]]; then
        query="$(pick_model)" || return 1
        [[ -n "$query" ]] || return 0
    else
        case "$query" in
            set|unset|get|show|edit|remove)
                err "Specify a model: llm models config <model> $query ..."
                return 2
                ;;
        esac
    fi

    local at_variant
    IFS=$'\t' read -r query at_variant <<<"$(split_model_variant "$query")"
    if [[ -n "$profile" && -n "$at_variant" && "$profile" != "$at_variant" ]]; then
        err "Conflicting profiles: --profile $profile and @$at_variant"
        return 2
    fi
    [[ -n "$profile" ]] || profile="$at_variant"

    local resolved
    resolved="$(resolve_model_or_alias "$query")" || {
        err "Model not found: $query"
        return 1
    }
    [[ -n "$resolved" ]] || return 1
    resolved="$(absolute_model_path "$resolved")" || {
        err "Unable to resolve model path: $resolved"
        return 1
    }
    [[ -f "$resolved" ]] || {
        err "Model not found: $resolved"
        return 1
    }

    if (( all )); then
        if [[ "$action" != "remove" ]]; then
            err "--all is only valid with remove"
            return 2
        fi
        if [[ -n "$profile" ]]; then
            err "--all cannot be combined with --profile"
            return 2
        fi
        models_config_remove_all "$resolved"
        return $?
    fi

    if [[ -n "$profile" && "$profile" != "default" ]]; then
        if ! _profile_variant_valid "$profile"; then
            err "Invalid profile name '$profile' (use letters, numbers, underscore, or dash)"
            return 2
        fi
        PROFILE_VARIANT="$profile"
    else
        PROFILE_VARIANT=""
    fi

    case "$action" in
        interactive|"") models_config_menu "$resolved" ;;
        show) models_config_show "$resolved" ;;
        set) models_config_set "$resolved" "${action_args[@]}" ;;
        unset) models_config_unset "$resolved" "${action_args[@]}" ;;
        get) models_config_get "$resolved" "${action_args[@]}" ;;
        edit) models_config_edit "$resolved" ;;
        remove) models_config_remove "$resolved" ;;
        -h|--help) help_models ;;
        *)
            err "Unknown models config action: $action"
            err "Use: show, set, unset, get, edit, remove"
            return 2
            ;;
    esac
}

_require_profile_key() {
    local key="$1"
    [[ " $PROFILE_KEYS " == *" $key "* ]] || {
        err "Unknown per-model key: $key"
        err "Keys: $PROFILE_KEYS"
        return 2
    }
}

models_config_get() {
    local resolved="$1" key="${2:-}"
    [[ -n "$key" ]] || { err "Usage: llm models config <model> get <KEY>"; return 2; }
    _require_profile_key "$key" || return $?

    (
        load_profile "$resolved"
        printf '%s\n' "${!key-}"
    )
}

models_config_set() {
    local resolved="$1" key="${2:-}"
    [[ -n "$key" ]] || {
        err "Usage: llm models config <model> set <KEY> <VALUE>"
        return 2
    }
    shift 2 || true
    local value="$*"

    _require_profile_key "$key" || return $?

    # Load the effective settings so validation sees this model's device.
    load_profile "$resolved"
    _validate_set "$key" "$value" || return $?

    if [[ "$key" == "DEVICE" ]] && device_is_cpu "$value"; then
        value="none"
    fi

    profile_set "$resolved" "$key" "$value" || return $?

    # A single device makes split settings meaningless. Keep the profile clean.
    if [[ "$key" == "DEVICE" ]]; then
        if [[ "$value" == "none" || "$value" != *,* ]]; then
            profile_unset "$resolved" TENSOR_SPLIT
            profile_unset "$resolved" SPLIT_MODE
            profile_unset "$resolved" MAIN_GPU
        fi
    fi

    info "$key set for ${resolved##*/}: ${value:-(empty)}"
}

models_config_unset() {
    local resolved="$1" key="${2:-}"
    [[ -n "$key" ]] || { err "Usage: llm models config <model> unset <KEY>"; return 2; }
    _require_profile_key "$key" || return $?
    profile_unset "$resolved" "$key"
    info "$key removed from ${resolved##*/} (global value will be used)"
}

models_config_edit() {
    local resolved="$1"
    local file
    file="$(profile_init "$resolved")" || return 1
    local editor="${VISUAL:-${EDITOR:-vi}}"
    "$editor" "$file"
}

models_config_remove() {
    local resolved="$1"
    local file
    file="$(profile_path "$resolved")"
    if [[ ! -f "$file" ]]; then
        if [[ -n "$PROFILE_VARIANT" ]]; then
            info "No profile '$PROFILE_VARIANT' for ${resolved##*/}"
        else
            info "No profile for ${resolved##*/}"
        fi
        return 0
    fi
    profile_remove "$resolved"
    info "Removed profile: $file"
}

models_config_remove_all() {
    local resolved="$1"
    local base="${resolved##*/}"
    base="${base%.gguf}"
    local -a files=("$LLM_HOME/config/profiles/$base.sh")
    local variant file removed=0
    while IFS= read -r variant; do
        files+=("$LLM_HOME/config/profiles/$base.$variant.sh")
    done < <(profile_variants "$resolved")

    for file in "${files[@]}"; do
        [[ -f "$file" ]] || continue
        rm -f "$file"
        info "Removed profile: $file"
        removed=$((removed + 1))
    done
    (( removed > 0 )) || info "No profiles for ${resolved##*/}"
}

models_config_show() {
    local resolved="$1"
    local file
    file="$(profile_path "$resolved")"

    section "Model config"
    printf '  %-18s %s\n' "Model" "${resolved##*/}"
    printf '  %-18s %s\n' "Variant" "${PROFILE_VARIANT:-default}"
    printf '  %-18s %s\n' "Profile" "$([[ -f "$file" ]] && echo "$file" || echo "(none)")"
    local -a variants=()
    mapfile -t variants < <(profile_variants "$resolved")
    if (( ${#variants[@]} > 0 )); then
        local joined="" v
        [[ -f "$(profile_path "$resolved" "")" ]] && joined="default"
        for v in "${variants[@]}"; do
            [[ -n "$joined" ]] && joined+=", "
            joined+="$v"
        done
        printf '  %-18s %s\n' "Available" "$joined"
    fi
    echo

    (
        load_profile "$resolved"
        printf '  %-16s %-32s %s\n' "Key" "Value" "Source"
        local key value source display
        for key in $PROFILE_KEYS; do
            value="${!key-}"
            source="global"
            if profile_has_key "$file" "$key"; then
                source="model"
            fi
            if [[ -z "$value" && "$source" != "model" ]]; then
                continue
            fi
            display="${value:-(empty)}"
            if [[ "$key" == "EXTRA_ARGS" ]]; then
                display="$(extra_args_string)"
                [[ -n "$display" ]] || display="(empty)"
            fi
            printf '  %-16s %-32s %s\n' "$key" "$display" "$source"
        done

        if [[ -n "${DEVICE:-}" && "$DEVICE" != *,* ]] && ! device_is_cpu "$DEVICE"; then
            printf '\n  %sSingle device; SPLIT_MODE and TENSOR_SPLIT are ignored.%s\n' "$DIM" "$NC"
        fi
    )
}

models_config_menu() {
    require_fzf
    local resolved="$1"
    local file choice value
    local -a variants=()

    # Capture global values once so each menu pass starts from a clean state.
    local -A baseline=()
    local key
    for key in $PROFILE_KEYS; do
        baseline["$key"]="${!key-}"
    done

    local shown_variant="__unset__"
    while true; do
        if [[ "$shown_variant" != "${PROFILE_VARIANT:-}" ]]; then
            file="$(profile_path "$resolved")"
            section "Per-model config"
            printf '  %-18s %s\n' "Model" "${resolved##*/}"
            printf '  %-18s %s\n' "Variant" "${PROFILE_VARIANT:-default}"
            printf '  %-18s %s\n' "Profile" "$([[ -f "$file" ]] && echo "$file" || echo "(none yet)")"
            shown_variant="${PROFILE_VARIANT:-}"
        fi

        for key in $PROFILE_KEYS; do
            printf -v "$key" '%s' "${baseline[$key]}"
        done
        load_profile "$resolved"

        choice="$(
            printf '%s\n' \
                "Switch profile (current: ${PROFILE_VARIANT:-default})" \
                "Context size" \
                "GPU layers" \
                "Devices" \
                "Split mode" \
                "Tensor split" \
                "Flash attention" \
                "Temperature" \
                "Top-p" \
                "Extra llama args" \
                "Pi extra args" \
                "Show effective settings" \
                "Open profile in editor" \
                "Remove profile" \
                "Done" |
                fzf --height 60% --reverse --border --prompt="Model config> " || true
        )"

        case "$choice" in
            "Switch profile"*)
                local picked
                mapfile -t variants < <(profile_variants "$resolved")
                local -a options=("default")
                local v
                for v in "${variants[@]}"; do
                    options+=("$v")
                done
                options+=("+ new profile")
                picked="$(printf '%s\n' "${options[@]}" |
                    fzf --height 40% --reverse --border --prompt="Profile> " || true)"
                [[ -n "$picked" ]] || continue
                if [[ "$picked" == "+ new profile" ]]; then
                    picked="$(prompt_value "New profile name" "")"
                    [[ -n "$picked" ]] || continue
                fi
                if [[ "$picked" == "default" ]]; then
                    PROFILE_VARIANT=""
                elif _profile_variant_valid "$picked"; then
                    PROFILE_VARIANT="$picked"
                else
                    err "Invalid profile name '$picked'"
                fi
                ;;
            "Context size")
                value="$(prompt_value "Context size" "${CONTEXT_SIZE:-16384}")"
                [[ -n "$value" ]] || continue
                _validate_set CONTEXT_SIZE "$value" || continue
                profile_set "$resolved" CONTEXT_SIZE "$value"
                info "Context size set to: $value"
                ;;
            "GPU layers")
                value="$(prompt_value "GPU layers" "${NGL:-99}")"
                [[ -n "$value" ]] || continue
                _validate_set NGL "$value" || continue
                profile_set "$resolved" NGL "$value"
                info "GPU layers set to: $value"
                ;;
            "Devices")
                if ! value="$(select_devices)"; then
                    continue
                fi
                local -a ids=() parts=()
                if [[ "$value" == "none" ]]; then
                    profile_set "$resolved" DEVICE none
                    profile_unset "$resolved" TENSOR_SPLIT
                    profile_unset "$resolved" SPLIT_MODE
                    profile_unset "$resolved" MAIN_GPU
                    info "Devices set to: CPU only"
                    continue
                fi
                profile_set "$resolved" DEVICE "$value"
                if [[ "$value" != *,* ]]; then
                    profile_unset "$resolved" TENSOR_SPLIT
                    profile_unset "$resolved" SPLIT_MODE
                    profile_unset "$resolved" MAIN_GPU
                    info "Devices set to: $value"
                    continue
                fi
                info "Devices set to: $value"
                IFS=',' read -r -a ids <<<"$value"
                if [[ -n "${TENSOR_SPLIT:-}" ]]; then
                    IFS=',' read -r -a parts <<<"$TENSOR_SPLIT"
                fi
                if (( ${#parts[@]} != ${#ids[@]} )); then
                    local auto
                    if auto="$(auto_tensor_split "$value")" && [[ -n "$auto" ]]; then
                        profile_set "$resolved" TENSOR_SPLIT "$auto"
                        info "Tensor split set from VRAM: $auto"
                    fi
                fi
                ;;
            "Split mode")
                value="$(printf '%s\n' none layer row tensor |
                    fzf --height 40% --reverse --border --prompt="Split mode> " || true)"
                [[ -n "$value" ]] || continue
                profile_set "$resolved" SPLIT_MODE "$value"
                info "Split mode set to: $value"
                ;;
            "Tensor split")
                value="$(prompt_value "Tensor split (empty = inherit)" "${TENSOR_SPLIT:-}")"
                if [[ -z "$value" ]]; then
                    profile_unset "$resolved" TENSOR_SPLIT
                    info "Tensor split removed (global value will be used)"
                    continue
                fi
                _validate_set TENSOR_SPLIT "$value" || continue
                profile_set "$resolved" TENSOR_SPLIT "$value"
                info "Tensor split set to: $value"
                ;;
            "Flash attention")
                value="$(printf '%s\n' on off auto |
                    fzf --height 40% --reverse --border --prompt="Flash attention> " || true)"
                [[ -n "$value" ]] || continue
                profile_set "$resolved" FLASH_ATTN "$value"
                info "Flash attention set to: $value"
                ;;
            "Temperature")
                value="$(prompt_value "Temperature (empty = inherit)" "${TEMP:-}")"
                if [[ -n "$value" && ! "$value" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
                    err "Temperature must be a number"
                    continue
                fi
                if [[ -z "$value" ]]; then
                    profile_unset "$resolved" TEMP
                    info "Temperature removed (global value will be used)"
                else
                    profile_set "$resolved" TEMP "$value"
                    info "Temperature set to: $value"
                fi
                ;;
            "Top-p")
                value="$(prompt_value "Top-p (empty = inherit)" "${TOP_P:-}")"
                if [[ -n "$value" && ! "$value" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
                    err "Top-p must be a number"
                    continue
                fi
                if [[ -z "$value" ]]; then
                    profile_unset "$resolved" TOP_P
                    info "Top-p removed (global value will be used)"
                else
                    profile_set "$resolved" TOP_P "$value"
                    info "Top-p set to: $value"
                fi
                ;;
            "Extra llama args")
                value="$(prompt_value "Extra llama args (empty = inherit)" "$(extra_args_string)")"
                if [[ -z "$value" ]]; then
                    profile_unset "$resolved" EXTRA_ARGS
                    info "Extra args removed (global value will be used)"
                else
                    profile_set "$resolved" EXTRA_ARGS "$value"
                    info "Extra args set to: $value"
                fi
                ;;
            "Pi extra args")
                value="$(prompt_value "Pi extra args (empty = inherit)" "${PI_ARGS:-}")"
                if [[ -z "$value" ]]; then
                    profile_unset "$resolved" PI_ARGS
                    info "Pi args removed (global value will be used)"
                else
                    profile_set "$resolved" PI_ARGS "$value"
                    info "Pi args set to: $value"
                fi
                ;;
            "Show effective settings")
                models_config_show "$resolved"
                ;;
            "Open profile in editor")
                models_config_edit "$resolved"
                ;;
            "Remove profile")
                models_config_remove "$resolved"
                return 0
                ;;
            ""|"Done")
                return 0
                ;;
        esac
    done
}

models_alias() {
    local remove=0 alias="" model=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --remove|-r) remove=1 ;;
            -h|--help) help_models; return 0 ;;
            *)
                if [[ -z "$alias" ]]; then
                    alias="$1"
                elif [[ -z "$model" ]]; then
                    model="$1"
                else
                    err "Unexpected argument: $1"
                    return 2
                fi
                ;;
        esac
        shift
    done

    [[ -n "$alias" ]] || {
        err "Usage: llm models alias <alias> <model>"
        err "       llm models alias --remove <alias>"
        return 2
    }
    _alias_valid "$alias" || {
        err "Invalid alias '$alias' (use letters, numbers, dot, underscore, or dash)"
        return 2
    }

    local -a pairs=()
    local pair existing_alias existing_model
    while IFS=$'\t' read -r existing_alias existing_model; do
        [[ "$existing_alias" == "$alias" ]] && continue
        pairs+=("$existing_alias=$existing_model")
    done < <(model_alias_entries)

    if (( remove )); then
        [[ -z "$model" ]] || { err "Usage: llm models alias --remove <alias>"; return 2; }
        if ! model_for_alias "$alias" >/dev/null; then
            warn "Alias not configured: $alias"
        fi
    else
        [[ -n "$model" ]] || {
            err "Usage: llm models alias <alias> <model>"
            return 2
        }
        local resolved
        resolved="$(resolve_model "$model")" || {
            err "Model not found: $model"
            return 1
        }
        [[ -n "$resolved" ]] || return 1
        resolved="$(absolute_model_path "$resolved")" || {
            err "Unable to resolve model path: $resolved"
            return 1
        }
        pairs+=("$alias=${resolved##*/}")
    fi

    local joined=""
    for pair in "${pairs[@]}"; do
        [[ -n "$joined" ]] && joined="$joined,$pair" || joined="$pair"
    done
    config_set MODEL_ALIASES "$joined"

    if (( remove )); then
        info "Removed alias: $alias"
    else
        info "Alias set: $alias -> ${pairs[${#pairs[@]}-1]#*=}"
    fi
}

models_aliases() {
    section "Model aliases"
    local count=0
    local alias model path state
    while IFS=$'\t' read -r alias model; do
        (( count == 0 )) && printf '  %-18s %-44s %s\n' "Alias" "Model" "Status"
        path="$(alias_model_path "$model")"
        if [[ -f "$path" ]]; then
            state="${GREEN}ok${NC}"
        else
            state="${RED}missing${NC}"
        fi
        printf '  %-18s %-44s %s\n' "$alias" "$model" "$state"
        count=$((count + 1))
    done < <(model_alias_entries)

    if (( count == 0 )); then
        info "No aliases configured."
        info "Add one with: llm models alias <alias> <model>"
    fi
}

help_models() {
    cat <<EOF
${BOLD}llm models${NC} <subcommand>

  llm models list                  List local .gguf models
  llm models default               Choose the default model
  llm models info <name>[@<v>]     Show size, path, profiles, and settings
  llm models add <path> [--link]   Add a .gguf (copy, or symlink with --link)
  llm models remove <name>         Delete a model and all of its profiles
  llm models remove <name>@<v>     Delete one named profile, keep the model
  llm models remove                Pick models and profiles to delete
  llm models remove --keep-profiles <name>
                                   Delete a model but keep its profiles
  llm models download <url>        Download a .gguf file
  llm models alias <alias> <model> Set a readable API/OpenCode model alias
  llm models alias --remove <alias> Remove an alias
  llm models aliases               List configured aliases

${BOLD}Per-model config${NC}
  llm models config                Pick a model and edit its settings
  llm models config <model>        Interactive settings for one model
  llm models config <model> show   Show effective settings and sources
  llm models config <model> set K V
  llm models config <model> unset K
  llm models config <model> get K
  llm models config <model> edit   Open the profile in \$EDITOR
  llm models config <model> remove Delete the active profile
  llm models config <model> --all remove
                                   Delete the default and every named profile

  --profile NAME                   Target a named profile (default: <model>.sh)
  <model>@<variant>                Same as --profile <variant>
                                   set/edit create the file on first use.

  remove accepts <model>@<variant> and <model>.<variant>, and can take
  several targets at once. Plain names delete the .gguf and every profile
  that belongs to it. --yes skips the picker confirmation.

${DIM}Default profiles live in config/profiles/<model>.sh. Named profiles live in
config/profiles/<model>.<variant>.sh and are selected with --profile or
<model>@<variant>. Profiles override the global config for that model in both
'llm launch' and 'llm serve' (including router mode).${NC}

${DIM}Models directory: ${MODEL_DIR:-unset}${NC}
${DIM}Aliases are used by llama-server, 'llm opencode config', and 'llm pi config'.${NC}
EOF
}
