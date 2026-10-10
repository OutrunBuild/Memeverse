#!/usr/bin/env bash
# Memeverse batch deploy wrapper.
#
#   ./deploy.sh <chain> <batch> [extra forge args...]
#
#   chain: bsc_testnet | sepolia | base_sepolia | arbitrum_sepolia
#   batch: predict core launcher splitter governor impls infra center open   (see MemeverseScript.run())
#
# The optimizer tier is derived from the batch. CREATE3 addresses do not depend on compile
# flags, so each batch may use its own tier. DEPLOYMENT_NONCE (default 1) passes through from
# the environment as the deployment generation.
set -euo pipefail
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd -- "$script_dir/.." && pwd)"

if [ $# -lt 2 ]; then
    echo "usage: $0 <bsc_testnet|sepolia|base_sepolia|arbitrum_sepolia> <predict|core|launcher|splitter|governor|impls|infra|center|poolmanager|swaprouter|open> [extra forge args...]" >&2
    exit 1
fi
chain="$1"; batch="$2"; shift 2

case "$batch" in
    governor) optimizer_runs=500 ;;      # governor impl exceeds EIP-170 at 5000+
    splitter) optimizer_runs=15000 ;;
    launcher) optimizer_runs=25000 ;;
    predict|core|impls|infra|center|poolmanager|swaprouter|open) optimizer_runs=100000 ;;
    *) echo "unknown batch: $batch" >&2; exit 1 ;;
esac

case "$chain" in
    bsc_testnet) chain_flags=(--priority-gas-price 100000000 --with-gas-price 100000000 --slow) ;;
    sepolia) chain_flags=(--priority-gas-price 1000000 --with-gas-price 1100000) ;;
    base_sepolia) chain_flags=(--priority-gas-price 1000000 --with-gas-price 6000000) ;;
    arbitrum_sepolia) chain_flags=(--priority-gas-price 1000000 --with-gas-price 100000000) ;;
    *) echo "unknown chain: $chain" >&2; exit 1 ;;
esac

source "$repo_root/.env"
export BATCH="$batch"

# Verification is opt-in (VERIFY=1) — mirrors OutStake deploy.sh: a post-broadcast etherscan
# hiccup must not abort an orchestrated run after the salts are already consumed.
verify_flags=()
if [ "${VERIFY:-0}" = "1" ]; then verify_flags=(--verify); fi

cd "$repo_root"
broadcast_flags=(--broadcast)
if [ "$batch" = "predict" ]; then
    broadcast_flags=()   # predict is view-only; nothing to broadcast
fi

# Explicit key: MemeverseScript links RealV4PoolManagerBytecode as an EXTERNAL library, and
# forge deploys linked libraries from its own resolved account — without a key that is the
# default sender (0x1804…), which cannot sign the broadcast. Passing the key makes both the
# library predeploy and startBroadcast(deployer) (same address) broadcastable.
forge script script/MemeverseScript.s.sol:MemeverseScript --rpc-url "$chain" \
    --private-key "$PRIVATE_KEY" \
    --optimize --optimizer-runs "$optimizer_runs" \
    --via-ir \
    "${chain_flags[@]}" \
    "${broadcast_flags[@]}" \
    --ffi -vvvv \
    "${verify_flags[@]}" \
    "$@"
