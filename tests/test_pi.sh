#!/usr/bin/env bash
# Tests for pi config provider grouping and --prune merge.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
PASS=0
FAIL=0

pass() { PASS=$((PASS + 1)); printf '  PASS  %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf '  FAIL  %s\n' "$1"; }
check_contains() {
    local desc="$1" hay="$2" needle="$3"
    if [[ "$hay" == *"$needle"* ]]; then pass "$desc"; else fail "$desc (missing: $needle)"; fi
}

# Generated config groups models by their profile server port.
"$ROOT/llm" pi config >"$TMP/generated.json" 2>"$TMP/generated.err" || fail "pi config succeeds"
"$ROOT/llm" pi config >"$TMP/generated.json" 2>/dev/null
python3 - "$TMP/generated.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
p = d["providers"]
assert p["local"]["baseUrl"] == "http://127.0.0.1:9931/v1"
assert all(m["id"].startswith("bonsai27b.") for m in p["local"]["models"])
assert p["local-9932"]["baseUrl"] == "http://127.0.0.1:9932/v1"
assert any(m["id"] == "qwen4.72k" for m in p["local-9932"]["models"])
assert [m["id"] for m in p["local-9933"]["models"]] == ["inkling"]
assert p["local-9934"]["baseUrl"] == "http://127.0.0.1:9934/v1"
assert sorted(m["id"] for m in p["local-9934"]["models"]) == ["inkling.200k", "inkling.256k"]
by_id = {m["id"]: m for m in p["local-9934"]["models"]}
for mid in ("inkling.200k", "inkling.256k"):
    assert by_id[mid]["reasoning"] is True
    assert by_id[mid]["thinkingLevelMap"] == {
        "off": "none", "minimal": "minimal", "low": "low",
        "medium": "medium", "high": "high", "xhigh": "xhigh",
        "max": "max",
    }
assert "reasoning" not in p["local-9933"]["models"][0]
PY
if (( $? == 0 )); then pass "config groups providers by port"; else fail "config groups providers by port"; fi

# --prune replaces models in generated providers, removes stale ones, keeps other providers.
cat >"$TMP/existing.json" <<'JSON'
{
  "$schema": "https://pi.dev/schemas/models.schema.json",
  "providers": {
    "local": {
      "name": "old",
      "baseUrl": "http://127.0.0.1:9931/v1",
      "models": [
        {"id": "Inkling-2-Mini-UD-IQ4_XS"},
        {"id": "inkling.polystrata"},
        {"id": "bonsai27b.64k"}
      ]
    },
    "other": {
      "baseUrl": "https://example.invalid/v1",
      "models": [{"id": "custom-model"}]
    }
  }
}
JSON
out="$("$ROOT/llm" pi merge --prune --yes --output "$TMP/existing.json" 2>&1)"; rc=$?
check_contains "prune merge succeeds" "$rc" "0"
check_contains "prune reports removed stale local models" "$out" "Inkling-2-Mini-UD-IQ4_XS"
python3 - "$TMP/existing.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
p = d["providers"]
assert "other" in p and p["other"]["models"][0]["id"] == "custom-model"
assert "local-9932" in p and "local-9933" in p and "local-9934" in p
ids = [m["id"] for m in p["local"]["models"]]
assert all(i not in ids for i in ("Inkling-2-Mini-UD-IQ4_XS", "inkling.polystrata", "qwen4"))
assert all(i in ids for i in ("bonsai27b.52k", "bonsai27b.64k", "bonsai27b.92k"))
assert sorted(m["id"] for m in p["local-9934"]["models"]) == ["inkling.200k", "inkling.256k"]
assert all(m.get("reasoning") is True for m in p["local-9934"]["models"])
PY
if (( $? == 0 )); then pass "prune cleans generated provider and preserves unrelated providers"; else fail "prune cleans generated provider and preserves unrelated providers"; fi
if compgen -G "$TMP/existing.json.bak.*" >/dev/null; then pass "merge creates a backup"; else fail "merge creates a backup"; fi

# pi run selects the provider for the profile port.
run_out="$("$ROOT/llm" pi run inkling@256k --dry-run 2>&1)"
check_contains "pi run inkling@256k uses local-9934" "$run_out" "--provider local-9934 --model inkling.256k"
run_out="$("$ROOT/llm" pi run inkling@200k --dry-run 2>&1)"
check_contains "pi run inkling@200k uses local-9934" "$run_out" "--provider local-9934 --model inkling.200k"
run_out="$("$ROOT/llm" pi run qwen4@72k --dry-run 2>&1)"
check_contains "pi run qwen4@72k uses local-9932" "$run_out" "--provider local-9932 --model qwen4.72k"
run_out="$("$ROOT/llm" pi run inkling --dry-run 2>&1)"
check_contains "pi run inkling uses local-9933" "$run_out" "--provider local-9933 --model inkling"

echo
echo "$PASS passed, $FAIL failed"
(( FAIL == 0 ))
