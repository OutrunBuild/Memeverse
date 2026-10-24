#!/usr/bin/env bash
# Relay a stuck LayerZero V2 packet end-to-end as the self-appointed DVN+executor
# (testnets where the default DVN infrastructure is dormant). The destination OApp's
# receive ULN config must already list $OWNER in requiredDVNs (set via LzSetConfig
# with CFG_DVN=<owner>).
#
# Usage: relay-lz-packet.sh <src_tx_hash> <base|arb>   (source chain: BSC testnet)
set -eu
TX=$1; DEST=$2
EP=0x6EDCE65403992e310A62460808c4b910D972f10f
SRC_RPC=https://bnb-testnet.g.alchemy.com/v2/alch_ba021cTDlLIOwWHWpsB0O
OWNER=0xBec9209dFe21f896852cd1495478D2830C4a6DB2
KEY=$(grep -oP '(?<=^PRIVATE_KEY=).*' /home/azkrale/Web3Project/Memeverse/.env)
case $DEST in
  base) DEST_RPC=https://base-sepolia.g.alchemy.com/v2/alch_OxMpuDkZJrugpsLl_R1uG; ULN=0x12523de19dc41c91F7d2093E0CFbB76b17012C8d ;;
  arb)  DEST_RPC=https://arb-sepolia.g.alchemy.com/v2/alch_JhGmMBxRVbgk49YTQsA00; ULN=0x75Db67CDab2824970131D5aa9CECfC9F69c69636 ;;
  *) echo "unknown dest: $DEST"; exit 1 ;;
esac

curl -sm 15 -X POST -H "Content-Type: application/json" \
  --data "{\"jsonrpc\":\"2.0\",\"method\":\"eth_getTransactionReceipt\",\"params\":[\"$TX\"],\"id\":1}" \
  $SRC_RPC > /tmp/relay-receipt.json

python3 <<'PYEOF'
import json
r = json.load(open('/tmp/relay-receipt.json'))["result"]
assert r and r["status"] == "0x1", "source tx not confirmed"
for lg in r["logs"]:
    if lg["topics"][0].lower() == "0x1ab700d4ced0c005b164c0f789fd09fcbb0156d4c2041b8a3bfbcd961cd1567f":
        b = bytes.fromhex(lg["data"][2:])
        off1 = int.from_bytes(b[0:32],'big'); l1 = int.from_bytes(b[off1:off1+32],'big')
        payload = b[off1+32:off1+32+l1]
        h = payload[:81]
        meta = {"header":"0x"+h.hex(), "guid":"0x"+payload[81:113].hex(),
                "message":"0x"+payload[113:].hex(),
                "nonce":int.from_bytes(h[1:9],'big'), "srcEid":int.from_bytes(h[9:13],'big'),
                "sender32":"0x"+h[13:45].hex(), "receiver":"0x"+h[49:81].hex()[24:],
                "dstEid":int.from_bytes(h[45:49],'big')}
        open('/tmp/relay-meta.json','w').write(json.dumps(meta))
        print(f"packet nonce={meta['nonce']} {meta['srcEid']}->{meta['dstEid']} recv={meta['receiver']}")
        break
else:
    raise SystemExit("no PacketSent event found")
PYEOF

HDR=$(python3 -c "import json;print(json.load(open('/tmp/relay-meta.json'))['header'])")
GUID=$(python3 -c "import json;print(json.load(open('/tmp/relay-meta.json'))['guid'])")
MSG=$(python3 -c "import json;print(json.load(open('/tmp/relay-meta.json'))['message'])")
PH=$(rtk cast keccak 0x$(python3 -c "import json;m=json.load(open('/tmp/relay-meta.json'));print(m['guid'][2:]+m['message'][2:])") | tr -d '\r')

echo "== 1/3 verify (as self-DVN) =="
rtk cast send $ULN "verify(bytes,bytes32,uint64)" $HDR $PH 5 --rpc-url $DEST_RPC --private-key $KEY 2>&1 | grep -E "transactionHash|^status|Error" | head -2
echo "== 2/3 commitVerification =="
rtk cast send $ULN "commitVerification(bytes,bytes32)" $HDR $PH --rpc-url $DEST_RPC --private-key $KEY 2>&1 | grep -E "transactionHash|^status|Error" | head -2
echo "== 3/3 lzReceive =="
python3 <<'PYEOF' > /tmp/relay-lzrecv.txt
import json
m = json.load(open('/tmp/relay-meta.json'))
w = lambda x: f"{x:064x}"
origin = w(m["srcEid"]) + w(int(m["sender32"],16)) + w(m["nonce"])
msg = m["message"][2:]
msg_padded = msg + "0"*(128-len(msg))
data = "0x0c0c389e" + origin + w(int(m["receiver"],16)) + m["guid"][2:] + w(0xe0) + w(0x140) + w(len(msg)//2) + msg_padded + w(0)
print(data)
PYEOF
rtk cast send $EP --data "$(cat /tmp/relay-lzrecv.txt)" --rpc-url $DEST_RPC --private-key $KEY 2>&1 | grep -E "transactionHash|^status|Error" | head -2
echo "== relay done =="
