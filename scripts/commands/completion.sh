#!/usr/bin/env bash
# `llm completion` — shell completion.

cmd_completion() {
    case "${1:-}" in
        bash) completion_bash ;;
        zsh) completion_zsh ;;
        -h|--help|"") help_completion ;;
        *) err "Unsupported shell: $1 (use bash or zsh)"; return 2 ;;
    esac
}

completion_bash() {
    cat <<'EOF'
_llm_complete() {
    local cur="${COMP_WORDS[COMP_CWORD]}"
    local commands="help launch config health version models devices serve opencode pi agent sync setup completion bench"
    if (( COMP_CWORD == 1 )); then
        COMPREPLY=( $(compgen -W "$commands" -- "$cur") )
        return
    fi
    case "${COMP_WORDS[1]}" in
        config)
            COMPREPLY=( $(compgen -W "show edit get set unset reset path open check default device split tensor-split main-gpu cuda context ngl threads flash parallel temp top-p extra-args memory host port api-key tools workspace mcp" -- "$cur") )
            ;;
        serve)
            COMPREPLY=( $(compgen -W "status stop logs restart --background --open --no-open --all --router --agent --tools --no-tools --mcp --sandbox --model --engine --profile --alias --models-max --memory-margin --host --port --api-key --workspace --no-ui --raw --color --no-color --dry-run --device --split-mode --tensor-split --parallel --ctx --ngl" -- "$cur") )
            ;;
        opencode)
            COMPREPLY=( $(compgen -W "config merge --write --merge --yes --dry-run --output --model --provider --name --host --port --max-output" -- "$cur") )
            ;;
        pi)
            COMPREPLY=( $(compgen -W "run config merge --write --merge --yes --dry-run --output --model --provider --name --host --port --max-output --reasoning" -- "$cur") )
            ;;
        sync)
            COMPREPLY=( $(compgen -W "host --pi --opencode --key --file --server-ip --save --dry-run" -- "$cur") )
            ;;
        agent)
            COMPREPLY=( $(compgen -W "--workspace --shell --full --tools --mcp --sandbox --model --port --host --api-key --no-open --background --dry-run" -- "$cur") )
            ;;
        models)
            if [[ "${COMP_WORDS[2]:-}" == "remove" ]]; then
                COMPREPLY=( $(compgen -W "--keep-profiles --yes" -- "$cur") )
            else
                COMPREPLY=( $(compgen -W "list default info config add remove download alias aliases" -- "$cur") )
            fi
            ;;
        devices)
            COMPREPLY=( $(compgen -W "--json" -- "$cur") )
            ;;
        bench)
            COMPREPLY=( $(compgen -W "--model --devices --contexts --ngl --threads --reps --warmup --delay --baseline --cooldown --quick --compare --json --csv --save --dry-run --parallel" -- "$cur") )
            ;;
    esac
}
complete -F _llm_complete llm
EOF
}

completion_zsh() {
    cat <<'EOF'
#compdef llm
_llm() {
    local -a commands
    commands=(
        'help:Show help'
        'launch:Launch a model'
        'config:View or change configuration'
        'health:Check the installation'
        'version:Show version and paths'
        'models:Manage models'
        'devices:List devices'
        'serve:Run llama-server'
        'opencode:Generate OpenCode provider configuration'
        'pi:Generate pi provider configuration'
        'agent:Run the Web UI agent'
        'setup:Run setup.sh'
        'completion:Generate shell completion'
        'bench:Benchmark across backends and devices'
    )
    if (( CURRENT == 2 )); then
        _describe 'command' commands
        return
    fi
    case "${words[2]}" in
        config) _values 'config' show edit get set unset reset path open check default device split tensor-split main-gpu cuda context ngl threads flash parallel temp top-p extra-args memory host port api-key tools workspace mcp ;;
        models)
            if [[ "${words[3]:-}" == "remove" ]]; then
                _values 'remove' --keep-profiles --yes
            else
                _values 'models' list default info config add remove download alias aliases
            fi
            ;;
        serve) _values 'serve' status stop logs restart --background --open --all --router --agent --tools --no-tools --model --engine --profile --alias --models-max --memory-margin --host --port --workspace --mcp --sandbox --no-ui --raw --color --no-color --dry-run ;;
        opencode) _values 'opencode' config merge --write --merge --yes --dry-run --output --model --provider --name --host --port --max-output ;;
        pi) _values 'pi' run config merge --write --merge --yes --dry-run --output --model --provider --name --host --port --max-output --reasoning ;;
        sync) _values 'sync' host --pi --opencode --key --file --server-ip --save --dry-run ;;
        agent) _values 'agent' --workspace --shell --full --tools --mcp --sandbox --model --port --host --no-open --background --dry-run ;;
        bench) _values 'bench' --model --devices --contexts --ngl --threads --reps --warmup --delay --baseline --cooldown --quick --compare --json --csv --save --dry-run --parallel ;;
    esac
}
_llm "$@"
EOF
}

help_completion() {
    cat <<EOF
${BOLD}llm completion${NC} <bash|zsh>

Print a completion script.

  # bash
  llm completion bash > ~/.local/share/bash-completion/completions/llm

  # zsh
  llm completion zsh > "\${fpath[1]}/_llm"
EOF
}
