#!/usr/bin/env bash
# Memeverse batch deploy wrapper.
#
#   ./deploy.sh <chain> <batch> [extra forge args...]
#
#   chain: bsc_testnet | sepolia | base_sepolia | arbitrum_sepolia
#   batch: predict core launcher splitter governor impls infra center hook
#          poolmanager swaprouter open bootstrap   (MemeverseScript / DeployMemeverseHookProxy)
#
# The optimizer tier is derived from the batch and applied via the matching
# [profile.t<N>] in foundry.toml (FOUNDRY_PROFILE) — deploy, post-hoc rebuild and
# verification all resolve settings from the same profiles, no toml editing.
# CREATE3 addresses do not depend on compile flags, so each batch may use its own
# tier. DEPLOYMENT_NONCE (default 1) passes through as the deployment generation.
set -euo pipefail
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd -- "$script_dir/.." && pwd)"

if [ $# -lt 2 ]; then
    echo "usage: $0 <bsc_testnet|sepolia|base_sepolia|arbitrum_sepolia> <predict|core|launcher|splitter|governor|impls|infra|center|hook|poolmanager|swaprouter|open|bootstrap|lzsmoke> [extra forge args...]" >&2
    exit 1
fi
chain="$1"; batch="$2"; shift 2

case "$batch" in
    governor) optimizer_runs=500 ;;      # governor impl exceeds EIP-170 at 5000+
    hook)     optimizer_runs=10000 ;;    # hook 栈（DeployMemeverseHookProxy 六合约）
    splitter) optimizer_runs=15000 ;;
    launcher) optimizer_runs=25000 ;;
    predict|core|impls|infra|center|poolmanager|swaprouter|open|bootstrap|lzsmoke) optimizer_runs=100000 ;;
    *) echo "unknown batch: $batch" >&2; exit 1 ;;
esac
# hook 批次走独立脚本，其余批次共用 MemeverseScript（BATCH 环境变量分派）
script_fqn="script/MemeverseScript.s.sol:MemeverseScript"
if [ "$batch" = "hook" ]; then script_fqn="script/DeployMemeverseHookProxy.s.sol:DeployMemeverseHookProxy"; fi
if [ "$batch" = "lzsmoke" ]; then script_fqn="script/LzCreditSmoke.s.sol:LzCreditSmoke"; fi
profile="t$optimizer_runs"

case "$chain" in
    bsc_testnet) chain_flags=(--priority-gas-price 100000000 --with-gas-price 100000000 --slow) ;;
    sepolia) chain_flags=(--priority-gas-price 1000000 --with-gas-price 100000000 --gas-estimate-multiplier 800) ;;
    base_sepolia) chain_flags=(--priority-gas-price 1000000 --with-gas-price 6000000) ;;
    arbitrum_sepolia) chain_flags=(--priority-gas-price 1000000 --with-gas-price 100000000) ;;
    *) echo "unknown chain: $chain" >&2; exit 1 ;;
esac

# 部署代优先级：显式环境变量 > .env 的 DEPLOYMENT_NONCE（部署时由编排器回填）> 1。
# 先捕获显式 env 再 source（source 会无条件覆盖 shell 变量），手工补部署裸跑不再静默
# 落回 nonce=1 撞旧代地址守卫（YTFlashSwapRouter 补部署实测踩过）。
_explicit_nonce="${DEPLOYMENT_NONCE:-}"
source "$repo_root/.env"
export DEPLOYMENT_NONCE="${_explicit_nonce:-${DEPLOYMENT_NONCE:-1}}"
export BATCH="$batch"

# bootstrap 批不进 run() 的 BATCH 分派，而是 --sig 直调 onboardUAsset（public broadcaster，
# 四合一幂等：launcher 资金元数据 + POLend 尘埃上限 + 可选 credit + 白名单，readiness 断言全程）。
# 必须在 source .env 之后：参数读的是 env pin（fork 排练 run10 教训）。
bootstrap_sig=""
if [ "$batch" = "bootstrap" ]; then
    : "${UBNB:?UBNB pin missing for bootstrap}"
    : "${MEMEVERSE_REGISTRATION_CENTER:?MEMEVERSE_REGISTRATION_CENTER pin missing}"
    bootstrap_sig=(
        --sig "onboardUAsset(address,address,uint256,uint256,uint128,bool,string,string,address)"
        "$MEMEVERSE_REGISTRATION_CENTER" "$UBNB"
        "${UBNB_MIN_TOTAL_FUND:-10000000000000000000}"      # 1e19（DEPLOYMENT.md 换代事项数值）
        "${UBNB_FUND_BASED_AMOUNT:-1000000}"                # 1e6
        "${UBNB_MAX_SETTLEMENT_RESERVE:-1000000000}"        # 1e9
        "${UBNB_WITH_CREDIT:-false}"
        "${UBNB_CREDIT_NAME:-}" "${UBNB_CREDIT_SYMBOL:-}" "${UBNB_CREDIT_DELEGATE:-0x0000000000000000000000000000000000000000}"
    )
fi

# Verification is ON by default (VERIFY=0 disables): forge --verify failures are non-fatal to
# the script, and deploy-time verification shares this invocation's compile settings — the
# tier-mismatch failure mode of post-hoc verify-contract cannot occur on this path.
# Verification is OFF by default: forge script --verify exits NON-ZERO when any contract
# fails to verify (a single etherscan hiccup would abort the whole orchestrated run after
# salts are consumed — first real VERIFY=1 run proved it). Post-hoc verification belongs to
# the tier-aware engine (verify-contracts.sh: retries + failure classification).
verify_flags=()
if [ "${VERIFY:-0}" = "1" ] && [ "$batch" != "predict" ]; then verify_flags=(--verify); fi

# Freeze the exact compile + broadcast for post-hoc verification (see VERIFY-ROOT-CAUSE-
# RESOLVED.md): the build-info forge just wrote contains the exact solc input (tier included);
# without a snapshot, later source edits make the material unreconstructible (PM case).
# Retention: a snapshot is only ever ADDED. The earlier "keep only the newest nonce" prune was
# removed — a single-batch redeploy under a new nonce (see DEPLOYMENT.md §1 "局部换代") wiped the
# whole previous generation's evidence, while gen-verify-rows.sh still needs those compile
# snapshots to rebuild rows for the contracts that were not redeployed. Snapshots are gitignored
# and small (one build-info slice + one broadcast per chain per batch), so keeping generations
# costs a few hundred KB and keeps every generation auditable and verifiable.
snapshot () { # snapshot <chain-alias> <batch> <tier>
    local id snap bi bd base
    case "$1" in
        bsc_testnet) id=97 ;; sepolia) id=11155111 ;;
        base_sepolia) id=84532 ;; arbitrum_sepolia) id=421614 ;; *) return 0 ;;
    esac
    base="$repo_root/deployments"
    snap="$base/nonce-${DEPLOYMENT_NONCE:-1}/$1/$2"
    mkdir -p "$snap"
    # Filter build-info by THIS batch's actual solc setting. The tier name and the optimizer runs
    # are different numbers: [profile.t100000] is optimizer_runs = 200, so comparing against the
    # tier label ("100000") matched nothing and every snapshot silently shipped without
    # compile.json.gz. Resolve the profile's runs from foundry.toml instead.
    tier_runs=$(python3 -c '
import re, sys
txt = open(sys.argv[1]).read()
m = re.search(r"\[profile\." + sys.argv[2] + r"\]\s*\n\s*optimizer_runs\s*=\s*(\d+)", txt)
print(m.group(1) if m else "")
' "$repo_root/foundry.toml" "t$3")
    [ -n "$tier_runs" ] || tier_runs=$3
    # Among matching build-infos keep the newest: a cache hit means forge wrote nothing new, and
    # ls -t would otherwise pick another tier's stale artifact.
    bi=$(for f in "$repo_root/out/build-info/"*.json; do
             [ -f "$f" ] || continue
             if [ "$(jq -r '.input.settings.optimizer.runs // 0' "$f" 2>/dev/null)" = "$tier_runs" ]; then
                 echo "$f"; fi
         done | xargs -r ls -t 2>/dev/null | head -1)
    if [ -n "$bi" ]; then
        jq -c '{input: .input, bytecodes: (.output.contracts | map_values(map_values(.evm.bytecode.object // "")))}' "$bi" \
            | gzip > "$snap/compile.json.gz"
    fi
    bd=$(ls -t "$repo_root/broadcast/"*/"$id"/run-latest.json 2>/dev/null | head -1)
    if [ -n "$bd" ]; then gzip -c "$bd" > "$snap/broadcast.json.gz"; fi
    {
        echo "chain=$1 chainid=$id batch=$2 tier=$3 nonce=${DEPLOYMENT_NONCE:-1}"
        echo "git_commit=$(git -C "$repo_root" rev-parse HEAD 2>/dev/null || echo unknown)"
        echo "time=$(date -u +%FT%TZ)"
        if [ -n "$bi" ]; then echo "compile=compile.json.gz"; fi
        if [ -n "$bd" ]; then echo "broadcast=broadcast.json.gz"; fi
    } > "$snap/MANIFEST"
    echo "  [snapshot] deployments/nonce-${DEPLOYMENT_NONCE:-1}/$1/$2 frozen"
}

cd "$repo_root"
broadcast_flags=(--broadcast)
if [ "$batch" = "predict" ]; then
    broadcast_flags=()   # predict is view-only; nothing to broadcast
fi
if [ -n "$bootstrap_sig" ]; then
    set -- "${bootstrap_sig[@]}" "$@"
fi

# Explicit key: MemeverseScript links RealV4PoolManagerBytecode as an EXTERNAL library, and
# forge deploys linked libraries from its own resolved account — without a key that is the
# default sender (0x1804…), which cannot sign the broadcast. Passing the key makes both the
# library predeploy and startBroadcast(deployer) (same address) broadcastable. (Harmless for
# the hook script, kept for one uniform invocation.)
forge_batch_rc=0
FOUNDRY_PROFILE="$profile" forge script "$script_fqn" --rpc-url "$chain" \
    --private-key "$PRIVATE_KEY" \
    "${chain_flags[@]}" \
    "${broadcast_flags[@]}" \
    --ffi -vvvv \
    "${verify_flags[@]}" \
    "$@" || forge_batch_rc=$?
# Snapshot even on failure: CREATE3 salts may already be consumed (same rationale as the
# orchestrator's flush-before-exit) — the compile/broadcast evidence must survive.
# predict is view-only (deploys nothing) — its snapshot would be pure noise.
if [ "$batch" != "predict" ]; then
    snapshot "$chain" "$batch" "$optimizer_runs"
fi
exit "$forge_batch_rc"
