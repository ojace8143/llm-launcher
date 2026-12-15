#!/usr/bin/env bash
# `llm sync` — push pi and opencode configs, the local server key, and extra
# files to another machine over SSH (rsync). Push only. The remote does not
# need llm-launcher installed.

# Remote locations, relative to the remote $HOME.
SYNC_PI_REMOTE=".pi/agent"
SYNC_OPENCODE_REMOTE=".config/opencode"
SYNC_ENV_DIR=".config/llm-sync"
SYNC_ENV_FILE=".config/llm-sync/env"
# Words that cannot be used as saved host names (they are subcommands).
SYNC_RESERVED_NAMES="host"

# SSH options shared by every connection in one run (set by cmd_sync). The
# first connection authenticates; the rest reuse it, so you type a password once.
SYNC_SSH_OPTS=()

# Run ssh with the shared connection options.
syncSsh() {
    ssh "${SYNC_SSH_OPTS[@]}" "$@"
}

# Print the -e value for rsync so transfers reuse the shared connection.
syncRsyncShell() {
    printf 'ssh %s' "${SYNC_SSH_OPTS[*]}"
}

# Path of the saved-hosts file. SYNC_HOSTS_FILE overrides it (used by tests).
syncHostsFile() {
    printf '%s\n' "${SYNC_HOSTS_FILE:-$LLM_HOME/config/sync-hosts.conf}"
}

# Fail with exit 2 unless NAME is usable as a saved host name.
syncValidateName() {
    local name="$1"
    if [[ ! "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
        err "Host names start with a letter or number and use only letters, numbers, dot, dash, or underscore: $name"
        return 2
    fi
    case " $SYNC_RESERVED_NAMES " in
        *" $name "*)
            err "'$name' is reserved for 'llm sync host'"
            return 2
            ;;
    esac
    return 0
}

# Print the SSH target saved under NAME. Returns 1 when NAME is not saved.
syncHostLookup() {
    local name="$1" file
    file="$(syncHostsFile)"
    [[ -f "$file" ]] || return 1
    awk -F'\t' -v wanted="$name" '
        $1 == wanted { print $2; found = 1; exit }
        END { exit found ? 0 : 1 }
    ' "$file"
}

# Save NAME -> TARGET, replacing any earlier entry with the same name.
syncHostAdd() {
    local name="$1" target="$2" file tmp
    syncValidateName "$name" || return $?
    if [[ ! "$target" =~ ^[^[:space:]]+$ ]]; then
        err "SSH target must not contain spaces: $target"
        return 2
    fi

    file="$(syncHostsFile)"
    mkdir -p "$(dirname "$file")"
    touch "$file"
    tmp="$(mktemp)"
    awk -F'\t' -v wanted="$name" '$1 != wanted' "$file" >"$tmp"
    printf '%s\t%s\n' "$name" "$target" >>"$tmp"
    mv "$tmp" "$file"
    info "Saved host '$name' -> $target"
}

# Delete a saved host by NAME.
syncHostRemove() {
    local name="$1" file tmp
    if ! syncHostLookup "$name" >/dev/null; then
        err "No saved host named '$name'"
        return 1
    fi
    file="$(syncHostsFile)"
    tmp="$(mktemp)"
    awk -F'\t' -v wanted="$name" '$1 != wanted' "$file" >"$tmp"
    mv "$tmp" "$file"
    info "Removed host '$name'"
}

# Print every saved host as "name  ssh-target".
syncHostList() {
    local file name target
    local any=0
    file="$(syncHostsFile)"
    if [[ -f "$file" ]]; then
        section "Sync hosts"
        while IFS=$'\t' read -r name target; do
            [[ -n "$name" ]] || continue
            printf '  %-16s %s\n' "$name" "$target"
            any=1
        done <"$file"
    fi
    if (( ! any )); then
        info "No saved hosts. Add one: llm sync host add <name> <ssh-target>"
    fi
}

# Dispatch `llm sync host ...`.
syncHostCommand() {
    local sub="${1:-list}"
    [[ $# -gt 0 ]] && shift
    case "$sub" in
        list|"")
            syncHostList
            ;;
        add)
            [[ $# -eq 2 ]] || { err "Usage: llm sync host add <name> <ssh-target>"; return 2; }
            syncHostAdd "$1" "$2"
            ;;
        remove|rm)
            [[ $# -eq 1 ]] || { err "Usage: llm sync host remove <name>"; return 2; }
            syncHostRemove "$1"
            ;;
        -h|--help|help)
            help_sync
            ;;
        *)
            err "Unknown sync host command: $sub"
            return 2
            ;;
    esac
}

# Print this machine's address that routes toward REMOTE (the route source).
syncLocalAddressFor() {
    local remote="$1" addr="" ip=""
    addr="$(getent ahostsv4 "$remote" 2>/dev/null | awk 'NR == 1 { print $1 }')" || true
    if [[ -n "$addr" ]]; then
        ip="$(ip -4 route get "$addr" 2>/dev/null |
            awk '{ for (i = 1; i < NF; i++) if ($i == "src") { print $(i + 1); exit } }')" || true
    fi
    [[ -n "$ip" ]] || return 1
    printf '%s\n' "$ip"
}

# Copy the pi files worth syncing into DEST. Secrets, sessions, and machine
# state are left out by using an include list.
syncStagePi() {
    local dest="$1" src
    src="$(pi_agent_dir)"
    if [[ ! -d "$src" ]]; then
        err "pi agent directory not found: $src"
        return 1
    fi
    rsync -a --prune-empty-dirs \
        --exclude='node_modules/' --exclude='.git/' --exclude='*.bak*' \
        --include='/AGENTS.md' --include='/settings.json' --include='/models.json' \
        --include='/extensions/' --include='/extensions/***' \
        --include='/themes/' --include='/themes/***' \
        --exclude='*' \
        "$src/" "$dest/"
}

# Copy the opencode files worth syncing into DEST. service.json (holds a
# password) and cli.json are left out.
syncStageOpencode() {
    local dest="$1" src
    src="${XDG_CONFIG_HOME:-$HOME/.config}/opencode"
    if [[ ! -d "$src" ]]; then
        err "opencode config directory not found: $src"
        return 1
    fi
    rsync -a --prune-empty-dirs \
        --exclude='node_modules/' --exclude='.git/' --exclude='*.bak*' \
        --include='/opencode.jsonc' --include='/opencode.json' \
        --include='/AGENTS.md' --include='/tui.json' \
        --include='/themes/' --include='/themes/***' \
        --exclude='*' \
        "$src/" "$dest/"
}

# Point the local provider at SERVER_IP in the staged copies only. The files
# on this machine are never modified.
syncRewriteAddress() {
    local dir="$1" server_ip="$2" file
    for file in "$dir/models.json" "$dir/opencode.jsonc" "$dir/opencode.json"; do
        [[ -f "$file" ]] || continue
        sed -i -E "s#http://(127\.0\.0\.1|localhost):#http://${server_ip}:#g" "$file"
    done
}

# rsync STAGED into REMOTE_REL on TARGET. Files are compared by content, so
# identical files are skipped and get no backup. Replaced remote files are kept
# as <name>.bak.<ts>. Nothing is deleted on the remote side.
syncPushDir() {
    local staged="$1" remote_rel="$2" target="$3" dry="$4" ts="$5"
    local -a flags=(-a --checksum --itemize-changes --backup "--suffix=.bak.$ts" -e "$(syncRsyncShell)")
    if (( dry )); then
        flags+=(--dry-run)
    else
        syncSsh "$target" "mkdir -p \"\$HOME/$remote_rel\"" ||
            { err "Could not create ~/$remote_rel on $target"; return 1; }
    fi
    info "Syncing ~/$remote_rel/ -> $target"
    rsync "${flags[@]}" "$staged/" "$target:$remote_rel/" ||
        { err "rsync to $target failed. Is rsync installed there?"; return 1; }
}

# Copy one file or directory under $HOME to the same relative path on TARGET.
syncPushFile() {
    local path="$1" target="$2" dry="$3" ts="$4"
    local abs rel parent
    local -a flags=(-a --checksum --itemize-changes --backup "--suffix=.bak.$ts" -e "$(syncRsyncShell)")

    abs="$(realpath -m -- "$path")"
    if [[ "$abs" != "$HOME"/* ]]; then
        err "--file must be under \$HOME: $path"
        return 2
    fi
    if [[ ! -e "$abs" ]]; then
        err "File not found: $abs"
        return 1
    fi
    rel="${abs#"$HOME"/}"
    parent="$(dirname "$rel")"

    if (( dry )); then
        flags+=(--dry-run)
    else
        syncSsh "$target" "mkdir -p \"\$HOME/$(printf '%q' "$parent")\"" ||
            { err "Could not create the parent directory on $target"; return 1; }
    fi
    info "Syncing ~/$rel -> $target"
    rsync "${flags[@]}" "$abs" "$target:$rel" ||
        { err "rsync of $rel to $target failed"; return 1; }
}

# Write the server key to ~/.config/llm-sync/env on TARGET (mode 600) and make
# sure the remote shell rc sources it. The key travels on stdin, not argv.
syncPushKey() {
    local key="$1" target="$2" dry="$3"
    if (( dry )); then
        info "Would write ~/$SYNC_ENV_FILE on $target (key not shown)"
        info "Would add a source line for it to the remote shell rc files"
        return 0
    fi

    local remote_cmd
    remote_cmd="mkdir -p \"\$HOME/$SYNC_ENV_DIR\" && umask 077 && cat >\"\$HOME/$SYNC_ENV_FILE\" && chmod 600 \"\$HOME/$SYNC_ENV_FILE\""
    printf 'export LLM_LOCAL_API_KEY=%q\n' "$key" |
        syncSsh "$target" "$remote_cmd" ||
        { err "Could not write the key on $target"; return 1; }
    info "Wrote ~/$SYNC_ENV_FILE on $target (mode 600)"

    if ! syncSsh "$target" sh -s <<'SYNC_RC_SCRIPT'
marker="# llm sync env"
line='[ -f "$HOME/.config/llm-sync/env" ] && . "$HOME/.config/llm-sync/env"'
found=0
for rc in "$HOME/.bashrc" "$HOME/.zshrc" "$HOME/.profile"; do
    [ -f "$rc" ] || continue
    found=1
    grep -qF "$marker" "$rc" || printf '\n%s\n%s\n' "$marker" "$line" >>"$rc"
done
if [ "$found" -eq 0 ]; then
    printf '\n%s\n%s\n' "$marker" "$line" >>"$HOME/.profile"
fi
SYNC_RC_SCRIPT
    then
        err "Could not update the shell rc on $target"
        return 1
    fi
    info "Shell rc on $target sources ~/$SYNC_ENV_FILE"
}

# Run every requested transfer. Arguments after the first nine are file paths.
syncRunPush() {
    local stage="$1" target="$2" dry="$3" want_pi="$4" want_opencode="$5"
    local want_key="$6" key="$7" server_ip="$8" ts="$9"
    shift 9
    local -a files=("$@")
    local path

    if (( want_pi )); then
        mkdir -p "$stage/pi"
        syncStagePi "$stage/pi" || return 1
        syncRewriteAddress "$stage/pi" "$server_ip"
        syncPushDir "$stage/pi" "$SYNC_PI_REMOTE" "$target" "$dry" "$ts" || return 1
    fi
    if (( want_opencode )); then
        mkdir -p "$stage/opencode"
        syncStageOpencode "$stage/opencode" || return 1
        syncRewriteAddress "$stage/opencode" "$server_ip"
        syncPushDir "$stage/opencode" "$SYNC_OPENCODE_REMOTE" "$target" "$dry" "$ts" || return 1
    fi
    for path in "${files[@]}"; do
        syncPushFile "$path" "$target" "$dry" "$ts" || return 1
    done
    if (( want_key )); then
        syncPushKey "$key" "$target" "$dry" || return 1
    fi
    return 0
}

# Entry point: llm sync <host> [--pi] [--opencode] [--key] [--file PATH]...
cmd_sync() {
    case "${1:-}" in
        host)
            shift
            syncHostCommand "$@"
            return $?
            ;;
        -h|--help|help)
            help_sync
            return 0
            ;;
    esac

    local target="" save_name="" server_ip="" answer=""
    local dry_run=0 want_pi=0 want_opencode=0 want_key=0
    local -a files=()

    while (( $# > 0 )); do
        case "$1" in
            --pi) want_pi=1 ;;
            --opencode) want_opencode=1 ;;
            --key) want_key=1 ;;
            --dry-run) dry_run=1 ;;
            --file|--server-ip|--save)
                [[ $# -ge 2 ]] || { err "$1 requires a value"; return 2; }
                case "$1" in
                    --file) files+=("$2") ;;
                    --server-ip) server_ip="$2" ;;
                    --save) save_name="$2" ;;
                esac
                shift
                ;;
            -h|--help)
                help_sync
                return 0
                ;;
            -*)
                err "Unknown sync option: $1"
                return 2
                ;;
            *)
                if [[ -n "$target" ]]; then
                    err "Only one host per run (got '$target' and '$1')"
                    return 2
                fi
                target="$1"
                ;;
        esac
        shift
    done

    if [[ -z "$target" ]]; then
        help_sync
        err "No host given. Example: llm sync 192.168.1.20 --pi --opencode --key"
        return 2
    fi
    if (( ! want_pi && ! want_opencode && ! want_key )) && (( ${#files[@]} == 0 )); then
        err "Nothing selected. Pass --pi, --opencode, --key, or --file <path>."
        return 2
    fi
    if [[ -n "$save_name" ]]; then
        syncValidateName "$save_name" || return 2
    fi
    if [[ -n "$server_ip" && ! "$server_ip" =~ ^[A-Za-z0-9._-]+$ ]]; then
        err "--server-ip must be an IP address or host name: $server_ip"
        return 2
    fi
    if ! have_cmd rsync; then
        err "rsync is required on this machine"
        return 1
    fi
    if ! have_cmd ssh; then
        err "ssh is required on this machine"
        return 1
    fi

    local ssh_target saved=0
    if ssh_target="$(syncHostLookup "$target")"; then
        saved=1
    else
        ssh_target="$target"
    fi

    local key=""
    if (( want_key )); then
        key="${SERVER_API_KEY:-}"
        if [[ -z "$key" ]]; then
            err "No SERVER_API_KEY set. Run: llm config set SERVER_API_KEY <key>"
            return 1
        fi
    fi

    if (( want_pi || want_opencode )); then
        if [[ -z "$server_ip" ]]; then
            local remote_addr=""
            remote_addr="$(ssh -G "$ssh_target" 2>/dev/null | awk '$1 == "hostname" { print $2; exit }')" || true
            server_ip="$(syncLocalAddressFor "${remote_addr:-$ssh_target}")" ||
                { err "Could not detect this machine's address toward $ssh_target. Pass --server-ip <ip>."; return 1; }
        fi
        info "Remote configs will use http://$server_ip:${SERVER_PORT:-9931}"
        case "${SERVER_HOST:-127.0.0.1}" in
            127.0.0.1|localhost|"")
                warn "The server binds to 127.0.0.1, so $ssh_target cannot reach it."
                warn "Set SERVER_HOST to 0.0.0.0 (or your LAN IP) and restart llm serve."
                ;;
        esac
    fi

    local stage mux_dir ts rc=0
    stage="$(mktemp -d)"
    mux_dir="$(mktemp -d)"
    ts="$(date +%Y%m%d-%H%M%S)"
    SYNC_SSH_OPTS=(-o ControlMaster=auto -o "ControlPath=$mux_dir/%C" -o ControlPersist=120)
    syncRunPush "$stage" "$ssh_target" "$dry_run" "$want_pi" "$want_opencode" \
        "$want_key" "$key" "$server_ip" "$ts" "${files[@]}" || rc=$?
    syncSsh -O exit "$ssh_target" >/dev/null 2>&1 || true
    SYNC_SSH_OPTS=()
    rm -rf -- "$stage" "$mux_dir"
    if (( rc != 0 )); then
        err "Sync to $ssh_target did not finish. Nothing after the failure was sent."
        return "$rc"
    fi

    if (( dry_run )); then
        info "Dry run: nothing was changed on $ssh_target"
        return 0
    fi

    info "Sync complete: $ssh_target"
    if (( want_pi || want_opencode || ${#files[@]} > 0 )); then
        info "Any remote file that was replaced is kept as <name>.bak.$ts"
    fi

    if [[ -n "$save_name" ]]; then
        syncHostAdd "$save_name" "$ssh_target"
    elif (( ! saved )) && [[ -t 0 && -t 1 ]]; then
        printf 'Save %s under a short name for next time? Name (Enter to skip): ' "$target" >&2
        read -r answer || answer=""
        if [[ -n "$answer" ]]; then
            syncHostAdd "$answer" "$ssh_target"
        fi
    fi
    return 0
}

help_sync() {
    cat <<EOF
${BOLD}llm sync${NC} <host> [options]

Push pi and opencode configs, the local server key, and extra files to another
machine over SSH with rsync. Push only. The remote does not need llm-launcher.
A target is always required; nothing is sent by default.

  llm sync <host> --pi              pi config (AGENTS.md, settings, models, extensions, themes)
  llm sync <host> --opencode        opencode config (opencode.jsonc, AGENTS.md, tui.json, themes)
  llm sync <host> --key             server key to ~/.config/llm-sync/env (mode 600)
  llm sync <host> --file <path>     one extra file or directory under \$HOME (repeatable)
  llm sync <host> --pi --opencode --key

Options:
  --dry-run           Show what would change; change nothing
  --server-ip <ip>    Address the remote should use (default: detected)
  --save <name>       Save <host> under a short name after a successful run

Hosts:
  llm sync host add <name> <ssh-target>   Save a host (~/.ssh/config aliases work)
  llm sync host list                      List saved hosts
  llm sync host remove <name>             Forget a saved host

${BOLD}Notes${NC}
  Pi and opencode configs are rewritten in the copies sent to the remote, so
  127.0.0.1 becomes this machine's address. Local files are not changed.
  Replaced remote files are kept as <name>.bak.<timestamp>.
  The remote needs rsync and a POSIX sh. The key is never shown on screen.
EOF
}
