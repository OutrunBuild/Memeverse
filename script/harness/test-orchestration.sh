#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo_root"

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

run_classify() {
    local name="$1"
    local changed_files="$2"
    local diff_file="${3-}"
    local expected_status="${4-0}"
    local record="$tmp_dir/$name.record.json"
    local stdout="$tmp_dir/$name.stdout"
    local status
    local -a changed_file_args=()

    mapfile -t changed_file_args <"$changed_files"

    set +e
    if [ -n "$diff_file" ]; then
        RUN_RECORD_PATH="$record" CHANGE_CLASSIFIER_DIFF_FILE="$diff_file" \
            bash script/harness/gate.sh --classify-only --changed-files "${changed_file_args[@]}" >"$stdout"
        status=$?
    else
        RUN_RECORD_PATH="$record" \
            bash script/harness/gate.sh --classify-only --changed-files "${changed_file_args[@]}" >"$stdout"
        status=$?
    fi
    set -e

    if [ "$status" -ne "$expected_status" ]; then
        echo "expected classify status $expected_status for $name, got $status" >&2
        return 1
    fi

    jq -e . "$record" >/dev/null
    jq -e . "$stdout" >/dev/null
    printf '%s\n' "$record"
}

run_classify_with_changed_args() {
    local name="$1"
    shift
    local expected_status="${1-0}"
    shift
    local record="$tmp_dir/$name.record.json"
    local stdout="$tmp_dir/$name.stdout"
    local status

    set +e
    RUN_RECORD_PATH="$record" \
        bash script/harness/gate.sh --classify-only "$@" >"$stdout"
    status=$?
    set -e

    if [ "$status" -ne "$expected_status" ]; then
        echo "expected classify status $expected_status for $name, got $status" >&2
        return 1
    fi

    jq -e . "$record" >/dev/null
    jq -e . "$stdout" >/dev/null
    printf '%s\n' "$record"
}

run_classify_from_subdir() {
    local name="$1"
    local subdir="$2"
    local expected_status="${3-0}"
    shift 3
    local record="$tmp_dir/$name.record.json"
    local stdout="$tmp_dir/$name.stdout"
    local stderr="$tmp_dir/$name.stderr"
    local status

    set +e
    (
        cd "$subdir"
        RUN_RECORD_PATH="$record" \
            bash ../script/harness/gate.sh --classify-only --changed-files "$@" >"$stdout" 2>"$stderr"
    )
    status=$?
    set -e

    if [ "$status" -ne "$expected_status" ]; then
        echo "expected classify status $expected_status for $name, got $status" >&2
        return 1
    fi

    jq -e . "$record" >/dev/null
    jq -e . "$stdout" >/dev/null
    printf '%s\n' "$record"
}

run_classify_capture() {
    local name="$1"
    local mode="$2"
    shift 2
    local stdout="$tmp_dir/$name.stdout"
    local stderr="$tmp_dir/$name.stderr"
    local status

    set +e
    bash script/harness/gate.sh --classify-only "$mode" "$@" >"$stdout" 2>"$stderr"
    status=$?
    set -e

    printf '%s\n%s\n%s\n' "$status" "$stdout" "$stderr"
}

materialize_test_mapping_tests() {
    local policy_file="$1"
    local repo="$2"
    local test_path

    while IFS= read -r test_path; do
        mkdir -p "$repo/$(dirname "$test_path")"
        : >"$repo/$test_path"
    done < <(jq -r '
        [
          .test_mapping[]?.tests[]?,
          .test_mapping[]?.rules[]?.change_tests[]?,
          .test_mapping[]?.rules[]?.evidence_tests[]?
        ] | unique[]
    ' "$policy_file")
}

materialize_policy_spec_docs() {
    local policy_file="$1"
    local repo="$2"
    local doc_path

    while IFS= read -r doc_path; do
        [ -n "$doc_path" ] || continue
        mkdir -p "$repo/$(dirname "$doc_path")"
        : >"$repo/$doc_path"
    done < <(jq -r '
        [
          .orchestration_rules.spec_ownership[]?.specs[]?,
          .orchestration_rules.spec_anchors.product_truth_root_docs[]?
        ] | unique[]
    ' "$policy_file")
}

materialize_valid_adr_tree() {
    local repo="$1"

    mkdir -p "$repo/docs/adr"
    cat >"$repo/docs/adr/template.md" <<'EOF'
---
id: ADR-0000
title: TBD
status: proposed
date: 2026-01-01
supersedes: []
superseded_by: []
---

# ADR-0000: TBD

## Context

TBD

## Decision

TBD

## Consequences

TBD
EOF
    cat >"$repo/docs/adr/0001-baseline.md" <<'EOF'
---
id: ADR-0001
title: Baseline
status: accepted
date: 2026-01-01
supersedes: []
superseded_by: []
---

# ADR-0001: Baseline

## Context

Baseline context.

## Decision

Baseline decision.

## Consequences

Baseline consequences.
EOF
    cat >"$repo/docs/adr/README.md" <<'EOF'
# Architecture Decision Records

| ID | Title | Status | Date | File |
| --- | --- | --- | --- | --- |
| ADR-0001 | Baseline | accepted | 2026-01-01 | [0001-baseline.md](0001-baseline.md) |
EOF
}

prepare_gate_scratch_repo_base() {
    local repo="$1"

    mkdir -p "$repo/script/harness" "$repo/.harness" "$repo/docs/spec" "$repo/src"
    cp script/harness/gate.sh script/harness/check-spec-anchors.sh \
        script/harness/check-adr.sh script/harness/check-code-containment.sh \
        "$repo/script/harness/"
    cp -R script/harness/lib "$repo/script/harness/"
    cp -R .harness/policy.json .harness/schemas "$repo/.harness/"
    jq '.orchestration_rules.spec_ownership = [{"match":"^src/Foo\\.sol$","specs":["docs/spec/example.md"]}] + .orchestration_rules.spec_ownership' \
        "$repo/.harness/policy.json" >"$repo/.harness/policy.json.tmp"
    mv "$repo/.harness/policy.json.tmp" "$repo/.harness/policy.json"
    materialize_test_mapping_tests "$repo/.harness/policy.json" "$repo"
    materialize_policy_spec_docs "$repo/.harness/policy.json" "$repo"
    materialize_valid_adr_tree "$repo"
    printf 'contract Foo {\n    function bar() external {}\n}\n' >"$repo/src/Foo.sol"
}

run_gate_adr_scratch_case() {
    local name="$1"
    local mode="$2"
    local adr_store="$3"
    local local_only="$4"
    shift 4
    local repo="$tmp_dir/$name.repo"
    local record="$tmp_dir/$name.record.json"
    local stdout="$tmp_dir/$name.stdout"
    local status
    local -a gate_args=()

    prepare_gate_scratch_repo_base "$repo"
    jq --argjson local_only "$local_only" \
        '.orchestration_rules.adr.local_only = $local_only | .orchestration_rules.adr.required_paths = ["^\\.harness/policy\\.json$"]' \
        "$repo/.harness/policy.json" >"$repo/.harness/policy.json.tmp"
    mv "$repo/.harness/policy.json.tmp" "$repo/.harness/policy.json"
    if [ "$adr_store" = "absent" ]; then
        rm -rf "$repo/docs/adr"
    fi
    printf 'plain doc\n' >"$repo/docs/spec/example.md"
    (
        cd "$repo"
        git init -q
        git config user.email test@example.invalid
        git config user.name "Harness Test"
        git add .
        git commit -q -m baseline
    )

    if [ "$mode" = "classify" ]; then
        gate_args=(--classify-only "$@")
    else
        gate_args=(--profile fast "$@")
    fi

    set +e
    (
        cd "$repo"
        RUN_RECORD_PATH="$record" bash script/harness/gate.sh "${gate_args[@]}" >"$stdout" 2>&1
    )
    status=$?
    set -e
    printf '%s\n%s\n' "$status" "$record"
}

run_default_classify_in_scratch_repo() {
    local name="$1"
    local dirty_file="$2"
    local repo="$tmp_dir/$name.repo"
    local record="$tmp_dir/$name.record.json"

    mkdir -p "$repo/script/harness" "$repo/.harness"
    cp script/harness/gate.sh "$repo/script/harness/gate.sh"
    cp -R .harness/policy.json .harness/schemas "$repo/.harness/"
    materialize_test_mapping_tests "$repo/.harness/policy.json" "$repo"
    materialize_policy_spec_docs "$repo/.harness/policy.json" "$repo"
    (
        cd "$repo"
        git init -q
        git config user.email test@example.invalid
        git config user.name "Harness Test"
        git add .
        git commit -q -m baseline
        mkdir -p "$(dirname "$dirty_file")"
        printf 'dirty\n' >"$dirty_file"
        RUN_RECORD_PATH="$record" bash script/harness/gate.sh --classify-only >/dev/null
    )

    jq -e . "$record" >/dev/null
    printf '%s\n' "$record"
}

# Shared setup for test_mapping rejection tests: copy gate + policy + test files
# into a fresh scratch repo, inject one bad reference, run classify, return stderr.
# Args: <case-name> <policy-mutation-jq-filter> <injected-test-path>
# Side effects: writes $tmp_dir/<case-name>.stderr; echoes the case-name on success.
run_test_mapping_rejection_case() {
    local case_name="$1"
    local mutation_filter="$2"
    local injected_test="$3"
    local repo="$tmp_dir/$case_name.repo"
    local stderr="$tmp_dir/$case_name.stderr"
    local policy="$repo/.harness/policy.json"
    local status

    mkdir -p "$repo/script/harness" "$repo/.harness"
    cp script/harness/gate.sh "$repo/script/harness/gate.sh"
    cp -R .harness/policy.json .harness/schemas "$repo/.harness/"
    materialize_test_mapping_tests "$policy" "$repo"
    materialize_policy_spec_docs "$policy" "$repo"
    jq --arg test "$injected_test" "$mutation_filter" "$policy" >"$policy.tmp"
    mv "$policy.tmp" "$policy"

    (
        cd "$repo"
        git init -q
        git config user.email test@example.invalid
        git config user.name "Harness Test"
        git add .
        git commit -q -m baseline
        printf 'dirty\n' >README.md
    )

    set +e
    (
        cd "$repo"
        bash script/harness/gate.sh --classify-only
    ) >/dev/null 2>"$stderr"
    status=$?
    set -e

    [ "$status" -ne 0 ] || {
        echo "$case_name: invalid test_mapping reference was accepted" >&2
        return 1
    }
    grep -Fq "\"path\":\"$injected_test\"" "$stderr" || {
        echo "$case_name: injected test path missing from gate error output" >&2
        return 1
    }
    printf '%s\n' "$case_name"
}

# Table-driven coverage of validate_test_mapping_references (gate.sh).
# The validator checks three reference sources (mapping.tests, rules[].change_tests,
# rules[].evidence_tests) and two rejection branches (format, existence). Each row
# pins one (source x branch) cell so deleting the matching validator branch turns
# this test red.
#
# Row 4 is a STRONG sentinel: its path contains "/../" but still resolves (via
# bash [ -f ]) to an existing repo file. If the format branch is removed, the
# existence check passes and gate silently accepts the non-canonical path -- a
# real acceptance escape, not just a changed reason string. A weak sentinel
# (e.g. a glob "test/swap/*.t.sol") would only drop from format to "missing" and
# still be rejected, so it cannot detect format-branch removal.
assert_invalid_test_mapping_references_are_rejected() {
    local missing_test="test/swap/MissingMappingTest.t.sol"
    local rule_pointer='/test_mapping/memeverse/rules/'
    local tests_pointer='/test_mapping/memeverse/tests/'
    local fmt_reason='must be a concrete repository test path ending in .t.sol'
    local missing_reason='file does not exist'
    local case_stderr
    local pointer

    # Row 1: source = change_tests, branch = existence.
    pointer="$rule_pointer$(jq -r '
        .test_mapping.memeverse.rules | to_entries[]
        | select(.value.id == "swap-dynamic-fee-facet") | .key
    ' .harness/policy.json)/change_tests/0"
    case_stderr="$tmp_dir/change-tests-missing.stderr"
    run_test_mapping_rejection_case change-tests-missing \
        '(.test_mapping.memeverse.rules[]
          | select(.id == "swap-dynamic-fee-facet")
          | .change_tests[0]) = $test' \
        "$missing_test" >/dev/null
    grep -Fq "\"pointer\":\"$pointer\"" "$case_stderr"
    grep -Fq "\"reason\":\"$missing_reason\"" "$case_stderr"

    # Row 2: source = evidence_tests, branch = existence.
    pointer="$rule_pointer$(jq -r '
        .test_mapping.memeverse.rules | to_entries[]
        | select(.value.id == "swap-dynamic-fee-facet") | .key
    ' .harness/policy.json)/evidence_tests/0"
    case_stderr="$tmp_dir/evidence-tests-missing.stderr"
    run_test_mapping_rejection_case evidence-tests-missing \
        '(.test_mapping.memeverse.rules[]
          | select(.id == "swap-dynamic-fee-facet")
          | .evidence_tests[0]) = $test' \
        "$missing_test" >/dev/null
    grep -Fq "\"pointer\":\"$pointer\"" "$case_stderr"
    grep -Fq "\"reason\":\"$missing_reason\"" "$case_stderr"

    # Row 3: source = mapping.tests, branch = existence.
    # Production policy has no top-level tests array, so this also exercises the
    # validator's $mapping.tests traversal branch that real data never reaches.
    pointer="${tests_pointer}0"
    case_stderr="$tmp_dir/tests-missing.stderr"
    run_test_mapping_rejection_case tests-missing \
        '.test_mapping.memeverse.tests = [$test]' \
        "$missing_test" >/dev/null
    grep -Fq "\"pointer\":\"$pointer\"" "$case_stderr"
    grep -Fq "\"reason\":\"$missing_reason\"" "$case_stderr"

    # Row 4: source = change_tests, branch = format (strong sentinel).
    pointer="$rule_pointer$(jq -r '
        .test_mapping.memeverse.rules | to_entries[]
        | select(.value.id == "swap-dynamic-fee-facet") | .key
    ' .harness/policy.json)/change_tests/0"
    case_stderr="$tmp_dir/change-tests-format.stderr"
    run_test_mapping_rejection_case change-tests-format \
        '(.test_mapping.memeverse.rules[]
          | select(.id == "swap-dynamic-fee-facet")
          | .change_tests[0]) = $test' \
        'test/swap/../swap/FeeMath.t.sol' >/dev/null
    grep -Fq "\"pointer\":\"$pointer\"" "$case_stderr"
    grep -Fq "\"reason\":\"$fmt_reason\"" "$case_stderr"
}

assert_test_mapping_completeness_rejects_orphan() {
    local case_name="completeness-orphan"
    local repo="$tmp_dir/$case_name.repo"
    local stderr="$tmp_dir/$case_name.stderr"
    local status

    mkdir -p "$repo/script/harness" "$repo/.harness"
    cp script/harness/gate.sh "$repo/script/harness/gate.sh"
    cp -R .harness/policy.json .harness/schemas "$repo/.harness/"
    materialize_test_mapping_tests "$repo/.harness/policy.json" "$repo"
    materialize_policy_spec_docs "$repo/.harness/policy.json" "$repo"
    printf 'contract OrphanCompletenessProbe {}\n' >"$repo/test/swap/OrphanCompletenessProbe.t.sol"

    set +e
    (
        cd "$repo"
        bash script/harness/gate.sh --classify-only
    ) >/dev/null 2>"$stderr"
    status=$?
    set -e

    [ "$status" -ne 0 ] || {
        echo "$case_name: orphan test file was accepted" >&2
        return 1
    }
    grep -Fq "test file not covered by test_mapping or testing_gaps: test/swap/OrphanCompletenessProbe.t.sol" "$stderr" || {
        echo "$case_name: orphan test path missing from gate error output" >&2
        return 1
    }
    grep -Fq "test_mapping completeness validation failed" "$stderr" || {
        echo "$case_name: completeness failure message missing from gate error output" >&2
        return 1
    }
}

assert_delegated_review_rules_are_rejected_and_removed() {
    local repo="$tmp_dir/delegated-review-rules.repo"
    local stderr="$tmp_dir/delegated-review-rules.stderr"
    local policy="$repo/.harness/policy.json"
    local status

    mkdir -p "$repo/script/harness" "$repo/.harness"
    cp script/harness/gate.sh "$repo/script/harness/gate.sh"
    cp -R .harness/policy.json .harness/schemas "$repo/.harness/"
    materialize_test_mapping_tests "$policy" "$repo"
    jq '.delegated_review_rules = []' \
        "$policy" >"$policy.tmp" && mv "$policy.tmp" "$policy"

    (
        cd "$repo"
        git init -q
        git config user.email test@example.invalid
        git config user.name "Harness Test"
        git add .
        git commit -q -m baseline
        printf 'dirty\n' >README.md
    )

    set +e
    (
        cd "$repo"
        bash script/harness/gate.sh --classify-only
    ) >/dev/null 2>"$stderr"
    status=$?
    set -e

    [ "$status" -ne 0 ] || {
        echo "delegated_review_rules top-level field was accepted" >&2
        return 1
    }
    grep -Fqx '[gate] ERROR: policy schema validation failed' "$stderr"

    for production_file in \
        .harness/policy.json \
        .harness/schemas/policy.schema.json \
        script/harness/gate.sh; do
        if grep -Fq 'delegated_review_rules' "$production_file"; then
            echo "delegated_review_rules remains in $production_file" >&2
            return 1
        fi
    done
    if grep -Fq 'delegatedReviewRule' .harness/schemas/policy.schema.json; then
        echo 'delegatedReviewRule remains in policy schema' >&2
        return 1
    fi
}

# MR-48 regression: tokens/commands/legacy_roots were removed from blockRule.
# Any rule carrying them (alone or combined with paths) must be rejected at
# schema validation, not silently skipped by the gate hard-block loop. A future
# re-introduction of these fields would let the injected rule pass validation,
# so the nonzero-exit assertion below pins the fail-loud invariant.
assert_block_rule_removed_variants_are_rejected() {
    local forbidden_rules
    forbidden_rules=(
        '{"id":"block-rule-tokens","message":"tokens variant must be rejected","tokens":["MEMECOIN"]}'
        '{"id":"block-rule-commands","message":"commands variant must be rejected","commands":["forge_build"]}'
        '{"id":"block-rule-legacy-roots","message":"legacy_roots variant must be rejected","legacy_roots":true}'
        '{"id":"block-rule-paths-tokens","message":"paths+tokens combined must be rejected","paths":["src/**"],"tokens":["MEMECOIN"]}'
    )

    for rule_json in "${forbidden_rules[@]}"; do
        local rule_id
        rule_id="$(jq -r '.id' <<<"$rule_json")"
        local repo="$tmp_dir/block-rule-$rule_id.repo"
        local stderr="$tmp_dir/block-rule-$rule_id.stderr"
        local policy="$repo/.harness/policy.json"
        local status

        mkdir -p "$repo/script/harness" "$repo/.harness"
        cp script/harness/gate.sh "$repo/script/harness/gate.sh"
        cp -R .harness/policy.json .harness/schemas "$repo/.harness/"
        materialize_test_mapping_tests "$policy" "$repo"
        jq --argjson rule "$rule_json" '.hard_blocks += [$rule]' \
            "$policy" >"$policy.tmp" && mv "$policy.tmp" "$policy"

        (
            cd "$repo"
            git init -q
            git config user.email test@example.invalid
            git config user.name "Harness Test"
            git add .
            git commit -q -m baseline
            printf 'dirty\n' >README.md
        )

        set +e
        (
            cd "$repo"
            bash script/harness/gate.sh --classify-only
        ) >/dev/null 2>"$stderr"
        status=$?
        set -e

        [ "$status" -ne 0 ] || {
            echo "$rule_id rule with a removed blockRule field was accepted" >&2
            return 1
        }
        grep -Fqx '[gate] ERROR: policy schema validation failed' "$stderr"
    done
}

# CI-002 regression: shared fee/facet source files consumed by multiple facets
# must be registered in each consuming rule's paths, so a standalone change to
# any shared file selects the consumer suites (settlement reentrancy / dynamic
# fee revert propagation) in the fast gate, not just swap-facet. gate.sh matches
# rules by path then unions the rule's tests; it does not expand Solidity
# imports or inheritance, so a shared file only in swap-facet.paths silently
# drops the consumer suites from targeted_tests.
assert_shared_facet_paths_map_to_consumers() {
    # SettlementFacet inherits MemeverseSwapFeeBase (which is FacetGuard) and
    # imports SwapFeeMath / SwapGuardMath; its external fns are gated by the
    # FacetGuard onlyViaRouter modifier. All four shared files must map here so
    # a standalone change to any selects the settlement reentrancy / same-pool /
    # sequential suites.
    local settlement_paths
    settlement_paths="$(jq -r '.test_mapping.memeverse.rules[]
        | select(.id == "swap-settlement-facet") | .paths[]' .harness/policy.json)"
    grep -Fqx "src/swap/MemeverseSwapFeeBase.sol" <<<"$settlement_paths"
    grep -Fqx "src/swap/libraries/SwapFeeMath.sol" <<<"$settlement_paths"
    grep -Fqx "src/swap/libraries/SwapGuardMath.sol" <<<"$settlement_paths"
    grep -Fqx "src/swap/FacetGuard.sol" <<<"$settlement_paths"

    # DynamicFeeFacet inherits FacetGuard (its dispatch guard); the
    # facet-to-facet delegatecall seam (_delegatecallDynamicFeeFacet) that the
    # revert-propagation suites exercise lives in MemeverseSwapFeeBase; and the
    # public-swap revert path executes SwapFeeMath / SwapGuardMath before the
    # delegatecall, so mapping them here is the symmetric defensive coverage.
    local dynamic_fee_paths
    dynamic_fee_paths="$(jq -r '.test_mapping.memeverse.rules[]
        | select(.id == "swap-dynamic-fee-facet") | .paths[]' .harness/policy.json)"
    grep -Fqx "src/swap/FacetGuard.sol" <<<"$dynamic_fee_paths"
    grep -Fqx "src/swap/MemeverseSwapFeeBase.sol" <<<"$dynamic_fee_paths"
    grep -Fqx "src/swap/libraries/SwapFeeMath.sol" <<<"$dynamic_fee_paths"
    grep -Fqx "src/swap/libraries/SwapGuardMath.sol" <<<"$dynamic_fee_paths"
}

# Shared deploy-script dependencies must be listed in every consuming script
# rule's paths, because fast-gate test selection matches changed paths
# explicitly against each rule (no import/inheritance expansion and no
# fallback); an omission silently drops the consumer script suites from
# targeted_tests.
assert_shared_script_paths_map_to_consumers() {
    local script_paths
    script_paths="$(jq -r '.test_mapping.memeverse.rules[]
        | select(.id == "script-memeverse-script") | .paths[]' .harness/policy.json)"
    grep -Fqx "script/BaseScript.s.sol" <<<"$script_paths"
    grep -Fqx "script/RealV4PoolManagerBytecode.sol" <<<"$script_paths"
    grep -Fqx "script/deployment/OutrunDeployer.sol" <<<"$script_paths"
    grep -Fqx "script/deployment/interfaces/IOutrunDeployer.sol" <<<"$script_paths"

    local script_change_tests script_evidence_tests
    script_change_tests="$(jq -r '.test_mapping.memeverse.rules[]
        | select(.id == "script-memeverse-script") | .change_tests[]' .harness/policy.json)"
    script_evidence_tests="$(jq -r '.test_mapping.memeverse.rules[]
        | select(.id == "script-memeverse-script") | .evidence_tests[]' .harness/policy.json)"
    grep -Fqx "test/script/MemeverseScriptLauncherDeployment.t.sol" <<<"$script_change_tests"
    grep -Fqx "test/script/MemeverseScriptLauncherDeployment.t.sol" <<<"$script_evidence_tests"

    local hook_proxy_paths
    hook_proxy_paths="$(jq -r '.test_mapping.memeverse.rules[]
        | select(.id == "script-hook-proxy-deploy") | .paths[]' .harness/policy.json)"
    grep -Fqx "script/BaseScript.s.sol" <<<"$hook_proxy_paths"
    grep -Fqx "script/deployment/Create3AddressLib.sol" <<<"$hook_proxy_paths"
    grep -Fqx "script/deployment/OutrunDeployer.sol" <<<"$hook_proxy_paths"
    grep -Fqx "script/deployment/interfaces/IOutrunDeployer.sol" <<<"$hook_proxy_paths"

    local referral_paths
    referral_paths="$(jq -r '.test_mapping.memeverse.rules[]
        | select(.id == "script-referral-registry-deploy") | .paths[]' .harness/policy.json)"
    grep -Fqx "script/BaseScript.s.sol" <<<"$referral_paths"
    grep -Fqx "script/deployment/Create3AddressLib.sol" <<<"$referral_paths"
    grep -Fqx "script/deployment/OutrunDeployer.sol" <<<"$referral_paths"
    grep -Fqx "script/deployment/interfaces/IOutrunDeployer.sol" <<<"$referral_paths"
}

# Every configured test-mapping rule path must resolve to an existing file;
# stale rule paths silently stop selecting tests when the file is moved.
assert_test_mapping_paths_exist() {
    local path
    while IFS= read -r path; do
        [ -n "$path" ] || continue
        if [ ! -f "$path" ]; then
            echo "test_mapping rule path does not exist: $path" >&2
            return 1
        fi
    done < <(jq -r '.test_mapping.memeverse.rules[]?.paths[]?' .harness/policy.json)
}

# Fail-closed mapping invariant: every production Solidity source must match a
# test-mapping rule path or be explicitly declared in testing_gaps, mirroring
# the gate's classification check so new sources cannot land unclassified.
assert_production_sources_are_classified() {
    local file pattern gap_path classified
    local -a rule_paths=()
    local -a gap_paths=()

    mapfile -t rule_paths < <(jq -r '.test_mapping.memeverse.rules[]?.paths[]?' .harness/policy.json)
    mapfile -t gap_paths < <(jq -r '.testing_gaps.memeverse[]?.paths[]?' .harness/policy.json)

    while IFS= read -r file; do
        [ -n "$file" ] || continue
        classified=0
        for pattern in "${rule_paths[@]}"; do
            if [[ "$file" =~ $pattern ]]; then
                classified=1
                break
            fi
        done
        if [ "$classified" -eq 0 ]; then
            for gap_path in "${gap_paths[@]}"; do
                if [ "$file" = "$gap_path" ]; then
                    classified=1
                    break
                fi
            done
        fi
        if [ "$classified" -eq 0 ]; then
            echo "production Solidity source is not classified by test_mapping or testing_gaps: $file" >&2
            return 1
        fi
    done < <(find src script -name '*.sol' | sort)
}

write_changed_files() {
    local name="$1"
    shift
    local file="$tmp_dir/$name.changed"
    printf '%s\n' "$@" >"$file"
    printf '%s\n' "$file"
}

write_diff() {
    local name="$1"
    local path="$2"
    local removed="$3"
    local added="$4"
    local file="$tmp_dir/$name.diff"
    cat >"$file" <<EOF
diff --git a/$path b/$path
--- a/$path
+++ b/$path
@@ -1 +1 @@
-$removed
+$added
EOF
    printf '%s\n' "$file"
}

write_multi_diff() {
    local name="$1"
    shift
    local file="$tmp_dir/$name.diff"
    : >"$file"

    while [ "$#" -gt 0 ]; do
        local path="$1"
        local removed="$2"
        local added="$3"
        shift 3
        cat >>"$file" <<EOF
diff --git a/$path b/$path
--- a/$path
+++ b/$path
@@ -1 +1 @@
-$removed
+$added
EOF
    done

    printf '%s\n' "$file"
}

run_spec_anchors_json() {
    local name="$1"
    local root="$2"
    shift 2
    local stdout="$tmp_dir/$name.stdout"
    local status

    set +e
    bash script/harness/check-spec-anchors.sh --root "$root" --json "$@" >"$stdout"
    status=$?
    set -e

    printf '%s\n%s\n' "$status" "$stdout"
}

create_spec_anchor_root() {
    local root="$1"

    mkdir -p "$root/docs/spec" "$root/src" "$root/test" "$root/script/harness" "$root/.harness"
    printf 'contract Foo {\n    function bar() external {}\n}\n' >"$root/src/Foo.sol"
    printf 'contract ExampleTest {\n    function testGood() external {}\n}\n' >"$root/test/Example.t.sol"
    write_fixture_spec_policy "$root" '[]' '[]'
}

run_gate_verify_in_scratch_repo() {
    local name="$1"
    local doc_content="$2"
    local policy_filter="${3-}"
    local repo="$tmp_dir/$name.repo"
    local record="$tmp_dir/$name.record.json"
    local stdout="$tmp_dir/$name.stdout"
    local status

    prepare_gate_scratch_repo_base "$repo"
    if [ -n "$policy_filter" ]; then
        jq "$policy_filter" "$repo/.harness/policy.json" >"$repo/.harness/policy.json.tmp"
        mv "$repo/.harness/policy.json.tmp" "$repo/.harness/policy.json"
    fi
    printf '%s\n' "$doc_content" >"$repo/docs/spec/example.md"
    (
        cd "$repo"
        git init -q
        git config user.email test@example.invalid
        git config user.name "Harness Test"
        git add .
        git commit -q -m baseline
    )

    set +e
    (
        cd "$repo"
        RUN_RECORD_PATH="$record" bash script/harness/gate.sh --changed-files docs/spec/example.md >"$stdout" 2>&1
    )
    status=$?
    set -e

    printf '%s\n%s\n' "$status" "$record"
}

assert_spec_anchor_checker() {
    local good_root="$tmp_dir/spec-anchors-good.root"
    local bad_root="$tmp_dir/spec-anchors-bad.root"
    local baseline_root="$tmp_dir/spec-anchors-baseline.root"
    local update_root="$tmp_dir/spec-anchors-update.root"
    local -a run

    create_spec_anchor_root "$good_root"
    cat >"$good_root/docs/spec/good.md" <<'EOF'
当前实现见 `src/Foo.sol::bar` 与 `test/Example.t.sol::testGood`。
EOF
    mapfile -t run < <(run_spec_anchors_json spec-anchors-good "$good_root")
    [ "${run[0]}" -eq 0 ]
    jq -e '
      .ok == true and
      .checked_docs == 1 and
      .checked_anchors == 2 and
      (.anchors | length) == 2 and
      ([.anchors[] | select(.status == "current")] | length) == 2 and
      .violations == [] and
      .baseline_used == 0
    ' "${run[1]}" >/dev/null

    create_spec_anchor_root "$bad_root"
    cat >"$bad_root/docs/spec/bad.md" <<'EOF'
缺失符号 `src/Foo.sol::missingSymbol` 与 `test/Example.t.sol::testMissing`。

缺失文件 `src/Missing.sol::anything`。

本段没有锚点。
EOF
    mapfile -t run < <(run_spec_anchors_json spec-anchors-bad "$bad_root")
    [ "${run[0]}" -eq 1 ]
    jq -e '
      .ok == false and
      .checked_anchors == 3 and
      (.anchors | length) == 3 and
      ([.anchors[] | select(.status == "missing")] | length) == 3 and
      (.violations | length) == 3 and
      ([.violations[] | select(.reason == "missing_symbol" and .anchor == "src/Foo.sol::missingSymbol")] | length) == 1 and
      ([.violations[] | select(.reason == "missing_test_symbol" and .anchor == "test/Example.t.sol::testMissing")] | length) == 1 and
      ([.violations[] | select(.reason == "missing_file" and .anchor == "src/Missing.sol::anything")] | length) == 1
    ' "${run[1]}" >/dev/null

    create_spec_anchor_root "$baseline_root"
    cat >"$baseline_root/docs/spec/bad.md" <<'EOF'
缺失符号 `src/Foo.sol::missingSymbol`。
EOF
    mkdir -p "$baseline_root/script/harness"
    cat >"$baseline_root/script/harness/spec-anchors-baseline.json" <<'EOF'
{
  "version": 2,
  "unresolved_anchors": [
    {
      "doc": "docs/spec/bad.md",
      "anchor": "src/Foo.sol::missingSymbol",
      "reason": "legacy fixture"
    }
  ]
}
EOF
    mapfile -t run < <(run_spec_anchors_json spec-anchors-baseline "$baseline_root")
    [ "${run[0]}" -eq 0 ]
    jq -e '
      .ok == true and
      .violations == [] and
      .baseline_used == 1 and
      .anchors[0].status == "stale"
    ' "${run[1]}" >/dev/null

    cp -R "$bad_root" "$update_root"
    mapfile -t run < <(run_spec_anchors_json spec-anchors-update "$update_root" --update-baseline --accept-new)
    [ "${run[0]}" -eq 0 ]
    jq -e '
      .ok == true and
      .violations == [] and
      .baseline_used == 3 and
      (.anchors | length) == 3 and
      ([.anchors[] | select(.status == "stale")] | length) == 3
    ' "${run[1]}" >/dev/null
    jq -e '
      .version == 2 and
      (.unresolved_anchors | length) == 3 and
      ([.unresolved_anchors[] | select(.reason == "pre-existing legacy violation (baseline snapshot)")] | length) == 3
    ' "$update_root/script/harness/spec-anchors-baseline.json" >/dev/null
    mapfile -t run < <(run_spec_anchors_json spec-anchors-update-check "$update_root")
    [ "${run[0]}" -eq 0 ]
    jq -e '
      .ok == true and
      .violations == [] and
      .baseline_used == 3 and
      ([.anchors[] | select(.status == "stale")] | length) == 3
    ' "${run[1]}" >/dev/null

    local root_doc_root="$tmp_dir/spec-anchors-root-doc.root"
    create_spec_anchor_root "$root_doc_root"
    write_fixture_spec_policy "$root_doc_root" '["docs/operations.md"]' '[]'
    cat >"$root_doc_root/docs/operations.md" <<'EOF'
根文档锚点 `src/Foo.sol::bar`。
EOF
    mapfile -t run < <(run_spec_anchors_json spec-anchors-root-doc "$root_doc_root")
    [ "${run[0]}" -eq 0 ]
    jq -e '
      .ok == true and
      .checked_docs == 1 and
      .checked_anchors == 1 and
      .anchors == [{"doc": "docs/operations.md", "anchor": "src/Foo.sol::bar", "status": "current"}]
    ' "${run[1]}" >/dev/null

    local mixed_root="$tmp_dir/spec-anchors-mixed.root"
    create_spec_anchor_root "$mixed_root"
    cat >"$mixed_root/docs/spec/mixed.md" <<'EOF'
一个豁免锚点 `src/Foo.sol::missingSymbol`，一个未豁免锚点 `src/Foo.sol::otherMissing`。
EOF
    mkdir -p "$mixed_root/script/harness"
    cat >"$mixed_root/script/harness/spec-anchors-baseline.json" <<'EOF'
{
  "version": 2,
  "unresolved_anchors": [
    {
      "doc": "docs/spec/mixed.md",
      "anchor": "src/Foo.sol::missingSymbol",
      "reason": "legacy fixture"
    }
  ]
}
EOF
    mapfile -t run < <(run_spec_anchors_json spec-anchors-mixed "$mixed_root")
    [ "${run[0]}" -eq 1 ]
    jq -e '
      .ok == false and
      .baseline_used == 1 and
      ([.anchors[] | select(.anchor == "src/Foo.sol::missingSymbol" and .status == "stale")] | length) == 1 and
      ([.anchors[] | select(.anchor == "src/Foo.sol::otherMissing" and .status == "missing")] | length) == 1 and
      ([.violations[] | select(.anchor == "src/Foo.sol::otherMissing" and .reason == "missing_symbol")] | length) == 1
    ' "${run[1]}" >/dev/null

    local skip_root="$tmp_dir/spec-anchors-skip.root"
    create_spec_anchor_root "$skip_root"
    cat >"$skip_root/docs/spec/skip.md" <<'EOF'
`[目标规范]` `src/Foo.sol::skipTarget`

`[未知]` `src/Foo.sol::skipUnknown`

`[已知缺口]` `src/Foo.sol::skipGap`
EOF
    mapfile -t run < <(run_spec_anchors_json spec-anchors-skip "$skip_root")
    [ "${run[0]}" -eq 0 ]
    jq -e '
      .ok == true and .checked_anchors == 0 and .anchors == [] and .violations == []
    ' "${run[1]}" >/dev/null
}

write_fixture_spec_policy() {
    local root="$1"
    local root_docs_json="${2:-[]}"
    local allowlist_json="${3:-[]}"
    mkdir -p "$root/.harness"
    jq -n --argjson docs "$root_docs_json" --argjson allow "$allowlist_json" \
        '{orchestration_rules:{spec_anchors:{product_truth_root_docs:$docs, external_allowlist:$allow}}}' \
        >"$root/.harness/policy.json"
}

assert_spec_anchor_resolution_rules() {
    local root="$tmp_dir/spec-resolution.root"
    local -a run

    # External allowlist: allowlisted external is skipped; unknown is missing_file.
    create_spec_anchor_root "$root"
    write_fixture_spec_policy "$root" '[]' '["^AllowedExternal\\.sol$"]'
    cat >"$root/docs/spec/external.md" <<'EOF'
外部契约见 `AllowedExternal.sol::fn`。
EOF
    mapfile -t run < <(run_spec_anchors_json spec-external-allowed "$root")
    [ "${run[0]}" -eq 0 ]
    jq -e '
      .ok == true and .checked_anchors == 1 and
      .anchors == [] and .violations == [] and .baseline_used == 0
    ' "${run[1]}" >/dev/null

    cat >"$root/docs/spec/external.md" <<'EOF'
未知引用 `DoesNotExist.sol::fn`。
EOF
    mapfile -t run < <(run_spec_anchors_json spec-external-unknown "$root")
    [ "${run[0]}" -eq 1 ]
    jq -e '
      .ok == false and
      ([.violations[] | select(.reason == "missing_file" and .anchor == "DoesNotExist.sol::fn")] | length) == 1 and
      (.anchors | length) == 1 and .anchors[0].status == "missing"
    ' "${run[1]}" >/dev/null

    # Fenced code blocks and non-matchable examples are ignored.
    create_spec_anchor_root "$root"
    cat >"$root/docs/spec/external.md" <<'EOF'
```solidity
`src/Foo.sol::missingInFence`
```

示例 `File.sol::<symbol>` 与 `*.t.sol::<test>`，实际 `src/Foo.sol::bar`。
EOF
    mapfile -t run < <(run_spec_anchors_json spec-fenced-examples "$root")
    [ "${run[0]}" -eq 0 ]
    jq -e '
      .ok == true and .checked_anchors == 1 and
      (.anchors | length) == 1 and .anchors[0].anchor == "src/Foo.sol::bar" and .anchors[0].status == "current" and
      .violations == []
    ' "${run[1]}" >/dev/null

    # Import closure resolution: only the referenced file's import closure counts.
    create_spec_anchor_root "$root"
    rm -rf "$root/docs"
    mkdir -p "$root/docs/spec" "$root/lib"
    cat >"$root/lib/Ownable.sol" <<'EOF'
contract Ownable {
    function transferOwnership(address newOwner) external {}
}
EOF
    cat >"$root/src/Bar.sol" <<'EOF'
import {Ownable} from "../lib/Ownable.sol";
contract Bar is Ownable {}
EOF
    cat >"$root/test/Other.t.sol" <<'EOF'
contract OtherTest {
    function transferOwnership(address newOwner) external {}
}
EOF
    cat >"$root/docs/spec/closure.md" <<'EOF'
继承声明 `src/Bar.sol::transferOwnership`。

无闭包关系 `src/Foo.sol::transferOwnership`。
EOF
    mapfile -t run < <(run_spec_anchors_json spec-import-closure "$root")
    [ "${run[0]}" -eq 1 ]
    jq -e '
      .ok == false and
      ([.anchors[] | select(.anchor == "src/Bar.sol::transferOwnership" and .status == "current")] | length) == 1 and
      ([.anchors[] | select(.anchor == "src/Foo.sol::transferOwnership" and .status == "missing")] | length) == 1 and
      ([.violations[] | select(.anchor == "src/Foo.sol::transferOwnership" and .reason == "missing_symbol")] | length) == 1
    ' "${run[1]}" >/dev/null

    # Traversal and absolute anchors are missing_file and never read outside root.
    local traversal_root="$tmp_dir/spec-traversal.root"
    local outside_dir="$tmp_dir/spec-outside"
    local outside_abs="$outside_dir/Secret.sol"
    create_spec_anchor_root "$traversal_root"
    rm -rf "$outside_dir"
    mkdir -p "$outside_dir"
    cat >"$outside_abs" <<'EOF'
contract Secret {
    function secret() external {}
}
EOF
    cat >"$traversal_root/docs/spec/traversal.md" <<EOF
越界引用 \`src/../../spec-outside/Secret.sol::secret\` 与 \`$outside_abs::secret\`。
EOF
    mapfile -t run < <(run_spec_anchors_json spec-traversal "$traversal_root")
    [ "${run[0]}" -eq 1 ]
    jq -e '
      .ok == false and
      ([.violations[] | select(.reason == "missing_file")] | length) == 2 and
      ([.anchors[] | select(.status == "current")] | length) == 0
    ' "${run[1]}" >/dev/null

    # Per-anchor statuses: current, stale from baseline, missing.
    create_spec_anchor_root "$root"
    rm -rf "$root/docs"
    mkdir -p "$root/docs/spec"
    cat >"$root/docs/spec/mixed.md" <<'EOF'
当前 `src/Foo.sol::bar` 与缺失 `src/Foo.sol::nope`。
EOF
    mapfile -t run < <(run_spec_anchors_json spec-mixed-missing "$root")
    [ "${run[0]}" -eq 1 ]
    jq -e '
      .ok == false and
      ([.anchors[] | select(.anchor == "src/Foo.sol::bar" and .status == "current")] | length) == 1 and
      ([.anchors[] | select(.anchor == "src/Foo.sol::nope" and .status == "missing")] | length) == 1 and
      ([.violations[] | select(.anchor == "src/Foo.sol::nope" and .reason == "missing_symbol")] | length) == 1
    ' "${run[1]}" >/dev/null

    mkdir -p "$root/script/harness"
    cat >"$root/script/harness/spec-anchors-baseline.json" <<'EOF'
{
  "version": 2,
  "unresolved_anchors": [
    {
      "doc": "docs/spec/mixed.md",
      "anchor": "src/Foo.sol::nope",
      "reason": "legacy fixture"
    }
  ]
}
EOF
    mapfile -t run < <(run_spec_anchors_json spec-mixed-stale "$root")
    [ "${run[0]}" -eq 0 ]
    jq -e '
      .ok == true and .violations == [] and .baseline_used == 1 and
      ([.anchors[] | select(.anchor == "src/Foo.sol::bar" and .status == "current")] | length) == 1 and
      ([.anchors[] | select(.anchor == "src/Foo.sol::nope" and .status == "stale")] | length) == 1
    ' "${run[1]}" >/dev/null

    cat >"$root/docs/spec/mixed.md" <<'EOF'
本段没有锚点。
EOF
    mapfile -t run < <(run_spec_anchors_json spec-no-anchor "$root")
    [ "${run[0]}" -eq 0 ]
    jq -e '
      .ok == true and .checked_anchors == 0 and .anchors == [] and .violations == [] and .baseline_used == 0
    ' "${run[1]}" >/dev/null

    # Skip markers skip the whole paragraph.
    create_spec_anchor_root "$root"
    rm -f "$root/script/harness/spec-anchors-baseline.json"
    rm -rf "$root/docs"
    mkdir -p "$root/docs/spec"
    cat >"$root/docs/spec/skip.md" <<'EOF'
`[目标规范]` `src/Foo.sol::skipTarget`

`[未知]` `src/Foo.sol::skipUnknown`

`[已知缺口]` `src/Foo.sol::skipGap`
EOF
    mapfile -t run < <(run_spec_anchors_json spec-tag-skip "$root")
    [ "${run[0]}" -eq 0 ]
    jq -e '
      .ok == true and .checked_anchors == 0 and .anchors == [] and .violations == []
    ' "${run[1]}" >/dev/null
}

assert_spec_anchor_symlink_boundary() {
    local status
    local -a run

    # Escaping file symlink under docs/spec fails closed with exit 2.
    local escape_file_root="$tmp_dir/spec-symlink-escape-file.root"
    local escape_file_outside="$tmp_dir/spec-symlink-escape-file-outside"
    create_spec_anchor_root "$escape_file_root"
    rm -rf "$escape_file_outside"
    mkdir -p "$escape_file_outside"
    cat >"$escape_file_outside/outside.md" <<'EOF'
外部文档 `src/Foo.sol::missingSymbol`。
EOF
    ln -s "$escape_file_outside/outside.md" "$escape_file_root/docs/spec/escape.md"
    set +e
    bash script/harness/check-spec-anchors.sh --root "$escape_file_root" --json \
        >"$tmp_dir/spec-symlink-escape-file.stdout" 2>"$tmp_dir/spec-symlink-escape-file.stderr"
    status=$?
    set -e
    [ "$status" -eq 2 ]
    grep -Fq 'escapes repository root' "$tmp_dir/spec-symlink-escape-file.stderr"
    if grep -Fq '"ok":true' "$tmp_dir/spec-symlink-escape-file.stdout"; then
        echo "escaping file symlink must not emit ok:true JSON" >&2
        exit 1
    fi

    # Escaping directory symlink under docs/spec fails closed with exit 2.
    local escape_dir_root="$tmp_dir/spec-symlink-escape-dir.root"
    local escape_dir_outside="$tmp_dir/spec-symlink-escape-dir-outside"
    create_spec_anchor_root "$escape_dir_root"
    rm -rf "$escape_dir_outside"
    mkdir -p "$escape_dir_outside"
    cat >"$escape_dir_outside/bad.md" <<'EOF'
缺失 `src/Foo.sol::missingSymbol`。
EOF
    ln -s "$escape_dir_outside" "$escape_dir_root/docs/spec/escape-dir"
    set +e
    bash script/harness/check-spec-anchors.sh --root "$escape_dir_root" --json \
        >"$tmp_dir/spec-symlink-escape-dir.stdout" 2>"$tmp_dir/spec-symlink-escape-dir.stderr"
    status=$?
    set -e
    [ "$status" -eq 2 ]
    grep -Fq 'escapes repository root' "$tmp_dir/spec-symlink-escape-dir.stderr"

    # docs/spec itself symlinked outside the repository fails closed with exit 2.
    local self_escape_root="$tmp_dir/spec-symlink-self-escape.root"
    local self_escape_outside="$tmp_dir/spec-symlink-self-escape-outside"
    create_spec_anchor_root "$self_escape_root"
    rm -rf "$self_escape_outside"
    mkdir -p "$self_escape_outside"
    cat >"$self_escape_outside/bad.md" <<'EOF'
缺失 `src/Foo.sol::missingSymbol`。
EOF
    rm -rf "$self_escape_root/docs/spec"
    ln -s "$self_escape_outside" "$self_escape_root/docs/spec"
    set +e
    bash script/harness/check-spec-anchors.sh --root "$self_escape_root" --json \
        >"$tmp_dir/spec-symlink-self-escape.stdout" 2>"$tmp_dir/spec-symlink-self-escape.stderr"
    status=$?
    set -e
    [ "$status" -eq 2 ]
    grep -Fq 'escapes repository root' "$tmp_dir/spec-symlink-self-escape.stderr"

    # In-repository directory symlink is traversed and scanned.
    local shared_link_root="$tmp_dir/spec-symlink-internal-dir.root"
    create_spec_anchor_root "$shared_link_root"
    mkdir -p "$shared_link_root/docs/shared"
    cat >"$shared_link_root/docs/shared/bad.md" <<'EOF'
缺失 `src/Foo.sol::missingSymbol`。
EOF
    ln -s "$shared_link_root/docs/shared" "$shared_link_root/docs/spec/sharedlink"
    mapfile -t run < <(run_spec_anchors_json spec-symlink-internal-dir "$shared_link_root")
    [ "${run[0]}" -eq 1 ]
    jq -e '
      .ok == false and
      .checked_docs == 1 and
      ([.anchors[] | select(.doc == "docs/spec/sharedlink/bad.md" and .anchor == "src/Foo.sol::missingSymbol" and .status == "missing")] | length) == 1 and
      ([.violations[] | select(.doc == "docs/spec/sharedlink/bad.md" and .reason == "missing_symbol")] | length) == 1
    ' "${run[1]}" >/dev/null

    # In-repository file symlink is collected with its original path.
    local file_link_root="$tmp_dir/spec-symlink-internal-file.root"
    create_spec_anchor_root "$file_link_root"
    cat >"$file_link_root/docs/spec/good.md" <<'EOF'
当前实现见 `src/Foo.sol::bar`。
EOF
    ln -s good.md "$file_link_root/docs/spec/link.md"
    mapfile -t run < <(run_spec_anchors_json spec-symlink-internal-file "$file_link_root")
    [ "${run[0]}" -eq 0 ]
    jq -e '
      .ok == true and
      .checked_docs == 2 and
      .checked_anchors == 2 and
      ([.anchors[] | select(.doc == "docs/spec/good.md" and .status == "current")] | length) == 1 and
      ([.anchors[] | select(.doc == "docs/spec/link.md" and .status == "current")] | length) == 1 and
      .violations == []
    ' "${run[1]}" >/dev/null

    # Broken symlink fails closed with exit 2.
    local broken_link_root="$tmp_dir/spec-symlink-broken.root"
    create_spec_anchor_root "$broken_link_root"
    ln -s "$broken_link_root/docs/spec/does-not-exist.md" "$broken_link_root/docs/spec/broken.md"
    set +e
    bash script/harness/check-spec-anchors.sh --root "$broken_link_root" --json \
        >"$tmp_dir/spec-symlink-broken.stdout" 2>"$tmp_dir/spec-symlink-broken.stderr"
    status=$?
    set -e
    [ "$status" -eq 2 ]

    # Directory symlink cycle terminates without rescanning the same directory.
    local cycle_root="$tmp_dir/spec-symlink-cycle.root"
    create_spec_anchor_root "$cycle_root"
    cat >"$cycle_root/docs/spec/good.md" <<'EOF'
当前实现见 `src/Foo.sol::bar`。
EOF
    ln -s . "$cycle_root/docs/spec/self"
    mapfile -t run < <(run_spec_anchors_json spec-symlink-cycle "$cycle_root")
    [ "${run[0]}" -eq 0 ]
    jq -e '
      .ok == true and
      .checked_docs == 1 and
      .anchors == [{"doc": "docs/spec/good.md", "anchor": "src/Foo.sol::bar", "status": "current"}]
    ' "${run[1]}" >/dev/null

    # docs/spec symlinked to an in-repository directory keeps docs/spec paths.
    local self_inside_root="$tmp_dir/spec-symlink-self-inside.root"
    create_spec_anchor_root "$self_inside_root"
    rm -rf "$self_inside_root/docs/spec"
    mkdir -p "$self_inside_root/docs/real-spec"
    cat >"$self_inside_root/docs/real-spec/good.md" <<'EOF'
当前实现见 `src/Foo.sol::bar`。
EOF
    ln -s "$self_inside_root/docs/real-spec" "$self_inside_root/docs/spec"
    mapfile -t run < <(run_spec_anchors_json spec-symlink-self-inside "$self_inside_root")
    [ "${run[0]}" -eq 0 ]
    jq -e '
      .ok == true and
      .checked_docs == 1 and
      .anchors == [{"doc": "docs/spec/good.md", "anchor": "src/Foo.sol::bar", "status": "current"}]
    ' "${run[1]}" >/dev/null
}

assert_spec_anchor_baseline_rules() {
    local root="$tmp_dir/spec-baseline-rules.root"
    local custom_baseline="$tmp_dir/spec-baseline-custom.json"
    local -a run

    create_spec_anchor_root "$root"
    cat >"$root/docs/spec/grow.md" <<'EOF'
新增缺失 `src/Foo.sol::missingA`。
EOF
    mapfile -t run < <(run_spec_anchors_json spec-baseline-grow-refused "$root" --update-baseline)
    [ "${run[0]}" -eq 1 ]
    [ ! -f "$root/script/harness/spec-anchors-baseline.json" ]

    mapfile -t run < <(run_spec_anchors_json spec-baseline-grow-accepted "$root" --update-baseline --accept-new)
    [ "${run[0]}" -eq 0 ]
    jq -e '
      .ok == true and .violations == [] and .baseline_used == 1 and
      ([.anchors[] | select(.status == "stale")] | length) == 1
    ' "${run[1]}" >/dev/null
    jq -e '
      .version == 2 and
      (.unresolved_anchors | length) == 1
    ' "$root/script/harness/spec-anchors-baseline.json" >/dev/null

    # Deletions are allowed without --accept-new.
    jq '.unresolved_anchors += [{"doc":"docs/spec/old.md","anchor":"src/Foo.sol::old","reason":"legacy"}]' \
        "$root/script/harness/spec-anchors-baseline.json" >"$tmp_dir/baseline-with-old.json"
    mv "$tmp_dir/baseline-with-old.json" "$root/script/harness/spec-anchors-baseline.json"
    mapfile -t run < <(run_spec_anchors_json spec-baseline-shrink "$root" --update-baseline)
    [ "${run[0]}" -eq 0 ]
    jq -e '
      (.unresolved_anchors | length) == 1 and
      ([.unresolved_anchors[] | select(.anchor == "src/Foo.sol::old")] | length) == 0
    ' "$root/script/harness/spec-anchors-baseline.json" >/dev/null

    # Existing baseline refuses additions without --accept-new and accepts with it.
    cat >"$root/docs/spec/grow.md" <<'EOF'
新增缺失 `src/Foo.sol::missingA` 与 `src/Foo.sol::missingB`。
EOF
    mapfile -t run < <(run_spec_anchors_json spec-baseline-existing-refuse "$root" --update-baseline)
    [ "${run[0]}" -eq 1 ]
    jq -e '(.unresolved_anchors | length) == 1' "$root/script/harness/spec-anchors-baseline.json" >/dev/null
    mapfile -t run < <(run_spec_anchors_json spec-baseline-existing-accept "$root" --update-baseline --accept-new)
    [ "${run[0]}" -eq 0 ]
    jq -e '(.unresolved_anchors | length) == 2' "$root/script/harness/spec-anchors-baseline.json" >/dev/null

    # Custom --baseline path overrides default.
    rm -f "$custom_baseline"
    mapfile -t run < <(run_spec_anchors_json spec-baseline-custom "$root" --update-baseline --accept-new --baseline "$custom_baseline")
    [ "${run[0]}" -eq 0 ]
    [ -f "$custom_baseline" ]
    mapfile -t run < <(run_spec_anchors_json spec-baseline-custom-check "$root" --baseline "$custom_baseline")
    [ "${run[0]}" -eq 0 ]
    jq -e '
      .version == 2 and
      (.unresolved_anchors | length) == 2
    ' "$custom_baseline" >/dev/null

    # External-only anchors are skipped and never enter the baseline.
    local external_root="$tmp_dir/spec-baseline-external.root"
    create_spec_anchor_root "$external_root"
    write_fixture_spec_policy "$external_root" '[]' '["^AllowedExternal\\.sol$"]'
    cat >"$external_root/docs/spec/ext.md" <<'EOF'
仅外部 `AllowedExternal.sol::fn`。
EOF
    mapfile -t run < <(run_spec_anchors_json spec-baseline-external-update "$external_root" --update-baseline --accept-new)
    [ "${run[0]}" -eq 0 ]
    jq -e '.ok == true and .violations == [] and .baseline_used == 0 and .anchors == []' "${run[1]}" >/dev/null
    jq -e '
      .version == 2 and
      (.unresolved_anchors | length) == 0
    ' "$external_root/script/harness/spec-anchors-baseline.json" >/dev/null

    # Malformed baselines fail with exit 2.
    local bad_root="$tmp_dir/spec-baseline-bad.root"
    create_spec_anchor_root "$bad_root"
    local -a bad_payloads=(
        'null'
        '[]'
        '{"version":1}'
        '{"version":1,"unresolved_anchors":[]}'
        '{"version":2}'
        '{"version":2,"unresolved_anchors":"x"}'
        '{"version":2,"unresolved_anchors":["bad"]}'
        '{"version":2,"unresolved_anchors":[{"doc":"docs/spec/a.md","anchor":"src/Foo.sol::bar"}]}'
    )
    local payload
    for payload in "${bad_payloads[@]}"; do
        printf '%s\n' "$payload" >"$bad_root/script/harness/spec-anchors-baseline.json"
        mapfile -t run < <(run_spec_anchors_json spec-baseline-bad "$bad_root")
        [ "${run[0]}" -eq 2 ]
    done
}

assert_gate_spec_anchor_verification() {
    local -a run

    mapfile -t run < <(run_gate_verify_in_scratch_repo gate-spec-anchors-good '当前实现见 `src/Foo.sol::bar`.')
    [ "${run[0]}" -eq 0 ]
    jq -e '
      .final_verdict == "pass" and
      .spec_anchors_status == "pass" and
      .adr_status == "pass" and
      .code_containment_status == "pass" and
      .adr_required == false and
      .adr_changed == false and
      .required_spec_docs == [] and
      .blocking_findings == []
    ' "${run[1]}" >/dev/null

    mapfile -t run < <(run_gate_verify_in_scratch_repo gate-spec-anchors-bad '缺失 `src/Foo.sol::missing`.')
    [ "${run[0]}" -eq 1 ]
    jq -e '
      .final_verdict == "fail" and
      .spec_anchors_status == "fail" and
      .required_spec_docs == [] and
      ([.blocking_findings[] | select(.rule_id == "spec_anchor_broken" and .severity == "error")] | length) == 1
    ' "${run[1]}" >/dev/null
    grep -Fq 'src/Foo.sol::missing' "$tmp_dir/gate-spec-anchors-bad.stdout"

    mapfile -t run < <(run_gate_verify_in_scratch_repo gate-spec-anchors-nonblocking '缺失 `src/Foo.sol::missing`.' '.orchestration_rules.spec_anchors.hard_block_on_broken = false')
    [ "${run[0]}" -eq 0 ]
    jq -e '
      .final_verdict == "pass" and
      .spec_anchors_status == "fail" and
      .required_spec_docs == [] and
      ([.blocking_findings[] | select(.rule_id == "spec_anchor_broken" and .severity == "warning")] | length) == 1
    ' "${run[1]}" >/dev/null
}

run_gate_noop_verify_in_scratch_repo() {
    local name="$1"
    local doc_content="$2"
    local policy_filter="${3-}"
    local repo="$tmp_dir/$name.repo"
    local record="$tmp_dir/$name.record.json"
    local stdout="$tmp_dir/$name.stdout"
    local status

    prepare_gate_scratch_repo_base "$repo"
    if [ -n "$policy_filter" ]; then
        jq "$policy_filter" "$repo/.harness/policy.json" >"$repo/.harness/policy.json.tmp"
        mv "$repo/.harness/policy.json.tmp" "$repo/.harness/policy.json"
    fi
    printf '%s\n' "$doc_content" >"$repo/docs/spec/example.md"
    (
        cd "$repo"
        git init -q
        git config user.email test@example.invalid
        git config user.name "Harness Test"
        git add .
        git commit -q -m baseline
    )

    set +e
    (
        cd "$repo"
        RUN_RECORD_PATH="$record" bash script/harness/gate.sh --profile fast >"$stdout" 2>&1
    )
    status=$?
    set -e
    printf '%s\n%s\n' "$status" "$record"
}

assert_gate_spec_anchor_noop_and_growth() {
    local -a run

    mapfile -t run < <(run_gate_noop_verify_in_scratch_repo gate-noop-bad '缺失 `src/Foo.sol::missing`.')
    [ "${run[0]}" -eq 1 ]
    jq -e '
      .final_verdict == "fail" and .doc_round_required == false and
      .spec_anchors_status == "fail" and
      ([.blocking_findings[] | select(.rule_id == "spec_anchor_broken" and .severity == "error")] | length) == 1
    ' "${run[1]}" >/dev/null

    mapfile -t run < <(run_gate_noop_verify_in_scratch_repo gate-noop-warning '缺失 `src/Foo.sol::missing`.' '.orchestration_rules.spec_anchors.hard_block_on_broken = false')
    [ "${run[0]}" -eq 0 ]
    jq -e '
      .final_verdict == "no-op" and .doc_round_required == false and
      .spec_anchors_status == "fail" and
      ([.blocking_findings[] | select(.rule_id == "spec_anchor_broken" and .severity == "warning")] | length) == 1
    ' "${run[1]}" >/dev/null

    mapfile -t run < <(run_gate_noop_verify_in_scratch_repo gate-noop-disabled '缺失 `src/Foo.sol::missing`.' '.orchestration_rules.spec_anchors.enabled = false')
    [ "${run[0]}" -eq 0 ]
    jq -e '
      .final_verdict == "no-op" and .doc_round_required == false and
      (has("spec_anchors_status") | not) and (.blocking_findings | length) == 0
    ' "${run[1]}" >/dev/null

    # Baseline growth guard in a temporary git repository.
    local growth_repo="$tmp_dir/gate-baseline-growth.repo"
    local growth_record="$tmp_dir/gate-baseline-growth.record.json"
    local growth_status
    mkdir -p "$growth_repo/script/harness" "$growth_repo/.harness" "$growth_repo/docs/spec"
    cp script/harness/gate.sh script/harness/check-spec-anchors.sh \
        script/harness/check-adr.sh script/harness/check-code-containment.sh \
        "$growth_repo/script/harness/"
    cp -R script/harness/lib "$growth_repo/script/harness/"
    cp -R .harness/policy.json .harness/schemas "$growth_repo/.harness/"
    materialize_policy_spec_docs "$growth_repo/.harness/policy.json" "$growth_repo"
    materialize_test_mapping_tests "$growth_repo/.harness/policy.json" "$growth_repo"
    materialize_valid_adr_tree "$growth_repo"
    : >"$growth_repo/docs/spec/example.md"
    printf '{"version":2,"unresolved_anchors":[]}\n' \
        >"$growth_repo/script/harness/spec-anchors-baseline.json"
    (
        cd "$growth_repo"
        git init -q
        git config user.email test@example.invalid
        git config user.name "Harness Test"
        git add .
        git commit -q -m baseline
    )
    cat >"$growth_repo/script/harness/spec-anchors-baseline.json" <<'EOF'
{
  "version": 2,
  "unresolved_anchors": [
    {"doc": "docs/spec/example.md", "anchor": "src/Foo.sol::bar", "reason": "legacy"}
  ]
}
EOF
    set +e
    (
        cd "$growth_repo"
        RUN_RECORD_PATH="$growth_record" bash script/harness/gate.sh --profile fast --changed-files script/harness/spec-anchors-baseline.json >/dev/null 2>&1
    )
    growth_status=$?
    set -e
    [ "$growth_status" -eq 1 ]
    jq -e '
      .final_verdict == "fail" and
      ([.blocking_findings[] | select(.rule_id == "spec_baseline_growth" and .severity == "error")] | length) == 1
    ' "$growth_record" >/dev/null

    set +e
    (
        cd "$growth_repo"
        SPEC_BASELINE_GROWTH_APPROVED=1 RUN_RECORD_PATH="$growth_record" bash script/harness/gate.sh --profile fast --changed-files script/harness/spec-anchors-baseline.json >/dev/null 2>&1
    )
    growth_status=$?
    set -e
    [ "$growth_status" -eq 0 ]
    jq -e '
      .final_verdict == "pass" and
      ([.blocking_findings[] | select(.rule_id == "spec_baseline_growth")] | length) == 0
    ' "$growth_record" >/dev/null

    local bad_growth_payload
    for bad_growth_payload in \
        '{"version":1,"unresolved_anchors":[]}' \
        '{"version":2,"unresolved_anchors":"x"}'; do
        printf '%s\n' "$bad_growth_payload" >"$growth_repo/script/harness/spec-anchors-baseline.json"
        set +e
        (
            cd "$growth_repo"
            RUN_RECORD_PATH="$growth_record" bash script/harness/gate.sh --profile fast --changed-files script/harness/spec-anchors-baseline.json >/dev/null 2>&1
        )
        growth_status=$?
        set -e
        [ "$growth_status" -eq 1 ]
        jq -e '
          ([.blocking_findings[] | select(.rule_id == "spec_baseline_growth" and .severity == "error")] | length) == 1
        ' "$growth_record" >/dev/null
    done

    # First introduction / untracked baseline only records an info residual risk.
    local intro_repo="$tmp_dir/gate-baseline-intro.repo"
    local intro_record="$tmp_dir/gate-baseline-intro.record.json"
    local intro_status
    mkdir -p "$intro_repo/script/harness" "$intro_repo/.harness" "$intro_repo/docs/spec"
    cp script/harness/gate.sh script/harness/check-spec-anchors.sh \
        script/harness/check-adr.sh script/harness/check-code-containment.sh \
        "$intro_repo/script/harness/"
    cp -R script/harness/lib "$intro_repo/script/harness/"
    cp -R .harness/policy.json .harness/schemas "$intro_repo/.harness/"
    materialize_policy_spec_docs "$intro_repo/.harness/policy.json" "$intro_repo"
    materialize_test_mapping_tests "$intro_repo/.harness/policy.json" "$intro_repo"
    materialize_valid_adr_tree "$intro_repo"
    : >"$intro_repo/docs/spec/example.md"
    (
        cd "$intro_repo"
        git init -q
        git config user.email test@example.invalid
        git config user.name "Harness Test"
        git add .
        git commit -q -m baseline
    )
    cat >"$intro_repo/script/harness/spec-anchors-baseline.json" <<'EOF'
{
  "version": 2,
  "unresolved_anchors": []
}
EOF
    set +e
    (
        cd "$intro_repo"
        RUN_RECORD_PATH="$intro_record" bash script/harness/gate.sh --profile fast --changed-files script/harness/spec-anchors-baseline.json >/dev/null 2>&1
    )
    intro_status=$?
    set -e
    [ "$intro_status" -eq 0 ]
    jq -e '
      ([.blocking_findings[] | select(.rule_id == "spec_baseline_growth")] | length) == 0 and
      ([.residual_risks[] | select(.rule_id == "spec_baseline_growth" and .severity == "info")] | length) == 1
    ' "$intro_record" >/dev/null
}

run_ownership_validation_case() {
    local case_name="$1"
    local mutation_filter="$2"
    local expected_fragment="$3"
    local create_unowned="${4-0}"
    local repo="$tmp_dir/ownership-$case_name.repo"
    local stderr="$tmp_dir/ownership-$case_name.stderr"
    local policy="$repo/.harness/policy.json"
    local status

    mkdir -p "$repo/script/harness" "$repo/.harness"
    cp script/harness/gate.sh "$repo/script/harness/gate.sh"
    cp -R .harness/policy.json .harness/schemas "$repo/.harness/"
    materialize_test_mapping_tests "$policy" "$repo"
    materialize_policy_spec_docs "$policy" "$repo"
    if [ "$case_name" = "non-product-truth" ]; then
        mkdir -p "$repo/docs"
        : >"$repo/docs/other.md"
    fi
    if [ "$create_unowned" -eq 1 ]; then
        mkdir -p "$repo/src/unowned"
        printf 'contract Foo {}\n' >"$repo/src/unowned/Foo.sol"
    fi
    if [ -n "$mutation_filter" ]; then
        jq "$mutation_filter" "$policy" >"$policy.tmp"
        mv "$policy.tmp" "$policy"
    fi
    set +e
    (
        cd "$repo"
        bash script/harness/gate.sh --classify-only --planned-files docs/foo.md
    ) >/dev/null 2>"$stderr"
    status=$?
    set -e
    [ "$status" -ne 0 ]
    grep -Fq 'spec_ownership_invalid' "$stderr"
    grep -Fq "$expected_fragment" "$stderr"
}

assert_ownership_validation_cases() {
    run_ownership_validation_case invalid-regex \
        '.orchestration_rules.spec_ownership[0].match = "["' \
        'not a valid regex'
    run_ownership_validation_case missing-spec \
        '.orchestration_rules.spec_ownership[0].specs = ["docs/spec/missing-spec.md"]' \
        'docs/spec/missing-spec.md'
    run_ownership_validation_case non-product-truth \
        '.orchestration_rules.spec_ownership[0].specs = ["docs/other.md"]' \
        'not a Product Truth document'
    run_ownership_validation_case uncovered-file \
        '' \
        'src/unowned/Foo.sol' \
        1

    python3 - <<'PY'
import json
import pathlib
import re

policy = json.loads(pathlib.Path(".harness/policy.json").read_text(encoding="utf-8"))
rules = policy["orchestration_rules"]["spec_ownership"]
patterns = [re.compile(rule["match"]) for rule in rules]
root = pathlib.Path(".")
files = []
for directory in ("src", "script"):
    files.extend(str(path) for path in sorted((root / directory).rglob("*.sol")))
assert files, "expected src/script Solidity files"
unmatched = [path for path in files if not any(pattern.search(path) for pattern in patterns)]
assert not unmatched, f"unmatched Solidity files: {unmatched}"
PY
}

assert_required_spec_docs_for_files() {
    local record="$1"
    shift
    python3 - "$record" ".harness/policy.json" "$@" <<'PY'
import json
import re
import sys

record = json.loads(open(sys.argv[1], encoding="utf-8").read())
policy = json.loads(open(sys.argv[2], encoding="utf-8").read())
changed = sys.argv[3:]
rules = policy["orchestration_rules"]["spec_ownership"]
expected = []
for changed_file in changed:
    for rule in rules:
        if re.search(rule["match"], changed_file):
            for spec in rule["specs"]:
                if spec not in expected:
                    expected.append(spec)
            break
actual = record["required_spec_docs"]
if actual != expected:
    raise SystemExit(f"required_spec_docs mismatch for {changed}: expected {expected}, got {actual}")
PY
}

assert_required_spec_docs_first_match_union() {
    local hook_record
    local union_record
    local transient_record

    hook_record="$(run_classify_with_changed_args requiredhook 0 --planned-files src/swap/MemeverseUniswapHookUpgradeable.sol)"
    assert_required_spec_docs_for_files "$hook_record" src/swap/MemeverseUniswapHookUpgradeable.sol
    jq -e '
      (.required_spec_docs | index("docs/spec/swap/yt-flash-swap.md")) != null and
      (.required_spec_docs | index("docs/ARCHITECTURE.md")) != null
    ' "$hook_record" >/dev/null

    union_record="$(run_classify_with_changed_args requiredunion 0 --planned-files src/swap/MemeverseUniswapHookLens.sol src/referral/MemeverseReferralRegistryUpgradeable.sol)"
    assert_required_spec_docs_for_files "$union_record" src/swap/MemeverseUniswapHookLens.sol src/referral/MemeverseReferralRegistryUpgradeable.sol
    jq -e '(.required_spec_docs | length) == ([.required_spec_docs[]] | unique | length)' "$union_record" >/dev/null

    transient_record="$(run_classify_with_changed_args requiredtransient 0 --planned-files src/swap/libraries/MemeverseTransientState.sol)"
    assert_required_spec_docs_for_files "$transient_record" src/swap/libraries/MemeverseTransientState.sol
    jq -e '(.required_spec_docs | index("docs/spec/swap/permit2.md")) == null' "$transient_record" >/dev/null
}

run_ci_entrypoint_capture() {
    local name="$1"
    local event_name="$2"
    local fake_bin="$tmp_dir/$name.bin"
    local capture_dir="$tmp_dir/$name.capture"
    local runner_temp="$tmp_dir/$name.runner"

    mkdir -p "$fake_bin" "$capture_dir" "$runner_temp"

    cat >"$fake_bin/npm" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

capture_dir="${HARNESS_CAPTURE_DIR:?}"
printf '%s\n' "$@" >"$capture_dir/argv"
printf '%s' "${CHANGE_CLASSIFIER_DIFF_FILE:-}" >"$capture_dir/diff_path"

capture_changed_files=0
: >"$capture_dir/changed_files_args"
for arg in "$@"; do
    if [ "$capture_changed_files" -eq 1 ]; then
        if [[ "$arg" == --* ]]; then
            break
        fi
        printf '%s\n' "$arg" >>"$capture_dir/changed_files_args"
        continue
    fi
    if [ "$arg" = "--changed-files" ]; then
        capture_changed_files=1
    fi
done

if [ -n "${CHANGE_CLASSIFIER_DIFF_FILE:-}" ] && [ -f "${CHANGE_CLASSIFIER_DIFF_FILE}" ]; then
    cp "${CHANGE_CLASSIFIER_DIFF_FILE}" "$capture_dir/diff_file"
fi
EOF
    chmod +x "$fake_bin/npm"

    HARNESS_CAPTURE_DIR="$capture_dir" \
    HARNESS_EVENT_NAME="$event_name" \
    RUNNER_TEMP="$runner_temp" \
    PATH="$fake_bin:$PATH" \
    bash script/harness/ci-gate-entrypoint.sh

    printf '%s\n' "$capture_dir"
}

assert_ci_workflow_expressions() {
    python3 - <<'PY'
import yaml

with open(".github/workflows/test.yml", "r", encoding="utf-8") as fh:
    workflow = yaml.safe_load(fh)

steps = workflow["jobs"]["check"]["steps"]
run_gate_step = next(step for step in steps if step.get("name") == "Run gate:ci")
env = run_gate_step["env"]

assert env["HARNESS_EVENT_NAME"] == "${{ github.event_name }}"
assert env["RUN_RECORD_PATH"] == "${{ runner.temp }}/memeverse-gate-ci.json"
# The step may prepend operational wrapper lines (memory sampling, CPU cap);
# the gate entrypoint must remain the command that actually runs last.
run_lines = [line.strip() for line in run_gate_step["run"].splitlines() if line.strip()]
assert run_lines[-1].endswith("bash script/harness/ci-gate-entrypoint.sh")
PY
}

run_gate_full_capture() {
    local name="$1"
    local changed_files="$2"
    local diff_file="$3"
    local fake_bin="$tmp_dir/$name.bin"
    local stdout="$tmp_dir/$name.stdout"
    local record="$tmp_dir/$name.record.json"
    local status
    local -a changed_file_args=()

    mapfile -t changed_file_args <"$changed_files"

    mkdir -p "$fake_bin"

    cat >"$fake_bin/forge" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    chmod +x "$fake_bin/forge"

    cat >"$fake_bin/npm" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    chmod +x "$fake_bin/npm"

    cat >"$fake_bin/slither" <<'EOF'
#!/usr/bin/env bash
cat <<'JSON'
{
  "success": true,
  "results": {
    "detectors": [
      {
        "check": "reentrancy-eth",
        "impact": "High",
        "confidence": "High",
        "first_markdown_element": "src/verse/MemeverseLauncherUpgradeable.sol#L1-L4",
        "description": "New detector finding"
      }
    ]
  }
}
JSON
exit 0
EOF
    chmod +x "$fake_bin/slither"

    if [ -n "${4:-}" ]; then
        export HARNESS_EVENT_NAME="$4"
    fi
    set +e
    PATH="$fake_bin:$PATH" RUN_RECORD_PATH="$record" CHANGE_CLASSIFIER_DIFF_FILE="$diff_file" \
        bash script/harness/gate.sh --profile full --changed-files "${changed_file_args[@]}" >"$stdout" 2>&1
    status=$?
    set -e
    unset HARNESS_EVENT_NAME 2>/dev/null || true

    printf '%s\n%s\n%s\n' "$status" "$record" "$stdout"
}

run_gate_fast_capture() {
    local name="$1"
    local changed_files="$2"
    local diff_file="$3"
    local fake_bin="$tmp_dir/$name.bin"
    local stdout="$tmp_dir/$name.stdout"
    local record="$tmp_dir/$name.record.json"
    local capture_dir="$tmp_dir/$name.capture"
    local status
    local -a changed_file_args=()

    mapfile -t changed_file_args <"$changed_files"

    mkdir -p "$fake_bin" "$capture_dir"

    cat >"$fake_bin/forge" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

capture_dir="${HARNESS_CAPTURE_DIR:?}"
printf '%s\n' "$*" >>"$capture_dir/forge_calls"

if [ "${1-}" = "fmt" ] || [ "${1-}" = "build" ] || [ "${1-}" = "lint" ]; then
    exit 0
fi

if [ "${1-}" = "test" ] && [ "${2-}" = "--list" ] && [ "${3-}" = "--match-path" ]; then
    case "${4-}" in
        test/polend/POLSplitter.t.sol)
            cat <<'LIST'
test/polend/POLSplitter.t.sol
  POLSplitterTest
    testNarrowGetters_ReturnStoredAddresses
LIST
            ;;
        test/polend/POLend.t.sol)
            cat <<'LIST'
test/polend/POLend.t.sol
  POLendTest
    testClaimResidual_MarksCallerAndTransfersToRecipient
LIST
            ;;
        *)
            echo "unexpected list path: ${4-}" >&2
            exit 1
            ;;
    esac
    exit 0
fi

if [ "${1-}" = "test" ] && [ "${2-}" = "--list" ] && [ "${3-}" = "--match-contract" ]; then
    cat <<'LIST'
test/polend/POLSplitter.t.sol
  POLSplitterTest
    testNarrowGetters_ReturnStoredAddresses
test/polend/POLend.t.sol
  POLendTest
    testClaimResidual_MarksCallerAndTransfersToRecipient
LIST
    exit 0
fi

if [ "${1-}" = "test" ] && [ "${2-}" = "--match-contract" ]; then
    exit 0
fi

if [ "${1-}" = "test" ] && [ "${2-}" = "--match-path" ]; then
    exit 0
fi

echo "unexpected forge invocation: $*" >&2
exit 1
EOF
    chmod +x "$fake_bin/forge"

    cat >"$fake_bin/npx" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    chmod +x "$fake_bin/npx"

    set +e
    PATH="$fake_bin:$PATH" HARNESS_CAPTURE_DIR="$capture_dir" RUN_RECORD_PATH="$record" CHANGE_CLASSIFIER_DIFF_FILE="$diff_file" \
        bash script/harness/gate.sh --profile fast --changed-files "${changed_file_args[@]}" >"$stdout" 2>&1
    status=$?
    set -e

    printf '%s\n%s\n%s\n%s\n' "$status" "$record" "$stdout" "$capture_dir"
}

assert_no_removed_fields() {
    local record="$1"
    jq -e '
      (has("requires_human_confirmation") | not) and
      has("requires_spec_authorization_evidence") and
      has("required_spec_docs") and
      (has("risk_tier") | not) and
      (has("high-risk") | not) and
      (has("high_risk_paths") | not) and
      (has("high_risk_tokens") | not) and
      (has("high_risk_reasons") | not) and
      (has("review_matrix") | not) and
      (has("review_triggers") | not) and
      (has("doc_writer_roles") | not) and
      (has("selected_writer_roles") | not) and
      (has("writer_role") | not) and
      (has("selected_review_roles") | not) and
      (has("selected_review_roles_source") | not) and
      (has("pre_code_review_roles") | not) and
      (has("pre_code_review_roles_source") | not) and
      (has("post_code_review_roles") | not) and
      (has("post_code_review_roles_source") | not)
    ' "$record" >/dev/null
}

docs_changed="$(write_changed_files docs docs/foo.md)"
docs_record="$(run_classify docs "$docs_changed")"
jq -e '
  .change_class == "non-semantic" and
  .orchestration_profile == "delegated" and
  .harness_writer_roles == ["process-implementer"] and
  (has("spec_review_required") | not) and
  .code_writer_roles == [] and
  .code_review_roles == [] and
  .required_spec_docs == [] and
  .doc_round_required == false and
  .requires_spec_authorization_evidence == false
' "$docs_record" >/dev/null
assert_no_removed_fields "$docs_record"

readme_changed="$(write_changed_files readme README.md)"
readme_record="$(run_classify readme "$readme_changed")"
jq -e '
  .change_class == "non-semantic" and
  .orchestration_profile == "delegated" and
  .candidate_orchestration_profile == "direct" and
  .requires_doc_editorial_attestation == true and
  .harness_writer_roles == ["process-implementer"] and
  (has("spec_review_required") | not) and
  .code_writer_roles == [] and
  .code_review_roles == [] and
  .doc_round_required == false
' "$readme_record" >/dev/null
assert_no_removed_fields "$readme_record"

spec_changed="$(write_changed_files spec docs/superpowers/specs/foo.md)"
spec_record="$(run_classify spec "$spec_changed")"
jq -e '
  .orchestration_profile == "delegated" and
  .harness_writer_roles == ["process-implementer"] and
  (has("spec_review_required") | not) and
  .code_writer_roles == [] and
  .code_review_roles == [] and
  .requires_spec_authorization_evidence == true and
  .doc_round_required == false
' "$spec_record" >/dev/null
assert_no_removed_fields "$spec_record"

test_changed="$(write_changed_files testsol test/verse/MemeverseLauncherConfig.t.sol)"
test_diff="$(write_diff testsol test/verse/MemeverseLauncherConfig.t.sol 'uint256 oldValue = 1;' 'uint256 newValue = 2;')"
test_record="$(run_classify testsol "$test_changed" "$test_diff")"
jq -e '
  .change_class == "test-semantic" and
  .orchestration_profile == "direct-review" and
  .harness_writer_roles == [] and
  (has("spec_review_required") | not) and
  .code_writer_roles == ["solidity-implementer"] and
  .code_review_roles == ["logic-reviewer"] and
  .doc_round_required == false
' "$test_record" >/dev/null
assert_no_removed_fields "$test_record"

src_changed="$(write_changed_files srcsol src/verse/MemeverseLauncherUpgradeable.sol)"
src_diff="$(write_diff srcsol src/verse/MemeverseLauncherUpgradeable.sol 'uint256 oldAmount = amount;' 'uint256 newAmount = amount + 1;')"
src_record="$(run_classify srcsol "$src_changed" "$src_diff")"
jq -e '
  .change_class == "prod-semantic" and
  .orchestration_profile == "full-review" and
  .harness_writer_roles == ["process-implementer"] and
  .doc_round_required == true and
  (has("spec_review_required") | not) and
  .code_writer_roles == ["solidity-implementer"] and
  (.code_review_roles | sort) == ["logic-reviewer", "refinement-reviewer", "security-reviewer"]
' "$src_record" >/dev/null
assert_no_removed_fields "$src_record"

planned_src_record="$(run_classify_with_changed_args plannedsrc 0 --planned-files src/verse/MemeverseLauncherUpgradeable.sol)"
jq -e '
  .changed_files == ["src/verse/MemeverseLauncherUpgradeable.sol"] and
  .file_input_mode == "planned-files" and
  .change_class == "prod-semantic" and
  .orchestration_profile == "full-review" and
  .harness_writer_roles == ["process-implementer"] and
  .doc_round_required == true and
  .code_writer_roles == ["solidity-implementer"] and
  (.code_review_roles | sort) == ["logic-reviewer", "refinement-reviewer", "security-reviewer"] and
  (.required_spec_docs | length) > 0 and
  ([.blocking_findings[]? | select(.rule_id == "spec_ownership_missing")] | length) == 0 and
  (.residual_risks[] | select(.rule_id == "planned-solidity-classification"))
' "$planned_src_record" >/dev/null
assert_no_removed_fields "$planned_src_record"

planned_test_record="$(run_classify_with_changed_args plannedtest 0 --planned-files test/verse/MemeverseLauncherConfig.t.sol)"
jq -e '
  .changed_files == ["test/verse/MemeverseLauncherConfig.t.sol"] and
  .file_input_mode == "planned-files" and
  .change_class == "test-semantic" and
  .orchestration_profile == "direct-review" and
  .harness_writer_roles == [] and
  .code_writer_roles == ["solidity-implementer"] and
  .code_review_roles == ["logic-reviewer"] and
  (.residual_risks[] | select(.rule_id == "planned-solidity-classification")) and
  .doc_round_required == false
' "$planned_test_record" >/dev/null
assert_no_removed_fields "$planned_test_record"

planned_spec_record="$(run_classify_with_changed_args plannedspec 0 --planned-files docs/spec/foo.md)"
jq -e '
  .changed_files == ["docs/spec/foo.md"] and
  .file_input_mode == "planned-files" and
  .requires_spec_authorization_evidence == true
' "$planned_spec_record" >/dev/null
assert_no_removed_fields "$planned_spec_record"

planned_non_spec_record="$(run_classify_with_changed_args plannednonspec 0 --planned-files docs/foo.md)"
jq -e '
  .changed_files == ["docs/foo.md"] and
  .file_input_mode == "planned-files" and
  .requires_spec_authorization_evidence == false
' "$planned_non_spec_record" >/dev/null
assert_no_removed_fields "$planned_non_spec_record"

mixed_changed="$(write_changed_files mixed src/verse/MemeverseLauncherUpgradeable.sol docs/spec/verse/state-machines.md)"
mixed_record="$(run_classify mixed "$mixed_changed" "$src_diff")"
jq -e '
  .change_class == "prod-semantic" and
  .orchestration_profile == "full-review" and
  .harness_writer_roles == ["process-implementer"] and
  (has("spec_review_required") | not) and
  .code_writer_roles == ["solidity-implementer"] and
  (.code_review_roles | sort) == ["logic-reviewer", "refinement-reviewer", "security-reviewer"] and
  .doc_round_required == true and
  .requires_spec_authorization_evidence == true
' "$mixed_record" >/dev/null
assert_no_removed_fields "$mixed_record"

single_direct_record="$(run_classify_with_changed_args singledirect 0 --changed-files script/harness/test-orchestration.sh)"
jq -e '
  .changed_files == ["script/harness/test-orchestration.sh"] and
  .change_class == "non-semantic" and
  .orchestration_profile == "delegated" and
  .final_verdict == "classified" and
  .doc_round_required == false
' "$single_direct_record" >/dev/null
assert_no_removed_fields "$single_direct_record"

multi_direct_record="$(run_classify_with_changed_args multidirect 0 --changed-files script/harness/test-orchestration.sh script/harness/ci-gate-entrypoint.sh)"
jq -e '
  .changed_files == ["script/harness/test-orchestration.sh", "script/harness/ci-gate-entrypoint.sh"] and
  .change_class == "non-semantic" and
  .orchestration_profile == "delegated"
' "$multi_direct_record" >/dev/null
assert_no_removed_fields "$multi_direct_record"

subdir_repo_relative_record="$(run_classify_from_subdir subdirrepo docs 1 src/verse/MemeverseLauncherUpgradeable.sol)"
jq -e '
  .changed_files == ["src/verse/MemeverseLauncherUpgradeable.sol"] and
  .surfaces == "solidity_prod" and
  .change_class == "blocked" and
  .final_verdict == "blocked" and
  .semantic_prod_files == [] and
  .non_semantic_prod_files == [] and
  (.blocking_findings[] | select(.rule_id == "semantic-classification-requires-diff"))
' "$subdir_repo_relative_record" >/dev/null
assert_no_removed_fields "$subdir_repo_relative_record"

absolute_inside_record="$(run_classify_with_changed_args absinside 1 --changed-files "$repo_root/src/verse/MemeverseLauncherUpgradeable.sol")"
jq -e '
  .changed_files == ["src/verse/MemeverseLauncherUpgradeable.sol"] and
  .surfaces == "solidity_prod" and
  .change_class == "blocked" and
  .semantic_prod_files == [] and
  .non_semantic_prod_files == [] and
  .final_verdict == "blocked"
' "$absolute_inside_record" >/dev/null
assert_no_removed_fields "$absolute_inside_record"

mapfile -t absolute_outside_run < <(run_classify_capture absoutside --changed-files /tmp/memeverse-outside.sol)
[ "${absolute_outside_run[0]}" -eq 1 ]
grep -Fqx "[gate] ERROR: --changed-files path must be inside repo root: /tmp/memeverse-outside.sol" "${absolute_outside_run[2]}"

canonical_expected_error="[gate] ERROR: path must be a canonical repository-relative path:"
canonical_rejected_paths=(
    "docs/../src/swap/SwapFacet.sol"
    "test/../src/swap/SwapFacet.sol"
    "docs/spec/../ARCHITECTURE.md"
    "docs/./ARCHITECTURE.md"
    "docs//ARCHITECTURE.md"
    "../outside.sol"
    "docs/"
    'docs/bad\path.md'
    "docs/bad:path.md"
    ""
    $'docs/bad\npath.md'
    $'docs/bad\tpath.md'
    $'docs/bad\rpath.md'
    $'docs/bad\x01path.md'
    $'docs/bad\x7fpath.md'
    "$repo_root"
    "$repo_root/"
    "$repo_root/docs/../src/swap/SwapFacet.sol"
    "$repo_root//src/swap/SwapFacet.sol"
    "$repo_root/./src/swap/SwapFacet.sol"
)
canonical_case_index=0
for canonical_mode in --changed-files --planned-files; do
    for canonical_path in "${canonical_rejected_paths[@]}"; do
        canonical_case_index=$((canonical_case_index + 1))
        mapfile -t canonical_run < <(run_classify_capture "canonicalreject$canonical_case_index" "$canonical_mode" "$canonical_path")
        [ "${canonical_run[0]}" -ne 0 ]
        grep -Fq "$canonical_expected_error" "${canonical_run[2]}"
    done
done

canonical_verify_stdout="$tmp_dir/canonicalverify.stdout"
canonical_verify_stderr="$tmp_dir/canonicalverify.stderr"
set +e
bash script/harness/gate.sh --profile fast --changed-files 'docs/../src/swap/SwapFacet.sol' >"$canonical_verify_stdout" 2>"$canonical_verify_stderr"
canonical_verify_status=$?
set -e
[ "$canonical_verify_status" -ne 0 ]
grep -Fq "$canonical_expected_error" "$canonical_verify_stderr"

canonical_src_record="$(run_classify_with_changed_args canonicalsolidity 0 --planned-files src/swap/SwapFacet.sol)"
jq -e '
  .changed_files == ["src/swap/SwapFacet.sol"] and
  .surfaces == "solidity_prod" and
  .change_class == "prod-semantic" and
  .orchestration_profile == "full-review" and
  (.code_review_roles | sort) == ["logic-reviewer", "refinement-reviewer", "security-reviewer"] and
  (.required_spec_docs | length) > 0
' "$canonical_src_record" >/dev/null
assert_no_removed_fields "$canonical_src_record"

canonical_dot_src_record="$(run_classify_with_changed_args canonicaldotsolidity 0 --planned-files ./src/swap/SwapFacet.sol)"
jq -e '
  .changed_files == ["src/swap/SwapFacet.sol"] and
  .surfaces == "solidity_prod"
' "$canonical_dot_src_record" >/dev/null
assert_no_removed_fields "$canonical_dot_src_record"

pure_unknown_changed="$(write_changed_files pureunknown notes.txt)"
pure_unknown_record="$(run_classify pureunknown "$pure_unknown_changed" "" 1)"
jq -e '
  .change_class == "no-op" and
  .orchestration_profile == "blocked" and
  .final_verdict == "blocked" and
  (.blocking_findings[] | select(.rule_id == "unclassified-paths"))
' "$pure_unknown_record" >/dev/null
assert_no_removed_fields "$pure_unknown_record"

lens_record="$(run_classify_with_changed_args lens 0 --planned-files src/swap/MemeverseUniswapHookLens.sol)"
jq -e '
  .changed_files == ["src/swap/MemeverseUniswapHookLens.sol"] and
  .file_input_mode == "planned-files" and
  (.required_spec_docs | length) > 0 and
  (.required_spec_docs | index("docs/spec/swap/uniswap-v4.md")) != null and
  ([.blocking_findings[]? | select(.rule_id == "spec_ownership_missing")] | length) == 0
' "$lens_record" >/dev/null
assert_no_removed_fields "$lens_record"

unowned_record="$(run_classify_with_changed_args unowned 1 --planned-files src/unowned/Foo.sol)"
jq -e '
  .changed_files == ["src/unowned/Foo.sol"] and
  .final_verdict == "blocked" and
  .required_spec_docs == [] and
  ([.blocking_findings[] | select(.rule_id == "spec_ownership_missing")] | length) == 1
' "$unowned_record" >/dev/null
assert_no_removed_fields "$unowned_record"

default_record="$(run_default_classify_in_scratch_repo default README.md)"
jq -e '
  .changed_files == ["README.md"] and
  .change_class == "non-semantic" and
  .orchestration_profile == "delegated"
' "$default_record" >/dev/null
assert_no_removed_fields "$default_record"

unmapped_mapping_record="$(run_classify_with_changed_args unmappedmapping 1 --planned-files src/common/__unmapped_probe__.sol)"
jq -e '
  .changed_files == ["src/common/__unmapped_probe__.sol"] and
  .final_verdict == "blocked" and
  ([.blocking_findings[] | select(.rule_id == "test_mapping_missing" and .severity == "error")] | length) == 1 and
  ([.blocking_findings[] | select(.rule_id == "spec_ownership_missing")] | length) == 0
' "$unmapped_mapping_record" >/dev/null
assert_no_removed_fields "$unmapped_mapping_record"

deleted_mapping_changed="$(write_changed_files deletedmapping src/common/__deleted_probe__.sol)"
deleted_mapping_diff="$(write_diff deletedmapping src/common/__deleted_probe__.sol 'uint256 oldValue = 1;' 'uint256 newValue = 1;')"
deleted_mapping_record="$(run_classify deletedmapping "$deleted_mapping_changed" "$deleted_mapping_diff")"
jq -e '
  .changed_files == ["src/common/__deleted_probe__.sol"] and
  ([.blocking_findings[]? | select(.rule_id == "test_mapping_missing")] | length) == 0 and
  ([.blocking_findings[]? | select(.rule_id == "spec_ownership_missing")] | length) == 0
' "$deleted_mapping_record" >/dev/null
assert_no_removed_fields "$deleted_mapping_record"

declared_gap_record="$(run_classify_with_changed_args declaredgap 0 --planned-files script/RegisterMemeverse.s.sol)"
jq -e '
  .changed_files == ["script/RegisterMemeverse.s.sol"] and
  .final_verdict == "classified" and
  ([.blocking_findings[]? | select(.rule_id == "test_mapping_missing")] | length) == 0 and
  ([.residual_risks[]? | select(.rule_id == "untested-operational-scripts" and .severity == "medium")] | length) >= 1
' "$declared_gap_record" >/dev/null
assert_no_removed_fields "$declared_gap_record"

run_adr_json() {
    local name="$1"
    local root="$2"
    local stdout="$tmp_dir/$name.stdout"
    local stderr="$tmp_dir/$name.stderr"
    local status

    set +e
    bash script/harness/check-adr.sh --root "$root" --json >"$stdout" 2>"$stderr"
    status=$?
    set -e
    printf '%s\n%s\n' "$status" "$stdout"
}

run_containment_json() {
    local name="$1"
    local root="$2"
    local stdout="$tmp_dir/$name.stdout"
    local stderr="$tmp_dir/$name.stderr"
    local status

    set +e
    bash script/harness/check-code-containment.sh --root "$root" --json >"$stdout" 2>"$stderr"
    status=$?
    set -e
    printf '%s\n%s\n' "$status" "$stdout"
}

create_adr_valid_supersession_tree() {
    local root="$1"

    materialize_valid_adr_tree "$root"
    cat >"$root/docs/adr/0002-old-decision.md" <<'EOF'
---
id: ADR-0002
title: Old Decision
status: superseded
date: 2026-01-02
supersedes: []
superseded_by: ["ADR-0003"]
---

# ADR-0002: Old Decision

## Context

Old context.

## Decision

Old decision.

## Consequences

Old consequences.
EOF
    cat >"$root/docs/adr/0003-new-decision.md" <<'EOF'
---
id: ADR-0003
title: New Decision
status: accepted
date: 2026-01-03
supersedes: ["ADR-0002"]
superseded_by: []
---

# ADR-0003: New Decision

## Context

New context.

## Decision

New decision.

## Consequences

New consequences.
EOF
    cat >"$root/docs/adr/README.md" <<'EOF'
# Architecture Decision Records

| ID | Title | Status | Date | File |
| --- | --- | --- | --- | --- |
| ADR-0001 | Baseline | accepted | 2026-01-01 | [0001-baseline.md](0001-baseline.md) |
| ADR-0002 | Old Decision | superseded | 2026-01-02 | [0002-old-decision.md](0002-old-decision.md) |
| ADR-0003 | New Decision | accepted | 2026-01-03 | [0003-new-decision.md](0003-new-decision.md) |
EOF
}

assert_adr_checker() {
    local valid_root="$tmp_dir/adr-valid.root"
    local -a run
    local name
    local case_root

    create_adr_valid_supersession_tree "$valid_root"
    mapfile -t run < <(run_adr_json adr-valid "$valid_root")
    [ "${run[0]}" -eq 0 ]
    jq -e '
      .ok == true and
      .checked_adrs == 3 and
      .adr_ids == ["ADR-0001", "ADR-0002", "ADR-0003"] and
      .violations == []
    ' "${run[1]}" >/dev/null

    assert_adr_bad() {
        local case_name="$1"
        local root="$2"
        local current_run_status
        local -a current_run
        mapfile -t current_run < <(run_adr_json "adr-$case_name" "$root")
        current_run_status="${current_run[0]}"
        [ "$current_run_status" -eq 1 ] || {
            echo "adr case $case_name expected exit 1, got $current_run_status" >&2
            return 1
        }
        jq -e '.ok == false and (.violations | length) > 0' "${current_run[1]}" >/dev/null
    }

    case_root="$tmp_dir/adr-missing-section.root"
    cp -R "$valid_root" "$case_root"
    cat >"$case_root/docs/adr/0003-new-decision.md" <<'EOF'
---
id: ADR-0003
title: New Decision
status: accepted
date: 2026-01-03
supersedes: ["ADR-0002"]
superseded_by: []
---

# ADR-0003: New Decision

## Context

New context.

## Decision

New decision.
EOF
    assert_adr_bad missing-section "$case_root"

    case_root="$tmp_dir/adr-bad-status.root"
    cp -R "$valid_root" "$case_root"
    sed -i 's/^status: accepted$/status: approved/' "$case_root/docs/adr/0001-baseline.md"
    assert_adr_bad bad-status "$case_root"

    case_root="$tmp_dir/adr-bad-date.root"
    cp -R "$valid_root" "$case_root"
    sed -i 's/^date: 2026-01-01$/date: 2026-02-30/' "$case_root/docs/adr/0001-baseline.md"
    mapfile -t run < <(run_adr_json adr-bad-date "$case_root")
    [ "${run[0]}" -eq 0 ]

    case_root="$tmp_dir/adr-non-contiguous.root"
    cp -R "$valid_root" "$case_root"
    rm -f "$case_root/docs/adr/0002-old-decision.md"
    mapfile -t run < <(run_adr_json adr-non-contiguous "$case_root")
    [ "${run[0]}" -eq 0 ]

    case_root="$tmp_dir/adr-duplicate-number.root"
    cp -R "$valid_root" "$case_root"
    cp "$case_root/docs/adr/0001-baseline.md" "$case_root/docs/adr/0001-duplicate.md"
    assert_adr_bad duplicate-number "$case_root"

    case_root="$tmp_dir/adr-supersession-asymmetry.root"
    cp -R "$valid_root" "$case_root"
    sed -i 's/^supersedes: \["ADR-0002"\]$/supersedes: []/' "$case_root/docs/adr/0003-new-decision.md"
    mapfile -t run < <(run_adr_json adr-supersession-asymmetry "$case_root")
    [ "${run[0]}" -eq 0 ]

    case_root="$tmp_dir/adr-index-inconsistent.root"
    cp -R "$valid_root" "$case_root"
    sed -i 's/| ADR-0001 | Baseline |/| ADR-0001 | Wrong Title |/' "$case_root/docs/adr/README.md"
    mapfile -t run < <(run_adr_json adr-index-inconsistent "$case_root")
    [ "${run[0]}" -eq 0 ]

    case_root="$tmp_dir/adr-index-missing.root"
    cp -R "$valid_root" "$case_root"
    rm -f "$case_root/docs/adr/README.md"
    mapfile -t run < <(run_adr_json adr-index-missing "$case_root")
    [ "${run[0]}" -eq 0 ]

    case_root="$tmp_dir/adr-bad-filename.root"
    cp -R "$valid_root" "$case_root"
    cp "$case_root/docs/adr/0001-baseline.md" "$case_root/docs/adr/0001-BadName.md"
    assert_adr_bad bad-filename "$case_root"

    case_root="$tmp_dir/adr-bad-filename-empty-segment.root"
    cp -R "$valid_root" "$case_root"
    cp "$case_root/docs/adr/0001-baseline.md" "$case_root/docs/adr/0001--x.md"
    mapfile -t run < <(run_adr_json adr-bad-filename-empty-segment "$case_root")
    [ "${run[0]}" -eq 1 ]
    jq -e '
      .ok == false and
      ([.violations[] | select(.rule == "invalid_filename")] | length) == 1
    ' "${run[1]}" >/dev/null

    case_root="$tmp_dir/adr-bad-filename-trailing-hyphen.root"
    cp -R "$valid_root" "$case_root"
    cp "$case_root/docs/adr/0001-baseline.md" "$case_root/docs/adr/0001-a-.md"
    mapfile -t run < <(run_adr_json adr-bad-filename-trailing-hyphen "$case_root")
    [ "${run[0]}" -eq 1 ]
    jq -e '
      .ok == false and
      ([.violations[] | select(.rule == "invalid_filename")] | length) == 1
    ' "${run[1]}" >/dev/null

    unset -f assert_adr_bad

    case_root="$tmp_dir/adr-bad-config.root"
    cp -R "$valid_root" "$case_root"
    mkdir -p "$case_root/.harness"
    cat >"$case_root/.harness/policy.json" <<'EOF'
{"orchestration_rules":{"adr":"not-an-object"}}
EOF
    mapfile -t run < <(run_adr_json adr-bad-config "$case_root")
    [ "${run[0]}" -eq 2 ]

    case_root="$tmp_dir/adr-local-only-absent.root"
    mkdir -p "$case_root/.harness"
    cat >"$case_root/.harness/policy.json" <<'EOF'
{"orchestration_rules":{"adr":{"local_only":true}}}
EOF
    mapfile -t run < <(run_adr_json adr-local-only-absent "$case_root")
    [ "${run[0]}" -eq 0 ]
    jq -e '
      .ok == true and
      .checked_adrs == 0 and
      .adr_ids == [] and
      .violations == [] and
      .skipped == true
    ' "${run[1]}" >/dev/null

    case_root="$tmp_dir/adr-local-only-false-absent.root"
    mkdir -p "$case_root/.harness"
    cat >"$case_root/.harness/policy.json" <<'EOF'
{"orchestration_rules":{"adr":{"local_only":false}}}
EOF
    mapfile -t run < <(run_adr_json adr-local-only-false-absent "$case_root")
    [ "${run[0]}" -eq 2 ]

    case_root="$tmp_dir/adr-code-reference.root"
    cp -R "$valid_root" "$case_root"
    cat >"$case_root/docs/adr/0001-baseline.md" <<'EOF'
---
id: ADR-0001
title: Baseline
status: accepted
date: 2026-01-01
supersedes: []
superseded_by: []
---

# ADR-0001: Baseline

## Context

See `src/Foo.sol::bar`, `script/harness/gate.sh`, `Foo.sol`, `forge-batch.py`, `checker-common.js`, `deploy.sh`, and `example.ts`.

Documentation references such as docs/VERIFICATION.md remain allowed.

## Decision

Baseline decision.

## Consequences

Baseline consequences.
EOF
    mapfile -t run < <(run_adr_json adr-code-reference "$case_root")
    [ "${run[0]}" -eq 0 ]
    jq -e '.ok == true and .violations == []' "${run[1]}" >/dev/null
}

create_containment_root() {
    local root="$1"

    mkdir -p "$root/.harness" "$root/src" "$root/script"
    cat >"$root/.harness/policy.json" <<'EOF'
{
  "orchestration_rules": {
    "code_containment": {
      "enabled": true,
      "script": "script/harness/check-code-containment.sh",
      "hard_block_on_broken": true,
      "path_patterns": ["^(src|script)/.*\\.sol$"],
      "forbidden_patterns": ["\\bdocs/", "\\bADR-[0-9]{4}\\b", "\\bADR\\b"]
    }
  }
}
EOF
}

assert_code_containment_checker() {
    local root="$tmp_dir/containment.root"
    local -a run

    create_containment_root "$root"
    cat >"$root/src/Bad.sol" <<'EOF'
contract Bad {
    // see docs/spec/example.md
    // see ADR-0001
    // ADR note
}
EOF
    mapfile -t run < <(run_containment_json containment-bad "$root")
    [ "${run[0]}" -eq 1 ]
    jq -e '
      .ok == false and
      .checked_files == 1 and
      ([.violations[] | select(.file == "src/Bad.sol" and .line == 2 and (.pattern | contains("docs")))] | length) == 1 and
      ([.violations[] | select(.file == "src/Bad.sol" and .line == 3 and (.pattern | contains("ADR")))] | length) >= 1 and
      ([.violations[] | select(.file == "src/Bad.sol" and .line == 4 and .pattern == "\\bADR\\b")] | length) == 1
    ' "${run[1]}" >/dev/null

    rm -f "$root/src/Bad.sol"
    cat >"$root/src/Good.sol" <<'EOF'
contract Good {
    // self-contained behavior note
}
EOF
    mkdir -p "$root/docs"
    printf 'docs/ and ADR-0001 are allowed in documentation\n' >"$root/docs/note.md"
    mapfile -t run < <(run_containment_json containment-good "$root")
    [ "${run[0]}" -eq 0 ]
    jq -e '.ok == true and .checked_files == 1 and .violations == []' "${run[1]}" >/dev/null

    cat >"$root/.harness/policy.json" <<'EOF'
{"orchestration_rules":{}}
EOF
    mapfile -t run < <(run_containment_json containment-bad-config-missing "$root")
    [ "${run[0]}" -eq 2 ]

    cat >"$root/.harness/policy.json" <<'EOF'
{
  "orchestration_rules": {
    "code_containment": {
      "enabled": true,
      "script": "script/harness/check-code-containment.sh",
      "hard_block_on_broken": true,
      "path_patterns": ["^(src|script)/.*\\.sol$"],
      "forbidden_patterns": ["["]
    }
  }
}
EOF
    mapfile -t run < <(run_containment_json containment-bad-config-regex "$root")
    [ "${run[0]}" -eq 2 ]
}

assert_checker_shared_bootstrap() {
    local adr_root="$tmp_dir/checker-bootstrap-adr.root"
    local containment_root="$tmp_dir/checker-bootstrap-containment.root"
    local spec_root="$tmp_dir/checker-bootstrap-spec.root"
    local missing_policy_root="$tmp_dir/checker-bootstrap-nopolicy.root"
    local missing_root="$tmp_dir/checker-bootstrap-missing.root"
    local stdout
    local stderr
    local status
    local checker
    local checker_name
    local -a checkers

    create_adr_valid_supersession_tree "$adr_root"
    create_containment_root "$containment_root"
    printf 'contract Good {\n    // self-contained behavior note\n}\n' >"$containment_root/src/Good.sol"
    create_spec_anchor_root "$spec_root"
    cat >"$spec_root/docs/spec/good.md" <<'EOF'
当前实现见 `src/Foo.sol::bar`。
EOF
    mkdir -p "$missing_policy_root"

    # 1) Each checker works when invoked from outside the repository root
    # using an absolute script path, proving shared-module resolution is
    # anchored to the script directory rather than the working directory.
    stdout="$tmp_dir/checker-bootstrap-adr-elsewhere.stdout"
    stderr="$tmp_dir/checker-bootstrap-adr-elsewhere.stderr"
    set +e
    (
        cd "$tmp_dir"
        bash "$repo_root/script/harness/check-adr.sh" --root "$adr_root" --json >"$stdout" 2>"$stderr"
    )
    status=$?
    set -e
    [ "$status" -eq 0 ]
    jq -e '.ok == true' "$stdout" >/dev/null

    stdout="$tmp_dir/checker-bootstrap-containment-elsewhere.stdout"
    stderr="$tmp_dir/checker-bootstrap-containment-elsewhere.stderr"
    set +e
    (
        cd "$tmp_dir"
        bash "$repo_root/script/harness/check-code-containment.sh" --root "$containment_root" --json >"$stdout" 2>"$stderr"
    )
    status=$?
    set -e
    [ "$status" -eq 0 ]
    jq -e '.ok == true' "$stdout" >/dev/null

    stdout="$tmp_dir/checker-bootstrap-spec-elsewhere.stdout"
    stderr="$tmp_dir/checker-bootstrap-spec-elsewhere.stderr"
    set +e
    (
        cd "$tmp_dir"
        bash "$repo_root/script/harness/check-spec-anchors.sh" --root "$spec_root" --json >"$stdout" 2>"$stderr"
    )
    status=$?
    set -e
    [ "$status" -eq 0 ]
    jq -e '.ok == true' "$stdout" >/dev/null

    # 2) Missing policy file fails closed for containment and spec anchors;
    # ADR keeps its tolerant no-policy behavior covered above.
    stdout="$tmp_dir/checker-bootstrap-containment-nopolicy.stdout"
    stderr="$tmp_dir/checker-bootstrap-containment-nopolicy.stderr"
    set +e
    bash "$repo_root/script/harness/check-code-containment.sh" --root "$missing_policy_root" --json >"$stdout" 2>"$stderr"
    status=$?
    set -e
    [ "$status" -eq 2 ]
    grep -Fq 'policy file does not exist' "$stderr"

    stdout="$tmp_dir/checker-bootstrap-spec-nopolicy.stdout"
    stderr="$tmp_dir/checker-bootstrap-spec-nopolicy.stderr"
    set +e
    bash "$repo_root/script/harness/check-spec-anchors.sh" --root "$missing_policy_root" --json >"$stdout" 2>"$stderr"
    status=$?
    set -e
    [ "$status" -eq 2 ]
    grep -Fq 'policy file does not exist' "$stderr"

    # 3) Missing --root directory exits 2 with the root diagnostic.
    checkers=(
        "$repo_root/script/harness/check-adr.sh"
        "$repo_root/script/harness/check-code-containment.sh"
        "$repo_root/script/harness/check-spec-anchors.sh"
    )
    for checker in "${checkers[@]}"; do
        checker_name="$(basename "$checker")"
        stdout="$tmp_dir/checker-bootstrap-$checker_name-missing-root.stdout"
        stderr="$tmp_dir/checker-bootstrap-$checker_name-missing-root.stderr"
        set +e
        bash "$checker" --root "$missing_root" --json >"$stdout" 2>"$stderr"
        status=$?
        set -e
        [ "$status" -eq 2 ]
        grep -Fq 'root directory does not exist' "$stderr"
    done
}

setup_broken_adr_fixture() {
    local repo="$1"

    cat >"$repo/docs/adr/0001-baseline.md" <<'EOF'
---
id: ADR-0001
title: Baseline
status: accepted
date: 2026-01-01
supersedes: []
superseded_by: []
---

# ADR-0001: Baseline

## Context

Baseline context.

## Decision

Baseline decision.
EOF
}

setup_broken_containment_fixture() {
    local repo="$1"

    cat >"$repo/src/Foo.sol" <<'EOF'
contract Foo {
    function bar() external {}
    // see docs/spec/example.md
}
EOF
}

run_gate_noop_verify_custom() {
    local name="$1"
    local setup_hook="$2"
    local policy_filter="${3-}"
    local repo="$tmp_dir/$name.repo"
    local record="$tmp_dir/$name.record.json"
    local stdout="$tmp_dir/$name.stdout"
    local status

    prepare_gate_scratch_repo_base "$repo"
    printf 'plain doc\n' >"$repo/docs/spec/example.md"
    if [ -n "$policy_filter" ]; then
        jq "$policy_filter" "$repo/.harness/policy.json" >"$repo/.harness/policy.json.tmp"
        mv "$repo/.harness/policy.json.tmp" "$repo/.harness/policy.json"
    fi
    "$setup_hook" "$repo"
    (
        cd "$repo"
        git init -q
        git config user.email test@example.invalid
        git config user.name "Harness Test"
        git add .
        git commit -q -m baseline
    )
    set +e
    (
        cd "$repo"
        RUN_RECORD_PATH="$record" bash script/harness/gate.sh --profile fast >"$stdout" 2>&1
    )
    status=$?
    set -e
    printf '%s\n%s\n' "$status" "$record"
}

assert_gate_adr_and_containment() {
    local adr_missing_record
    local adr_present_record
    local adr_malformed_record
    local -a run

    mapfile -t run < <(run_gate_adr_scratch_case adrmissing classify present true --planned-files .harness/policy.json)
    [ "${run[0]}" -eq 0 ]
    adr_missing_record="${run[1]}"
    jq -e '
      .adr_required == true and .adr_changed == false and
      .final_verdict == "classified" and .orchestration_profile == "delegated" and
      ([.blocking_findings[] | select(.rule_id == "adr_required_missing" and .severity == "warning")] | length) == 1
    ' "$adr_missing_record" >/dev/null
    assert_no_removed_fields "$adr_missing_record"

    mapfile -t run < <(run_gate_adr_scratch_case adropresent classify present true --planned-files .harness/policy.json docs/adr/0004-example-change.md)
    [ "${run[0]}" -eq 0 ]
    adr_present_record="${run[1]}"
    jq -e '
      .adr_required == true and .adr_changed == true and
      .final_verdict == "classified" and .orchestration_profile == "delegated" and
      ([.blocking_findings[]? | select(.rule_id == "adr_required_missing")] | length) == 0
    ' "$adr_present_record" >/dev/null
    assert_no_removed_fields "$adr_present_record"

    mapfile -t run < <(run_gate_adr_scratch_case adrmalformedemptysegment classify present true --planned-files .harness/policy.json docs/adr/0001--x.md)
    [ "${run[0]}" -eq 0 ]
    adr_malformed_record="${run[1]}"
    jq -e '
      .adr_required == true and .adr_changed == false and
      .final_verdict == "classified" and .orchestration_profile == "delegated" and
      ([.blocking_findings[] | select(.rule_id == "adr_required_missing" and .severity == "warning")] | length) == 1
    ' "$adr_malformed_record" >/dev/null
    assert_no_removed_fields "$adr_malformed_record"

    mapfile -t run < <(run_gate_adr_scratch_case adrmalformedtrailinghyphen classify present true --planned-files .harness/policy.json docs/adr/0001-a-.md)
    [ "${run[0]}" -eq 0 ]
    adr_malformed_record="${run[1]}"
    jq -e '
      .adr_required == true and .adr_changed == false and
      .final_verdict == "classified" and .orchestration_profile == "delegated" and
      ([.blocking_findings[] | select(.rule_id == "adr_required_missing" and .severity == "warning")] | length) == 1
    ' "$adr_malformed_record" >/dev/null
    assert_no_removed_fields "$adr_malformed_record"

    mapfile -t run < <(run_gate_adr_scratch_case adrlocalabsentclassify classify absent true --planned-files .harness/policy.json)
    [ "${run[0]}" -eq 0 ]
    jq -e '
      .adr_required == true and .adr_changed == false and
      .final_verdict == "classified" and .orchestration_profile == "delegated" and
      ([.blocking_findings[]? | select(.rule_id == "adr_required_missing")] | length) == 0
    ' "${run[1]}" >/dev/null
    assert_no_removed_fields "${run[1]}"

    mapfile -t run < <(run_gate_adr_scratch_case adrlocalabsentverify verify absent true --changed-files .harness/policy.json)
    [ "${run[0]}" -eq 0 ]
    jq -e '
      .final_verdict == "pass" and
      .adr_required == true and .adr_changed == false and
      .adr_status == "skipped" and
      ([.blocking_findings[]? | select(.rule_id == "adr_required_missing" or .rule_id == "adr_broken")] | length) == 0
    ' "${run[1]}" >/dev/null

    mapfile -t run < <(run_gate_adr_scratch_case adrlocalabsentnoop verify absent true)
    [ "${run[0]}" -eq 0 ]
    jq -e '
      .final_verdict == "no-op" and
      .adr_required == false and .adr_changed == false and
      .adr_status == "skipped" and
      .blocking_findings == []
    ' "${run[1]}" >/dev/null

    mapfile -t run < <(run_gate_adr_scratch_case adrlocalpresentverify verify present true --changed-files .harness/policy.json docs/adr/0001-baseline.md)
    [ "${run[0]}" -eq 0 ]
    jq -e '
      .final_verdict == "pass" and
      .adr_required == true and .adr_changed == true and
      .adr_status == "pass" and
      ([.blocking_findings[]? | select(.rule_id == "adr_required_missing")] | length) == 0
    ' "${run[1]}" >/dev/null

    mapfile -t run < <(run_gate_adr_scratch_case adrlocalpresentverify-missing verify present true --changed-files .harness/policy.json)
    [ "${run[0]}" -eq 0 ]
    jq -e '
      .final_verdict == "pass" and
      .adr_required == true and .adr_changed == false and
      ([.blocking_findings[] | select(.rule_id == "adr_required_missing" and .severity == "warning")] | length) == 1
    ' "${run[1]}" >/dev/null

    mapfile -t run < <(run_gate_adr_scratch_case adrlocalfalseabsent classify absent false --planned-files .harness/policy.json)
    [ "${run[0]}" -eq 0 ]
    jq -e '
      .final_verdict == "classified" and
      .adr_required == true and .adr_changed == false and
      ([.blocking_findings[] | select(.rule_id == "adr_required_missing" and .severity == "warning")] | length) == 1
    ' "${run[1]}" >/dev/null

    mapfile -t run < <(run_gate_adr_scratch_case adrlocalfalseabsentverify verify absent false)
    [ "${run[0]}" -eq 1 ]
    jq -e '
      .final_verdict == "fail" and
      .adr_status == "fail" and
      ([.blocking_findings[] | select(.rule_id == "adr_broken" and .severity == "error")] | length) == 1
    ' "${run[1]}" >/dev/null

    mapfile -t run < <(run_gate_noop_verify_custom gate-noop-adr-broken setup_broken_adr_fixture)
    [ "${run[0]}" -eq 1 ]
    jq -e '
      .final_verdict == "fail" and
      .adr_status == "fail" and
      .spec_anchors_status == "pass" and
      .code_containment_status == "pass" and
      ([.blocking_findings[] | select(.rule_id == "adr_broken" and .severity == "error")] | length) == 1
    ' "${run[1]}" >/dev/null
    grep -Fq 'docs/adr/0001-baseline.md' "$tmp_dir/gate-noop-adr-broken.stdout"

    mapfile -t run < <(run_gate_noop_verify_custom gate-noop-adr-warning setup_broken_adr_fixture '.orchestration_rules.adr.hard_block_on_broken = false')
    [ "${run[0]}" -eq 0 ]
    jq -e '
      .final_verdict == "no-op" and
      .adr_status == "fail" and
      ([.blocking_findings[] | select(.rule_id == "adr_broken" and .severity == "warning")] | length) == 1
    ' "${run[1]}" >/dev/null

    mapfile -t run < <(run_gate_noop_verify_custom gate-noop-containment-broken setup_broken_containment_fixture)
    [ "${run[0]}" -eq 1 ]
    jq -e '
      .final_verdict == "fail" and
      .code_containment_status == "fail" and
      .adr_status == "pass" and
      .spec_anchors_status == "pass" and
      ([.blocking_findings[] | select(.rule_id == "code_containment_broken" and .severity == "error")] | length) == 1
    ' "${run[1]}" >/dev/null
    grep -Fq '"file":"src/Foo.sol"' "$tmp_dir/gate-noop-containment-broken.stdout"
    grep -Fq '"line":3' "$tmp_dir/gate-noop-containment-broken.stdout"

    mapfile -t run < <(run_gate_noop_verify_custom gate-noop-containment-warning setup_broken_containment_fixture '.orchestration_rules.code_containment.hard_block_on_broken = false')
    [ "${run[0]}" -eq 0 ]
    jq -e '
      .final_verdict == "no-op" and
      .code_containment_status == "fail" and
      ([.blocking_findings[] | select(.rule_id == "code_containment_broken" and .severity == "warning")] | length) == 1
    ' "${run[1]}" >/dev/null
}

assert_invalid_test_mapping_references_are_rejected
assert_test_mapping_completeness_rejects_orphan
assert_delegated_review_rules_are_rejected_and_removed
assert_block_rule_removed_variants_are_rejected
assert_shared_facet_paths_map_to_consumers
assert_shared_script_paths_map_to_consumers
assert_test_mapping_paths_exist
assert_production_sources_are_classified

assert_spec_anchor_checker
assert_spec_anchor_resolution_rules
assert_spec_anchor_symlink_boundary
assert_spec_anchor_baseline_rules
assert_gate_spec_anchor_verification
assert_gate_spec_anchor_noop_and_growth
assert_adr_checker
assert_code_containment_checker
assert_checker_shared_bootstrap
assert_gate_adr_and_containment
assert_ownership_validation_cases
assert_required_spec_docs_first_match_union

assert_ci_workflow_expressions

zero_base_capture="$(run_ci_entrypoint_capture zero-base workflow_dispatch)"
grep -qx -- "run" "$zero_base_capture/argv"
grep -qx -- "gate:ci" "$zero_base_capture/argv"
grep -qx -- "--" "$zero_base_capture/argv"
grep -qx -- "--all" "$zero_base_capture/argv"
if grep -qx -- "--changed-files" "$zero_base_capture/argv"; then
    echo "zero-base CI path should not pass --changed-files" >&2
    exit 1
fi
[ ! -s "$zero_base_capture/diff_path" ]
[ ! -s "$zero_base_capture/changed_files_args" ]

diff_capture="$(run_ci_entrypoint_capture diff-based push)"
grep -qx -- "run" "$diff_capture/argv"
grep -qx -- "gate:ci" "$diff_capture/argv"
grep -qx -- "--" "$diff_capture/argv"
grep -qx -- "--all" "$diff_capture/argv"
if grep -qx -- "--changed-files" "$diff_capture/argv"; then
    echo "CI entrypoint must not pass --changed-files (it always runs --all)" >&2
    exit 1
fi
[ ! -s "$diff_capture/diff_path" ]

slither_changed="$(write_changed_files slither src/verse/MemeverseLauncherUpgradeable.sol)"
slither_diff="$(write_diff slither src/verse/MemeverseLauncherUpgradeable.sol 'uint256 oldAmount = amount;' 'uint256 newAmount = amount + 1;')"
mapfile -t slither_run < <(run_gate_full_capture slither "$slither_changed" "$slither_diff")
slither_status="${slither_run[0]}"
slither_record="${slither_run[1]}"
slither_stdout="${slither_run[2]}"
[ "$slither_status" -ne 0 ]
jq -e '
  .final_verdict == "fail" and
  .command_results.slither_when_required.status == "failed" and
  (.blocking_findings[] | select(.rule_id == "slither_when_required"))
' "$slither_record" >/dev/null
grep -Fq "new slither finding" "$slither_stdout"

if grep -Fq "review roles are the union" docs/TRACEABILITY.md; then
    echo "TRACEABILITY still contains old review union wording" >&2
    exit 1
fi
if grep -Fq "writer may be \`mixed\`" docs/TRACEABILITY.md; then
    echo "TRACEABILITY still contains old mixed writer wording" >&2
    exit 1
fi
grep -Fq 'The gate reports phase fields for `harness_writer_roles`, `code_writer_roles`, and `code_review_roles`.' docs/TRACEABILITY.md

# Guard the polend sentinel files: gate.sh only adds a changed test file to
# targeted_test_files if it exists ([ -f ]), so a rename/deletion would empty
# the set and surface as a confusing "missing forge call" instead of a clear
# "sentinel file missing" error.
for _sentinel in test/polend/POLSplitter.t.sol test/polend/POLend.t.sol; do
    [ -f "$_sentinel" ] || { echo "contract_fast sentinel file missing: $_sentinel" >&2; exit 1; }
done

contract_changed="$(write_changed_files contract-fast test/polend/POLSplitter.t.sol test/polend/POLend.t.sol)"
contract_diff="$(write_multi_diff contract-fast \
  test/polend/POLSplitter.t.sol 'function oldSplitter() external {}' 'function newSplitter() external {}' \
  test/polend/POLend.t.sol 'function oldPOLend() external {}' 'function newPOLend() external {}')"
mapfile -t contract_fast_run < <(run_gate_fast_capture contract-fast "$contract_changed" "$contract_diff")
contract_fast_status="${contract_fast_run[0]}"
contract_fast_record="${contract_fast_run[1]}"
contract_fast_stdout="${contract_fast_run[2]}"
contract_fast_capture="${contract_fast_run[3]}"
[ "$contract_fast_status" -eq 0 ]
jq -e '
  .final_verdict == "pass" and
  .command_results.targeted_tests.status == "passed" and
  (.commands_run.targeted_tests.command | contains("--match-contract"))
' "$contract_fast_record" >/dev/null
grep -Fqx "test --list --match-path test/polend/POLSplitter.t.sol" "$contract_fast_capture/forge_calls"
grep -Fqx "test --list --match-path test/polend/POLend.t.sol" "$contract_fast_capture/forge_calls"
grep -Fqx "lint --json" "$contract_fast_capture/forge_calls"
grep -Eq '^test --match-contract ' "$contract_fast_capture/forge_calls"
if grep -Eq '^test --match-path ' "$contract_fast_capture/forge_calls"; then
    echo "fast targeted tests should execute through --match-contract when validation succeeds" >&2
    exit 1
fi

assert_repo_hygiene_checker() {
    local hygiene_tmp
    hygiene_tmp="$(mktemp -d "$tmp_dir/repo-hygiene.XXXXXX")"
    local real_out="$hygiene_tmp/real.json"
    local status

    # 1. Real repository passes.
    set +e
    bash "$repo_root/script/harness/check-repo-hygiene.sh" --root "$repo_root" --json >"$real_out"
    status=$?
    set -e
    [ "$status" -eq 0 ]
    jq -e '.ok == true and .violations == []' "$real_out" >/dev/null

    # 2. Clean synthetic fixture repo passes (including allowed test/mocks abstract upgradeable harness).
    local clean_root="$hygiene_tmp/clean"
    mkdir -p "$clean_root/src" "$clean_root/test/mocks" "$clean_root/docs/spec" "$clean_root/.harness/runtime"
    cat >"$clean_root/README.md" <<'EOF'
# Fixture Repo
EOF
    cat >"$clean_root/src/Foo.sol" <<'EOF'
contract Foo {
    function bar() external pure returns (uint256) {
        return 1;
    }
}
EOF
    cat >"$clean_root/src/AbstractUpgradeableBase.sol" <<'EOF'
abstract contract AbstractUpgradeableBase is Initializable {
    uint256 internal value;
}
EOF
    cat >"$clean_root/src/ConcreteUpgradeable.sol" <<'EOF'
contract ConcreteUpgradeable is Initializable {
    uint256 internal value;
}
EOF
    cat >"$clean_root/src/LayoutConcrete.sol" <<'EOF'
contract LayoutConcrete layout at erc7201("fixture.storage.LayoutConcrete") is Initializable {
    uint256 internal value;
}
EOF
    cat >"$clean_root/test/mocks/AbstractHarness.sol" <<'EOF'
contract AbstractHarness is AbstractUpgradeableBase {
    function exposed() external view returns (uint256) {
        return value;
    }
}
EOF
    cat >"$clean_root/test/Foo.t.sol" <<'EOF'
contract FooTest {
    function testBar() external pure {}
}
EOF
    cat >"$clean_root/docs/spec/foo.md" <<'EOF'
See `src/Foo.sol::bar` for behavior.
EOF
    cat >"$clean_root/.harness/runtime/registered.md" <<'EOF'
# Registered Runtime Doc
EOF
    cat >"$clean_root/docs/TRACEABILITY.md" <<'EOF'
- Registered runtime doc: .harness/runtime/registered.md
EOF

    local clean_out="$hygiene_tmp/clean.json"
    set +e
    bash "$repo_root/script/harness/check-repo-hygiene.sh" --root "$clean_root" --json >"$clean_out"
    status=$?
    set -e
    [ "$status" -eq 0 ]
    jq -e '.ok == true and .violations == []' "$clean_out" >/dev/null

    # 3a. CJK comment in src/Foo.sol -> sol_english_only
    local case_cjk="$hygiene_tmp/case-cjk"
    cp -R "$clean_root" "$case_cjk"
    printf '// 中文注释\n' >>"$case_cjk/src/Foo.sol"
    set +e
    bash "$repo_root/script/harness/check-repo-hygiene.sh" --root "$case_cjk" --json >"$hygiene_tmp/case-cjk.json"
    status=$?
    set -e
    [ "$status" -eq 1 ]
    jq -e '.ok == false and ([.violations[] | select(.rule == "sol_english_only" and .file == "src/Foo.sol")] | length) == 1' \
        "$hygiene_tmp/case-cjk.json" >/dev/null

    # 3b. Finding ID F-007 in test/Foo.t.sol -> sol_no_audit_refs
    local case_audit="$hygiene_tmp/case-audit"
    cp -R "$clean_root" "$case_audit"
    printf '// regression for F-007\n' >>"$case_audit/test/Foo.t.sol"
    set +e
    bash "$repo_root/script/harness/check-repo-hygiene.sh" --root "$case_audit" --json >"$hygiene_tmp/case-audit.json"
    status=$?
    set -e
    [ "$status" -eq 1 ]
    jq -e '.ok == false and ([.violations[] | select(.rule == "sol_no_audit_refs" and .file == "test/Foo.t.sol")] | length) == 1' \
        "$hygiene_tmp/case-audit.json" >/dev/null

    # 3c. docs/superpowers/plan.md reference in docs/spec/foo.md -> doc_no_superpowers_ref
    local case_sp="$hygiene_tmp/case-superpowers"
    cp -R "$clean_root" "$case_sp"
    printf 'Draft in docs/superpowers/plan.md\n' >>"$case_sp/docs/spec/foo.md"
    set +e
    bash "$repo_root/script/harness/check-repo-hygiene.sh" --root "$case_sp" --json >"$hygiene_tmp/case-sp.json"
    status=$?
    set -e
    [ "$status" -eq 1 ]
    jq -e '.ok == false and ([.violations[] | select(.rule == "doc_no_superpowers_ref" and .file == "docs/spec/foo.md")] | length) == 1' \
        "$hygiene_tmp/case-sp.json" >/dev/null

    # 3d. Foo.sol:42 line-number citation in docs/spec/foo.md -> doc_no_sol_line_numbers
    local case_linenum="$hygiene_tmp/case-linenum"
    cp -R "$clean_root" "$case_linenum"
    printf 'See Foo.sol:42 for details.\n' >>"$case_linenum/docs/spec/foo.md"
    set +e
    bash "$repo_root/script/harness/check-repo-hygiene.sh" --root "$case_linenum" --json >"$hygiene_tmp/case-linenum.json"
    status=$?
    set -e
    [ "$status" -eq 1 ]
    jq -e '.ok == false and ([.violations[] | select(.rule == "doc_no_sol_line_numbers" and .file == "docs/spec/foo.md")] | length) == 1' \
        "$hygiene_tmp/case-linenum.json" >/dev/null

    # 3e. Test contracts inheriting concrete upgradeable src contracts (direct & ERC-7201 layout at) -> test_no_upgradeable_src_inheritance
    local case_concrete="$hygiene_tmp/case-concrete"
    cp -R "$clean_root" "$case_concrete"
    cat >"$case_concrete/test/BadDirectConcrete.t.sol" <<'EOF'
contract BadDirectConcreteTest is ConcreteUpgradeable {}
EOF
    cat >"$case_concrete/test/BadLayoutConcrete.t.sol" <<'EOF'
contract BadLayoutConcreteTest is LayoutConcrete {}
EOF
    set +e
    bash "$repo_root/script/harness/check-repo-hygiene.sh" --root "$case_concrete" --json >"$hygiene_tmp/case-concrete.json"
    status=$?
    set -e
    [ "$status" -eq 1 ]
    jq -e '
      .ok == false and
      ([.violations[] | select(.rule == "test_no_upgradeable_src_inheritance" and .file == "test/BadDirectConcrete.t.sol")] | length) == 1 and
      ([.violations[] | select(.rule == "test_no_upgradeable_src_inheritance" and .file == "test/BadLayoutConcrete.t.sol")] | length) == 1
    ' "$hygiene_tmp/case-concrete.json" >/dev/null

    # 3f. Test contract outside test/mocks/ inheriting abstract upgradeable src contract -> test_no_upgradeable_src_inheritance
    local case_abstract="$hygiene_tmp/case-abstract"
    cp -R "$clean_root" "$case_abstract"
    cat >"$case_abstract/test/BadAbstract.t.sol" <<'EOF'
contract BadAbstractTest is AbstractUpgradeableBase {}
EOF
    set +e
    bash "$repo_root/script/harness/check-repo-hygiene.sh" --root "$case_abstract" --json >"$hygiene_tmp/case-abstract.json"
    status=$?
    set -e
    [ "$status" -eq 1 ]
    jq -e '.ok == false and ([.violations[] | select(.rule == "test_no_upgradeable_src_inheritance" and .file == "test/BadAbstract.t.sol")] | length) == 1' \
        "$hygiene_tmp/case-abstract.json" >/dev/null

    # 3g. Unregistered .harness/runtime/unregistered.md missing from docs/TRACEABILITY.md -> runtime_doc_registered
    local case_runtime="$hygiene_tmp/case-runtime"
    cp -R "$clean_root" "$case_runtime"
    cat >"$case_runtime/.harness/runtime/unregistered.md" <<'EOF'
# Unregistered Runtime Doc
EOF
    set +e
    bash "$repo_root/script/harness/check-repo-hygiene.sh" --root "$case_runtime" --json >"$hygiene_tmp/case-runtime.json"
    status=$?
    set -e
    [ "$status" -eq 1 ]
    jq -e '.ok == false and ([.violations[] | select(.rule == "runtime_doc_registered" and .file == ".harness/runtime/unregistered.md")] | length) == 1' \
        "$hygiene_tmp/case-runtime.json" >/dev/null

    # 3h. Fenced code blocks in docs are ignored by doc checks.
    local case_fenced="$hygiene_tmp/case-fenced"
    cp -R "$clean_root" "$case_fenced"
    cat >>"$case_fenced/docs/spec/foo.md" <<'EOF'
```text
Bar.sol:42
See docs/superpowers/plan.md and docs/review/x.md; fixed F-007.
```
EOF
    set +e
    bash "$repo_root/script/harness/check-repo-hygiene.sh" --root "$case_fenced" --json >"$hygiene_tmp/case-fenced.json"
    status=$?
    set -e
    [ "$status" -eq 0 ]
    jq -e '.ok == true and .violations == []' "$hygiene_tmp/case-fenced.json" >/dev/null

    # 3i. Audit/review references and finding IDs in product docs -> doc_no_audit_refs.
    local case_doc_audit="$hygiene_tmp/case-doc-audit"
    cp -R "$clean_root" "$case_doc_audit"
    printf 'See docs/review/feedback.md\nTracked as F-007.\n' >>"$case_doc_audit/docs/spec/foo.md"
    set +e
    bash "$repo_root/script/harness/check-repo-hygiene.sh" --root "$case_doc_audit" --json >"$hygiene_tmp/case-doc-audit.json"
    status=$?
    set -e
    [ "$status" -eq 1 ]
    jq -e '.ok == false and ([.violations[] | select(.rule == "doc_no_audit_refs" and .file == "docs/spec/foo.md")] | length) == 2' \
        "$hygiene_tmp/case-doc-audit.json" >/dev/null

    # 3j. docs/LESSONS.md is exempt from doc audit-ref and line-number checks.
    local case_lessons="$hygiene_tmp/case-lessons"
    cp -R "$clean_root" "$case_lessons"
    printf '# Lessons\n\n| L-001 | See F-007 docs/review/x.md Foo.sol:42 |\n' >"$case_lessons/docs/LESSONS.md"
    set +e
    bash "$repo_root/script/harness/check-repo-hygiene.sh" --root "$case_lessons" --json >"$hygiene_tmp/case-lessons.json"
    status=$?
    set -e
    [ "$status" -eq 0 ]
    jq -e '.ok == true and .violations == []' "$hygiene_tmp/case-lessons.json" >/dev/null

    # 3k. Aliased import of abstract upgradeable src contract in a non-mock test -> test_no_upgradeable_src_inheritance.
    local case_alias="$hygiene_tmp/case-alias"
    cp -R "$clean_root" "$case_alias"
    cat >"$case_alias/test/Alias.t.sol" <<'EOF'
import {AbstractUpgradeableBase as BaseAlias} from "../src/AbstractUpgradeableBase.sol";

contract AliasTest is BaseAlias {}
EOF
    set +e
    bash "$repo_root/script/harness/check-repo-hygiene.sh" --root "$case_alias" --json >"$hygiene_tmp/case-alias.json"
    status=$?
    set -e
    [ "$status" -eq 1 ]
    jq -e '.ok == false and ([.violations[] | select(.rule == "test_no_upgradeable_src_inheritance" and .file == "test/Alias.t.sol")] | length) == 1' \
        "$hygiene_tmp/case-alias.json" >/dev/null

    # 3l. Transitive inheritance through a test/mocks harness is detected for a non-mock test.
    local case_transitive="$hygiene_tmp/case-transitive"
    cp -R "$clean_root" "$case_transitive"
    cat >"$case_transitive/test/Transitive.t.sol" <<'EOF'
contract TransitiveTest is AbstractHarness {}
EOF
    set +e
    bash "$repo_root/script/harness/check-repo-hygiene.sh" --root "$case_transitive" --json >"$hygiene_tmp/case-transitive.json"
    status=$?
    set -e
    [ "$status" -eq 1 ]
    jq -e '.ok == false and ([.violations[] | select(.rule == "test_no_upgradeable_src_inheritance" and .file == "test/Transitive.t.sol")] | length) == 1' \
        "$hygiene_tmp/case-transitive.json" >/dev/null

    # 3m. Policy-driven product truth root doc outside docs/ is scanned and flagged for finding IDs.
    local case_policy_doc="$hygiene_tmp/case-policy-doc"
    cp -R "$clean_root" "$case_policy_doc"
    mkdir -p "$case_policy_doc/.harness"
    cat >"$case_policy_doc/.harness/policy.json" <<'EOF'
{"orchestration_rules": {"spec_anchors": {"product_truth_root_docs": ["docs/spec/foo.md", "PRODUCT.md"]}}}
EOF
    printf 'Finding M-03 applies here.\n' >"$case_policy_doc/PRODUCT.md"
    set +e
    bash "$repo_root/script/harness/check-repo-hygiene.sh" --root "$case_policy_doc" --json >"$hygiene_tmp/case-policy-doc.json"
    status=$?
    set -e
    [ "$status" -eq 1 ]
    jq -e '.ok == false and ([.violations[] | select(.rule == "doc_no_audit_refs" and .file == "PRODUCT.md")] | length) == 1' \
        "$hygiene_tmp/case-policy-doc.json" >/dev/null

    # 3n. CommonMark fences: nested/4-backtick, tilde, and non-closing fence-like lines are respected.
    local case_fenced_cm="$hygiene_tmp/case-fenced-cm"
    cp -R "$clean_root" "$case_fenced_cm"
    cat >>"$case_fenced_cm/docs/spec/foo.md" <<'EOF'
````markdown
```
F-007 docs/review/x.md Bar.sol:42 docs/superpowers/p.md
```
````
~~~text
```
F-008 docs/review/y.md Bar.sol:43 docs/superpowers/q.md
```
~~~
```text
inside F-009 docs/superpowers/r.md
```text
still inside F-010
```
EOF
    set +e
    bash "$repo_root/script/harness/check-repo-hygiene.sh" --root "$case_fenced_cm" --json >"$hygiene_tmp/case-fenced-cm.json"
    status=$?
    set -e
    [ "$status" -eq 0 ]
    jq -e '.ok == true and .violations == []' "$hygiene_tmp/case-fenced-cm.json" >/dev/null

    # 3o. A four-space-indented fence-like line is not a fence and does not hide following content.
    local case_fenced_indent="$hygiene_tmp/case-fenced-indent"
    cp -R "$clean_root" "$case_fenced_indent"
    printf '    ```text\nF-011\n' >>"$case_fenced_indent/docs/spec/foo.md"
    set +e
    bash "$repo_root/script/harness/check-repo-hygiene.sh" --root "$case_fenced_indent" --json >"$hygiene_tmp/case-fenced-indent.json"
    status=$?
    set -e
    [ "$status" -eq 1 ]
    jq -e '.ok == false and ([.violations[] | select(.rule == "doc_no_audit_refs" and .file == "docs/spec/foo.md")] | length) == 1' \
        "$hygiene_tmp/case-fenced-indent.json" >/dev/null

    # 3p. An unclosed fence cannot hide the rest of the document.
    local case_fenced_unclosed="$hygiene_tmp/case-fenced-unclosed"
    cp -R "$clean_root" "$case_fenced_unclosed"
    printf '```text\nF-012\n' >>"$case_fenced_unclosed/docs/spec/foo.md"
    set +e
    bash "$repo_root/script/harness/check-repo-hygiene.sh" --root "$case_fenced_unclosed" --json >"$hygiene_tmp/case-fenced-unclosed.json"
    status=$?
    set -e
    [ "$status" -eq 1 ]
    jq -e '.ok == false and ([.violations[] | select(.rule == "doc_no_audit_refs" and .file == "docs/spec/foo.md")] | length) == 1' \
        "$hygiene_tmp/case-fenced-unclosed.json" >/dev/null

    # 3q. Duplicate contract names resolve per file/import context instead of merging chains.
    local case_dup="$hygiene_tmp/case-dup"
    cp -R "$clean_root" "$case_dup"
    cat >"$case_dup/test/mocks/RealHarness.sol" <<'EOF'
import {AbstractUpgradeableBase} from "../../src/AbstractUpgradeableBase.sol";

contract DuplicateHarness is AbstractUpgradeableBase {}
EOF
    cat >"$case_dup/test/mocks/PlainHarness.sol" <<'EOF'
contract DuplicateHarness {}
EOF
    cat >"$case_dup/test/BadDuplicate.t.sol" <<'EOF'
import {DuplicateHarness} from "./mocks/RealHarness.sol";

contract BadDuplicateTest is DuplicateHarness {}
EOF
    cat >"$case_dup/test/CleanDuplicate.t.sol" <<'EOF'
import {DuplicateHarness} from "./mocks/PlainHarness.sol";

contract CleanDuplicateTest is DuplicateHarness {}
EOF
    cat >"$case_dup/test/AmbiguousDuplicate.t.sol" <<'EOF'
contract AmbiguousDuplicateTest is DuplicateHarness {}
EOF
    set +e
    bash "$repo_root/script/harness/check-repo-hygiene.sh" --root "$case_dup" --json >"$hygiene_tmp/case-dup.json"
    status=$?
    set -e
    [ "$status" -eq 1 ]
    jq -e '
      .ok == false and
      ([.violations[] | select(.rule == "test_no_upgradeable_src_inheritance")] | length) == 1 and
      ([.violations[] | select(.file == "test/BadDuplicate.t.sol" and .rule == "test_no_upgradeable_src_inheritance")] | length) == 1 and
      ([.violations[] | select(.file == "test/CleanDuplicate.t.sol")] | length) == 0 and
      ([.violations[] | select(.file == "test/AmbiguousDuplicate.t.sol")] | length) == 0
    ' "$hygiene_tmp/case-dup.json" >/dev/null

    # 3r. Leading ./ in policy product truth root docs is normalized before matching.
    local case_policy_prefix="$hygiene_tmp/case-policy-prefix"
    cp -R "$clean_root" "$case_policy_prefix"
    mkdir -p "$case_policy_prefix/.harness"
    cat >"$case_policy_prefix/.harness/policy.json" <<'EOF'
{"orchestration_rules": {"spec_anchors": {"product_truth_root_docs": ["./docs/spec/foo.md", "./PRODUCT.md"]}}}
EOF
    printf 'Finding F-013 applies here.\n' >"$case_policy_prefix/PRODUCT.md"
    set +e
    bash "$repo_root/script/harness/check-repo-hygiene.sh" --root "$case_policy_prefix" --json >"$hygiene_tmp/case-policy-prefix.json"
    status=$?
    set -e
    [ "$status" -eq 1 ]
    jq -e '.ok == false and ([.violations[] | select(.rule == "doc_no_audit_refs" and .file == "PRODUCT.md")] | length) == 1' \
        "$hygiene_tmp/case-policy-prefix.json" >/dev/null

    # 3s. List-item and blockquote container fences are respected; top-level 4-space indentation stays non-fence.
    local case_fenced_container="$hygiene_tmp/case-fenced-container"
    cp -R "$clean_root" "$case_fenced_container"
    cat >>"$case_fenced_container/docs/spec/foo.md" <<'EOF'
- item:
    ```text
    F-014 docs/review/a.md Foo.sol:42
    ```
> ```text
> F-015 docs/superpowers/b.md
> ```
EOF
    set +e
    bash "$repo_root/script/harness/check-repo-hygiene.sh" --root "$case_fenced_container" --json >"$hygiene_tmp/case-fenced-container.json"
    status=$?
    set -e
    [ "$status" -eq 0 ]
    jq -e '.ok == true and .violations == []' "$hygiene_tmp/case-fenced-container.json" >/dev/null

    # 3t. Plain-import transitive resolution and external alias heuristic still detect upgradeable ancestry.
    local case_import_resolution="$hygiene_tmp/case-import-resolution"
    cp -R "$clean_root" "$case_import_resolution"
    cat >"$case_import_resolution/src/AliasDerived.sol" <<'EOF'
import {UUPSUpgradeable as U} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
contract AliasDerived is U {}
EOF
    cat >"$case_import_resolution/test/Helper.sol" <<'EOF'
import "../src/AbstractUpgradeableBase.sol";
EOF
    cat >"$case_import_resolution/test/BadPlain.t.sol" <<'EOF'
import "./Helper.sol";
contract BadPlainTest is AbstractUpgradeableBase {}
EOF
    cat >"$case_import_resolution/test/AliasLib.t.sol" <<'EOF'
import {AliasDerived} from "../src/AliasDerived.sol";
contract AliasLibTest is AliasDerived {}
EOF
    cat >"$case_import_resolution/test/StringImport.t.sol" <<'EOF'
contract StringImportTest {
    string constant S = "import {AbstractUpgradeableBase as X} from '../src/AbstractUpgradeableBase.sol';";
}
EOF
    set +e
    bash "$repo_root/script/harness/check-repo-hygiene.sh" --root "$case_import_resolution" --json >"$hygiene_tmp/case-import-resolution.json"
    status=$?
    set -e
    [ "$status" -eq 1 ]
    jq -e '
      .ok == false and
      ([.violations[] | select(.rule == "test_no_upgradeable_src_inheritance" and .file == "test/BadPlain.t.sol")] | length) == 1 and
      ([.violations[] | select(.rule == "test_no_upgradeable_src_inheritance" and .file == "test/AliasLib.t.sol")] | length) == 1 and
      ([.violations[] | select(.file == "test/StringImport.t.sol")] | length) == 0
    ' "$hygiene_tmp/case-import-resolution.json" >/dev/null

    # 3u. Backslash, internal dot, duplicate slash, and ./ policy path forms are normalized like spec-anchors.
    local case_policy_compat="$hygiene_tmp/case-policy-compat"
    cp -R "$clean_root" "$case_policy_compat"
    mkdir -p "$case_policy_compat/.harness"
    cat >"$case_policy_compat/.harness/policy.json" <<'EOF'
{"orchestration_rules": {"spec_anchors": {"product_truth_root_docs": ["docs//spec/./foo.md", ".\\PRODUCT.md"]}}}
EOF
    printf 'Finding F-016 applies here.\n' >"$case_policy_compat/PRODUCT.md"
    set +e
    bash "$repo_root/script/harness/check-repo-hygiene.sh" --root "$case_policy_compat" --json >"$hygiene_tmp/case-policy-compat.json"
    status=$?
    set -e
    [ "$status" -eq 1 ]
    jq -e '.ok == false and ([.violations[] | select(.rule == "doc_no_audit_refs" and .file == "PRODUCT.md")] | length) == 1' \
        "$hygiene_tmp/case-policy-compat.json" >/dev/null

    # 3v. Leading/trailing whitespace policy path entries are rejected rather than silently trimmed.
    local case_policy_ws="$hygiene_tmp/case-policy-ws"
    cp -R "$clean_root" "$case_policy_ws"
    mkdir -p "$case_policy_ws/.harness"
    cat >"$case_policy_ws/.harness/policy.json" <<'EOF'
{"orchestration_rules": {"spec_anchors": {"product_truth_root_docs": [" docs/spec/foo.md", "PRODUCT.md"]}}}
EOF
    set +e
    bash "$repo_root/script/harness/check-repo-hygiene.sh" --root "$case_policy_ws" --json >"$hygiene_tmp/case-policy-ws.json" 2>"$hygiene_tmp/case-policy-ws.err"
    status=$?
    set -e
    [ "$status" -eq 2 ]
    grep -q 'must be a repository-relative path' "$hygiene_tmp/case-policy-ws.err"
}

assert_repo_hygiene_checker

bash "$repo_root/script/harness/test-diff-evidence.sh"
python3 "$repo_root/.agents/hooks/safety-guard.py" --self-test

echo "orchestration tests passed"
