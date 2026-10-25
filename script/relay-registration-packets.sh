#!/usr/bin/env bash
# Relay ALL PacketSent packets from a BSC-testnet source tx to their destinations
# (Base/Arb sepolia), acting as self-appointed DVN+executor (OWNER-as-required-DVN
# config must already be set on the destination OApp's receive ULN).
# Usage: relay-registration-packets.sh <src_tx_hash>
set -eu
TX=$1
EP=0x6EDCE65403992e310A62460808c4b910D972f10f
SRC_RPC=https://bnb-testnet.g.alchemy.com/v2/alch_ba021cTDlLIOwWHWpsB0O
OWNER=0xBec9209dFe21f896852cd1495478D2830C4a6DB2
KEY=$(grep -oP '(?<=^PRIVATE_KEY=).*' /home/azkrale/Web3Project/Memeverse/.env | head -1)

cast receipt "$TX" --rpc-url $SRC_RPC --json > /tmp/relay-receipt.json

python3 <<'PYEOF'
import json
rj = json.load(open('/tmp/relay-receipt.json'))
r = rj.get("result", rj)  # cast receipt --json returns the receipt object directly
assert r and r["status"] == "0x1", "source tx not confirmed"
out = []
for lg in r["logs"]:
    if lg["topics"][0].lower() == "0x1ab700d4ced0c005b164c0f789fd09fcbb0156d4c2041b8a3bfbcd961cd1567f":
        b = bytes.fromhex(lg["data"][2:])
        off1 = int.from_bytes(b[0:32],'big'); l1 = int.from_bytes(b[off1:off1+32],'big')
        payload = b[off1+32:off1+32+l1]
        h = payload[:81]
        out.append({"header":"0x"+h.hex(), "guid":"0x"+payload[81:113].hex(),
                "message":"0x"+payload[113:].hex(),
                "nonce":int.from_bytes(h[1:9],'big'), "srcEid":int.from_bytes(h[9:13],'big'),
                "sender32":"0x"+h[13:45].hex(), "receiver":"0x"+h[49:81].hex()[24:],
                "dstEid":int.from_bytes(h[45:49],'big')})
assert out, "no PacketSent event found"
json.dump(out, open('/tmp/relay-packets.json','w'))
for p in out:
    print(f"packet nonce={p['nonce']} {p['srcEid']}->{p['dstEid']} recv={p['receiver']}")
PYEOF

python3 - <<'PYEOF'
import json
ps = json.load(open('/tmp/relay-packets.json'))
json.dump({str(p["dstEid"]): p for p in ps}, open('/tmp/relay-by-dst.json','w'))
PYEOF

relay() { # $1 dstEid, $2 rpc, $3 uln
    local P
    P=$(python3 -c "import json;print(json.dumps(json.load(open('/tmp/relay-by-dst.json'))['$1']))")
    [ -n "$P" ] || { echo "no packet for dstEid $1"; return 0; }
    local HDR GUID MSG PH ORIGIN MSGDATA
    HDR=$(python3 -c "import json,sys;print(json.loads(sys.argv[1])['header'])" "$P")
    GUID=$(python3 -c "import json,sys;print(json.loads(sys.argv[1])['guid'])" "$P")
    MSG=$(python3 -c "import json,sys;print(json.loads(sys.argv[1])['message'])" "$P")
    PH=$(cast keccak "0x${GUID#0x}${MSG#0x}")
    ORIGIN=$(python3 -c "
import json,sys
m=json.loads(sys.argv[1])
w=lambda x: f'{x:064x}'
print(w(m['srcEid'])+w(int(m['sender32'],16))+w(m['nonce']))" "$P")

    echo "== dst $1: 1/3 verify (as self-DVN) =="
    cast send $3 "verify(bytes,bytes32,uint64)" $HDR $PH 5 --rpc-url $2 --private-key $KEY 2>&1 | grep -E "transactionHash|status|Error" | head -2
    echo "== dst $1: 2/3 commitVerification =="
    cast send $3 "commitVerification(bytes,bytes32)" $HDR $PH --rpc-url $2 --private-key $KEY 2>&1 | grep -E "transactionHash|status|Error" | head -2
    echo "== dst $1: 3/3 lzReceive =="
    MSGDATA=$(python3 -c "
import json,sys
m=json.loads(sys.argv[1])
w=lambda x: f'{x:064x}'
origin=w(m['srcEid'])+w(int(m['sender32'],16))+w(m['nonce'])
msg=m['message'][2:]
msg_padded=msg+'0'*(128-len(msg))
print('0x0c0c389e'+origin+w(int(m['receiver'],16))+m['guid'][2:]+w(0xe0)+w(0x140)+w(len(msg)//2)+msg_padded+w(0))" "$P")
    cast send $EP --data "$MSGDATA" --rpc-url $2 --private-key $KEY 2>&1 | grep -E "transactionHash|status|Error" | head -2
    echo "== dst $1 relayed =="
}

BASE_RPC=https://base-sepolia.g.alchemy.com/v2/alch_OxMpuDkZJrugpsLl_R1uG
ARB_RPC=https://arb-sepolia.g.alchemy.com/v2/alch_JhGmMBxRVbgk49YTQsA00
relay 40245 $BASE_RPC 0x12523de19dc41c91F7d2093E0CFbB76b17012C8d
relay 40231 $ARB_RPC 0x75Db67CDab2824970131D5aa9CECfC9F69c69636
echo "== all relays done =="
