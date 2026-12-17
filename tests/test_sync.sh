#!/usr/bin/env bash
# Tests for `llm sync`. A stub ssh runs remote commands inside a scratch
# "remote" home, so no network connection is made. Local pi and opencode
# files are only read, never written.
set -uo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LLM_HOME="$(cd "$TESTS_DIR/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf -- "$WORK"' EXIT

REMOTE_HOME="$WORK/remote-home"
STUB_BIN="$WORK/bin"
HOSTS_FILE="$WORK/sync-hosts.conf"
SSH_LOG="$WORK/ssh-connections.log"
PASS=0
FAIL=0

check() {
    local label="$1" ok="$2"
    if [[ "$ok" == 1 ]]; then
        echo "  PASS  $label"
        PASS=$((PASS + 1))
    else
        echo "  FAIL  $label"
        FAIL=$((FAIL + 1))
    fi
}

makeStub() {
    mkdir -p "$STUB_BIN" "$REMOTE_HOME"
    cat >"$STUB_BIN/ssh" <<'STUB'
#!/usr/bin/env bash
# Fake ssh: -G prints a minimal config; otherwise run the command locally
# with HOME pointed at the scratch remote home.
if [[ "${1:-}" == "-G" ]]; then
    printf 'hostname %s\n' "$2"
    exit 0
fi
# Log every connection so the test can check the shared-connection options.
printf '%s\n' "$*" >>"${FAKE_SSH_LOG:-/dev/null}"
while [[ "${1:-}" == -* ]]; do
    case "$1" in
        -o|-p|-l|-i) shift 2 ;;
        -O) exit 0 ;;
        *) shift ;;
    esac
done
host="$1"
shift
export HOME="$FAKE_REMOTE_HOME"
cd "$HOME" || exit 1
exec bash -c "$*"
STUB
    chmod +x "$STUB_BIN/ssh"
}

runSync() {
    PATH="$STUB_BIN:$PATH" FAKE_REMOTE_HOME="$REMOTE_HOME" FAKE_SSH_LOG="$SSH_LOG" \
        SYNC_HOSTS_FILE="$HOSTS_FILE" "$LLM_HOME/llm" sync "$@"
}

main() {
    makeStub
    local local_models_before local_models_after
    # A TEST-NET address routed through the default gateway gives the current
    # LAN source address without depending on a fixed host/interface.
    local remote_addr="192.0.2.10" local_ip
    local_ip="$(ip -4 route get "$remote_addr" 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="src"){print $(i+1); exit}}')"
    if [[ -z "$local_ip" ]]; then
        echo "SKIP: no IPv4 route to determine the detected LAN address"
        exit 0
    fi

    echo "== help and argument checks"
    runSync --help >/dev/null 2>&1
    check "help exits 0" "$([[ $? -eq 0 ]] && echo 1 || echo 0)"

    runSync >/dev/null 2>&1
    local rc=$?
    check "no host exits 2" "$([[ $rc -eq 2 ]] && echo 1 || echo 0)"

    runSync "$remote_addr" >/dev/null 2>&1
    rc=$?
    check "host without a target exits 2" "$([[ $rc -eq 2 ]] && echo 1 || echo 0)"

    runSync "$remote_addr" --file /etc/hosts >/dev/null 2>&1
    rc=$?
    check "--file outside HOME is refused" "$([[ $rc -ne 0 ]] && echo 1 || echo 0)"

    echo "== dry run changes nothing"
    runSync "$remote_addr" --pi --opencode --key --dry-run >/dev/null 2>&1
    rc=$?
    check "dry run exits 0" "$([[ $rc -eq 0 ]] && echo 1 || echo 0)"
    check "dry run creates no remote files" \
        "$([[ -z "$(ls -A "$REMOTE_HOME")" ]] && echo 1 || echo 0)"

    echo "== real push (detected address, no saving prompt in non-tty)"
    local_models_before="$(sha256sum "$HOME/.pi/agent/models.json" | cut -d' ' -f1)"
    runSync "$remote_addr" --pi --opencode --key >/dev/null 2>&1 </dev/null
    rc=$?
    check "push exits 0" "$([[ $rc -eq 0 ]] && echo 1 || echo 0)"

    local remote_models="$REMOTE_HOME/.pi/agent/models.json"
    check "pi models.json arrived" "$([[ -f "$remote_models" ]] && echo 1 || echo 0)"
    check "remote models.json uses the detected LAN address" \
        "$(grep -q "http://$local_ip:" "$remote_models" 2>/dev/null && ! grep -q '127.0.0.1' "$remote_models" && echo 1 || echo 0)"
    check "pi sessions were not sent" "$([[ ! -e "$REMOTE_HOME/.pi/agent/sessions" ]] && echo 1 || echo 0)"
    check "pi auth.json was not sent" "$([[ ! -e "$REMOTE_HOME/.pi/agent/auth.json" ]] && echo 1 || echo 0)"
    check "opencode service.json was not sent" "$([[ ! -e "$REMOTE_HOME/.config/opencode/service.json" ]] && echo 1 || echo 0)"
    check "opencode config arrived with the rewritten address" \
        "$(grep -q "http://$local_ip:" "$REMOTE_HOME/.config/opencode/opencode.jsonc" 2>/dev/null && echo 1 || echo 0)"

    local_models_after="$(sha256sum "$HOME/.pi/agent/models.json" | cut -d' ' -f1)"
    check "local models.json is unchanged" "$([[ "$local_models_before" == "$local_models_after" ]] && echo 1 || echo 0)"

    local env_file="$REMOTE_HOME/.config/llm-sync/env"
    check "env file exists" "$([[ -f "$env_file" ]] && echo 1 || echo 0)"
    check "env file is mode 600" "$([[ "$(stat -c %a "$env_file" 2>/dev/null)" == 600 ]] && echo 1 || echo 0)"
    check "env file exports LLM_LOCAL_API_KEY" "$(grep -q '^export LLM_LOCAL_API_KEY=' "$env_file" && echo 1 || echo 0)"
    check "rc file sources the env file" \
        "$(grep -q 'llm-sync/env' "$REMOTE_HOME/.profile" 2>/dev/null && echo 1 || echo 0)"

    echo "== rerun keeps one rc line and backs up replaced files"
    echo '{"stale": true}' >"$remote_models"
    runSync "$remote_addr" --pi --key >/dev/null 2>&1 </dev/null
    check "rerun exits 0" "$([[ $? -eq 0 ]] && echo 1 || echo 0)"
    local marker_count
    marker_count="$(grep -c '# llm sync env' "$REMOTE_HOME/.profile")"
    check "rc marker appears once" "$([[ "$marker_count" == 1 ]] && echo 1 || echo 0)"
    check "replaced models.json was kept as .bak" \
        "$(ls "$REMOTE_HOME/.pi/agent"/models.json.bak.* >/dev/null 2>&1 && echo 1 || echo 0)"

    echo "== identical content is skipped, no new backups"
    local bak_before bak_after
    bak_before="$(ls "$REMOTE_HOME/.pi/agent"/models.json.bak.* 2>/dev/null | wc -l)"
    # Backup names carry a one-second timestamp; wait so a new backup cannot
    # overwrite an existing one of the same name.
    sleep 1
    runSync "$remote_addr" --pi --key >/dev/null 2>&1 </dev/null
    check "repeat sync exits 0" "$([[ $? -eq 0 ]] && echo 1 || echo 0)"
    bak_after="$(ls "$REMOTE_HOME/.pi/agent"/models.json.bak.* 2>/dev/null | wc -l)"
    check "repeat sync with same content adds no backups" "$([[ "$bak_before" == "$bak_after" ]] && echo 1 || echo 0)"

    echo "== connection sharing"
    local connections shared
    connections="$(grep -c . "$SSH_LOG" || true)"
    shared="$(grep -c 'ControlPath=' "$SSH_LOG" || true)"
    check "every connection carries ControlPath" "$([[ "$connections" -gt 0 && "$connections" == "$shared" ]] && echo 1 || echo 0)"
    check "connections use ControlMaster=auto" "$(grep -q 'ControlMaster=auto' "$SSH_LOG" && echo 1 || echo 0)"
    check "the shared connection is closed with -O exit" "$(grep -q -- '-O exit' "$SSH_LOG" && echo 1 || echo 0)"
    local rsync_lines
    rsync_lines="$(grep 'rsync --server' "$SSH_LOG" || true)"
    check "rsync connections share the connection" "$([[ "$rsync_lines" == *ControlPath=* ]] && echo 1 || echo 0)"

    echo "== saved hosts"
    runSync host add laptop "$remote_addr" >/dev/null 2>&1
    check "host add exits 0" "$([[ $? -eq 0 ]] && echo 1 || echo 0)"
    listing="$(runSync host list 2>&1)"
    check "host list shows the host" "$([[ "$listing" == *laptop* ]] && echo 1 || echo 0)"
    runSync laptop --file "$HOME/.bashrc" --dry-run >/dev/null 2>&1
    check "saved name resolves for a sync" "$([[ $? -eq 0 ]] && echo 1 || echo 0)"
    runSync host remove laptop >/dev/null 2>&1
    check "host remove exits 0" "$([[ $? -eq 0 ]] && echo 1 || echo 0)"
    check "host file no longer lists it" "$(grep -q laptop "$HOSTS_FILE" && echo 0 || echo 1)"
    runSync host add host 1.2.3.4 >/dev/null 2>&1
    check "reserved name 'host' is refused" "$([[ $? -ne 0 ]] && echo 1 || echo 0)"

    echo
    echo "$PASS passed, $FAIL failed"
    (( FAIL == 0 ))
}

main "$@"
