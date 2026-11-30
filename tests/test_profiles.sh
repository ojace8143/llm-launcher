#!/usr/bin/env bash
# Regression tests for named per-model profiles in lib/common.sh.
# Builds a throwaway LLM_HOME so no real models or profiles are touched.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/models" "$TMP/config/profiles"
touch "$TMP/models/alpha.gguf" "$TMP/models/dotted.model.gguf"

printf 'CONTEXT_SIZE="16384"\n' >"$TMP/config/profiles/alpha.16k.sh"
printf 'CONTEXT_SIZE="94208"\n' >"$TMP/config/profiles/alpha.92k.sh"
printf 'CONTEXT_SIZE="8192"\n' >"$TMP/config/profiles/dotted.model.sh"
printf 'CONTEXT_SIZE="65536"\n' >"$TMP/config/profiles/dotted.model.long.sh"

MODEL_DIR="$TMP/models"
LLM_HOME="$TMP"
export MODEL_DIR LLM_HOME
# shellcheck source=/dev/null
source "$ROOT/lib/common.sh"

failures=0
total=0

pass() {
    (( total++ )) || true
    printf "  PASS  %s\n" "$1"
}

fail() {
    (( total++ )) || true
    (( failures++ )) || true
    printf "  FAIL  %s\n" "$1"
}

check_eq() {
    local desc="$1" expected="$2" actual="$3"
    if [[ "$actual" == "$expected" ]]; then
        pass "$desc => $actual"
    else
        fail "$desc => expected '$expected', got '$actual'"
    fi
}

check_fails() {
    local desc="$1"
    shift
    if "$@" >/dev/null 2>&1; then
        fail "$desc => expected failure, got success"
    else
        pass "$desc => failed as expected"
    fi
}

check_succeeds() {
    local desc="$1"
    shift
    if "$@" >/dev/null 2>&1; then
        pass "$desc"
    else
        fail "$desc => expected success"
    fi
}

echo "=== Profile Regression Tests ==="
echo ""

echo "-- Paths and variants --"
check_eq "default path" \
    "$TMP/config/profiles/alpha.sh" \
    "$(profile_path "$MODEL_DIR/alpha.gguf" "")"
check_eq "variant path" \
    "$TMP/config/profiles/alpha.92k.sh" \
    "$(profile_path "$MODEL_DIR/alpha.gguf" 92k)"
check_eq "default keyword maps to default path" \
    "$TMP/config/profiles/alpha.sh" \
    "$(profile_path "$MODEL_DIR/alpha.gguf" default)"
check_eq "variants listed" \
    "16k 92k" \
    "$(profile_variants "$MODEL_DIR/alpha.gguf" | paste -sd' ' -)"
check_eq "dotted model variants" \
    "long" \
    "$(profile_variants "$MODEL_DIR/dotted.model.gguf" | paste -sd' ' -)"
check_eq "longest stem resolution" \
    "dotted.model" \
    "$(model_for_profile_base "dotted.model.long")"
check_eq "exact stem resolution" \
    "alpha" \
    "$(model_for_profile_base "alpha.16k")"

echo ""
echo "-- Selection --"
check_eq "explicit variant resolves" \
    "92k" \
    "$(select_profile_variant "$MODEL_DIR/alpha.gguf" 92k)"
check_eq "model with only variants and no default path errors" \
    "1" \
    "$(select_profile_variant "$MODEL_DIR/alpha.gguf" "" >/dev/null 2>&1; echo $?)"
check_fails "unknown variant" \
    select_profile_variant "$MODEL_DIR/alpha.gguf" nope
check_fails "invalid variant name" \
    select_profile_variant "$MODEL_DIR/alpha.gguf" "bad.name"

printf 'CONTEXT_SIZE="4096"\n' >"$TMP/config/profiles/alpha.sh"
check_eq "default profile now resolves to empty" \
    "" \
    "$(select_profile_variant "$MODEL_DIR/alpha.gguf" "")"
check_eq "default keyword resolves to empty" \
    "" \
    "$(select_profile_variant "$MODEL_DIR/alpha.gguf" default)"

echo ""
echo "-- Query parsing --"
check_eq "split model@variant" \
    "alpha	92k" \
    "$(split_model_variant "alpha@92k")"
check_eq "split plain model" \
    "alpha	" \
    "$(split_model_variant "alpha")"
check_eq "absolute path is not split" \
    "/tmp/a@b.gguf	" \
    "$(split_model_variant "/tmp/a@b.gguf")"
check_eq "profile beats env" \
    "alpha	16k" \
    "$(LLM_PROFILE=92k resolve_profile_selection "alpha@16k" "")"
check_eq "at-variant beats env" \
    "alpha	92k" \
    "$(LLM_PROFILE=16k resolve_profile_selection "alpha@92k" "")"
check_eq "env fallback" \
    "alpha	92k" \
    "$(LLM_PROFILE=92k resolve_profile_selection "alpha" "")"
check_fails "conflicting --profile and @variant" \
    resolve_profile_selection "alpha@16k" 92k

echo ""
echo "-- Context and entries --"
check_eq "variant context" \
    "94208" \
    "$(context_for_model "$MODEL_DIR/alpha.gguf" 92k)"
check_eq "default context" \
    "4096" \
    "$(context_for_model "$MODEL_DIR/alpha.gguf" "")"
check_eq "dotted variant context" \
    "65536" \
    "$(context_for_model "$MODEL_DIR/dotted.model.gguf" long)"
check_eq "entry ids for model with default and variants" \
    "alpha alpha.16k alpha.92k dotted.model dotted.model.long" \
    "$(list_model_entries | cut -f1 | paste -sd' ' -)"
check_eq "variant entry carries context" \
    "94208" \
    "$(list_model_entries | awk -F'\t' '$1 == "alpha.92k" { print $3 }')"
check_eq "variant entry carries model path" \
    "$MODEL_DIR/alpha.gguf" \
    "$(list_model_entries | awk -F'\t' '$1 == "alpha.92k" { print $4 }')"
check_eq "single-model query expands variants" \
    "alpha alpha.16k alpha.92k" \
    "$(list_model_entries alpha | cut -f1 | paste -sd' ' -)"
check_eq "model@variant query narrows to one entry" \
    "alpha.92k" \
    "$(list_model_entries alpha@92k | cut -f1 | paste -sd' ' -)"
check_fails "model@variant query rejects unknown variant" \
    list_model_entries alpha@nope

echo ""
echo "-- Router preset --"
preset="$TMP/preset.ini"
check_succeeds "write router preset" write_router_preset "$preset"
check_eq "router has default section" \
    "1" \
    "$(grep -c '^\[alpha\]$' "$preset")"
check_eq "router has 16k section" \
    "1" \
    "$(grep -c '^\[alpha\.16k\]$' "$preset")"
check_eq "router has 92k section" \
    "1" \
    "$(grep -c '^\[alpha\.92k\]$' "$preset")"
check_eq "92k section context" \
    "c = 94208" \
    "$(awk '/^\[alpha\.92k\]$/,/^$/' "$preset" | grep '^c = ')"
check_eq "dotted variant section" \
    "c = 65536" \
    "$(awk '/^\[dotted\.model\.long\]$/,/^$/' "$preset" | grep '^c = ')"

echo ""
if (( failures == 0 )); then
    printf "All %d checks passed.\n" "$total"
else
    printf "%d of %d checks failed.\n" "$failures" "$total"
    exit 1
fi
