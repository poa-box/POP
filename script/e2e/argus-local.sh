#!/usr/bin/env bash
# Disposable local execution only. Starts and stops a fresh, unforked Anvil.
set -euo pipefail
cd "$(dirname "$0")/../.."
export NO_PROXY=127.0.0.1,localhost no_proxy=127.0.0.1,localhost

ANVIL_BIN="${ANVIL_BIN:-anvil}"
FORGE_BIN="${FORGE_BIN:-forge}"
RPC='http://127.0.0.1:8545/'
ADMIN='0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266'
raw="$PWD/script/e2e/.argus-local-raw.json"
manifest="$PWD/script/e2e/.argus-local-manifest.json"
tmpdir="$(mktemp -d)"
anvil_pid=''
cleanup() {
  if [[ -n "$anvil_pid" ]]; then kill "$anvil_pid" 2>/dev/null || true; wait "$anvil_pid" 2>/dev/null || true; fi
  rm -rf "$tmpdir"
}
trap cleanup EXIT INT TERM

# Existing RPC means this is not the disposable instance we are about to start.
if curl --noproxy '*' --max-time 1 -sS -o /dev/null -H 'content-type: application/json' \
  --data '{"jsonrpc":"2.0","method":"eth_chainId","params":[],"id":1}' "$RPC" 2>/dev/null; then
  echo "Refusing to use an already-running RPC on 127.0.0.1:8545." >&2
  exit 1
fi
rm -f "$raw" "$manifest"
"$ANVIL_BIN" --silent --host 127.0.0.1 --port 8545 --chain-id 31337 --hardfork osaka \
  --gas-limit 100000000 --disable-code-size-limit >"$tmpdir/anvil.log" 2>&1 &
anvil_pid=$!
export ARGUS_LOCAL_RPC="$RPC" ARGUS_LOCAL_RAW="$raw" ARGUS_LOCAL_MANIFEST="$manifest"

python3 - <<'PY'
import json, os, time, urllib.request
url = os.environ['ARGUS_LOCAL_RPC']
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
def rpc(method, params=[]):
    req = urllib.request.Request(url, data=json.dumps({'jsonrpc':'2.0','id':1,'method':method,'params':params}).encode(), headers={'Content-Type':'application/json'})
    response = json.load(opener.open(req, timeout=2))
    if 'error' in response: raise RuntimeError(response['error'])
    return response['result']
for _ in range(40):
    try:
        assert rpc('eth_chainId') == '0x7a69'
        assert rpc('eth_blockNumber') == '0x0'
        assert 'anvil' in rpc('web3_clientVersion').lower()
        assert [a.lower() for a in rpc('eth_accounts')[:4]] == [
          '0xf39fd6e51aad88f6f4ce6ab8827279cfffb92266',
          '0x70997970c51812dc3a010c7d01b50e0d17dc79c8',
          '0x3c44cdddb6a900fa2b585dd299e03d12fa4293bc',
          '0x90f79bf6eb2c4f870365e785982e1f101e93b906'
        ]
        break
    except (OSError, urllib.error.URLError):
        time.sleep(.25)
else:
    raise SystemExit('Fresh local Anvil did not start')
PY
kill -0 "$anvil_pid"

# Only the new loopback test chain is ever passed to Forge. Default profile deliberately
# exercises development bytecode; this run does not assess deployability/size on mainnet.
compiler=()
if [[ -n "${SOLC_PATH:-}" ]]; then compiler=(--use "$SOLC_PATH" --offline); fi
FOUNDRY_PROFILE=default FOUNDRY_BROADCAST="$tmpdir/broadcast" "$FORGE_BIN" script \
  script/e2e/ArgusIILocal.s.sol:ArgusIILocal --rpc-url "$RPC" --sender "$ADMIN" \
  --unlocked --broadcast --slow --disable-code-size-limit --disable-block-gas-limit \
  --out "${ARGUS_FOUNDRY_OUT:-out}" --cache-path "${ARGUS_FOUNDRY_CACHE:-cache}" "${compiler[@]}"

python3 - <<'PY'
import json, os, pathlib, urllib.request
url = os.environ['ARGUS_LOCAL_RPC']
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
def rpc(method, params=[]):
    req = urllib.request.Request(url, data=json.dumps({'jsonrpc':'2.0','id':1,'method':method,'params':params}).encode(), headers={'Content-Type':'application/json'})
    response = json.load(opener.open(req, timeout=5))
    if 'error' in response: raise RuntimeError(response['error'])
    return response['result']
assert rpc('eth_chainId') == '0x7a69'
assert int(rpc('eth_blockNumber'), 16) > 0
raw = json.loads(pathlib.Path(os.environ['ARGUS_LOCAL_RAW']).read_text())
modules = {k: raw[k] for k in ('authority','taskManager','voting','executor','token')}
for address in list(modules.values()) + [raw['registry'], raw['deployer']]:
    assert len(rpc('eth_getCode', [address,'latest'])) > 2, f'Missing deployed code: {address}'
actors = {k: raw[k] for k in ('argus_researcher','argus_critic','argus_steward')}
assert len(set(a.lower() for a in actors.values())) == 3
unlocked = {a.lower() for a in rpc('eth_accounts')}
assert all(a.lower() in unlocked for a in actors.values())
# Move to a strictly newer block timestamp for binding ballot activation.
rpc('evm_increaseTime', [1])
rpc('evm_mine')
manifest = {
 'version': 1, 'chainId': 31337, 'rpc': url,
 'genesisHash': rpc('eth_getBlockByNumber',['0x0',False])['hash'],
 'orgId': raw['orgId'], 'modules': modules, 'actors': actors,
 'taskPayoutRaw': '1000000000000000000'
}
p = pathlib.Path(os.environ['ARGUS_LOCAL_MANIFEST'])
p.write_text(json.dumps(manifest, indent=2)+'\n')
print(f'Verified disposable fixture: {p}')
PY

# A caller's local-only integration command can run inside the same server lifetime.
# It receives ARGUS_LOCAL_MANIFEST; no key files or credentials are provided.
if [[ "$#" -gt 0 ]]; then
  if [[ "$1" != "--" || "$#" -eq 1 ]]; then
    echo "Usage: $0 [-- local-test-command...]" >&2
    exit 2
  fi
  shift
  "$@"
else
  echo "No integration command supplied; fixture will shut down now."
fi
