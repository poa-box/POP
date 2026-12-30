#!/usr/bin/env python3
"""Bind a successful layout comparison to a reviewed beacon release at a finalized block."""
import argparse
import json
import os
import re
import subprocess
import sys
import urllib.request
from pathlib import Path

from check_storage_layout import TARGETS

BEACON_SLOT = '0xa3f0ad74e5423aebfd80d3ef4346578335a9a72aeaee59ff6cb3582b35133d50'


def require(condition, message):
    if not condition:
        raise ValueError(message)


def hex_value(value, length=None):
    require(isinstance(value, str) and re.fullmatch(r'0x(?:[0-9a-fA-F]{2})+', value), 'invalid hex value')
    require(length is None or len(value) == 2 + 2 * length, 'wrong hex length')
    return value[2:].lower()


def keccak(runtime):
    # Never interpolate bytecode or manifest values into a shell.
    return subprocess.check_output(['cast', 'keccak', '0x' + runtime], text=True).strip()


def materialize(bytecode, libraries, immutables):
    value = list(bytecode['object'].removeprefix('0x'))
    links = {source + ':' + name: refs for source, names in bytecode.get('linkReferences', {}).items()
             for name, refs in names.items()}
    fixed = bytecode.get('immutableReferences', {})
    require(set(links) == set(libraries) and set(fixed) == set(immutables), 'incomplete or extra build bindings')
    bindings = [(refs, hex_value(libraries[key]['address'], 20)) for key, refs in links.items()]
    bindings += [(refs, hex_value(immutables[key])) for key, refs in fixed.items()]
    for refs, replacement in bindings:
        for ref in refs:
            start, length = 2 * ref['start'], 2 * ref['length']
            require(0 <= start < len(value) and start + length <= len(value) and len(replacement) == length,
                    'invalid compiler link or immutable reference')
            value[start:start + length] = replacement
    result = ''.join(value).lower()
    hex_value('0x' + result)
    return result


def rpc(method, params):
    request = urllib.request.Request(os.environ['UPGRADE_AUDIT_RPC_URL'], json.dumps({
        'jsonrpc': '2.0', 'id': 1, 'method': method, 'params': params,
    }).encode(), {'Content-Type': 'application/json'})
    with urllib.request.urlopen(request, timeout=30) as response:
        value = json.load(response)
    require('result' in value, 'RPC failed for ' + method)
    return value['result']


PROXY = 'lib/openzeppelin-contracts/contracts/proxy/beacon/BeaconProxy.sol:BeaconProxy'
STANDARD_BEACON = 'lib/openzeppelin-contracts/contracts/proxy/beacon/UpgradeableBeacon.sol:UpgradeableBeacon'
SWITCHABLE_BEACON = 'src/SwitchableBeacon.sol:SwitchableBeacon'


def load_compilation(folder):
    paths = list((folder / 'build-info').glob('*.json'))
    require(len(paths) == 1, 'expected one clean compiler build per revision')
    return json.loads(paths[0].read_text())


def bytecode_for(build, qualified):
    source, contract = qualified.rsplit(':', 1)
    selection = build['input']['settings']['outputSelection']
    selected = {field for unit in ('*', source) for typ in ('*', contract)
                for field in selection.get(unit, {}).get(typ, [])}
    require(bool(selected & {'*', 'evm', 'evm.deployedBytecode', 'evm.deployedBytecode.immutableReferences'}),
            'compiler omitted immutable reference selection')
    return build['output']['contracts'][source][contract]['evm']['deployedBytecode']


def verify(manifest, baseline, candidate):
    block = hex(manifest['block_number'])
    block_hash = '0x' + hex_value(manifest['block_hash'], 32)
    require(int(rpc('eth_chainId', []), 16) == manifest['chain_id'], 'chain ID mismatch')
    require(int(rpc('eth_getBlockByNumber', ['finalized', False])['number'], 16) >= int(block, 16),
            'snapshot must be finalized')

    def check_block():
        require(rpc('eth_getBlockByNumber', [block, False])['hash'].lower() == block_hash, 'block hash mismatch')

    def checked_code(item):
        address = '0x' + hex_value(item['address'], 20)
        runtime = hex_value(rpc('eth_getCode', [address, block]))
        require(keccak(runtime) == '0x' + hex_value(item['runtime_hash'], 32), 'unexpected code at ' + address)
        return runtime

    def verify_runtime(build, qualified, entry, derived=None):
        compiled = bytecode_for(build, qualified)
        libraries = entry.get('libraries', {})
        immutables = dict(entry.get('immutables', {}))
        for key, value in (derived or {}).items():
            require(key not in immutables, 'derived immutable cannot be overridden')
            immutables[key] = value
        for lib_name, lib in libraries.items():
            child = bytecode_for(build, lib_name)
            # Solc emits the deployed library address as a special immutable for its call guard.
            refs = child.get('immutableReferences', {}).get('library_deploy_address', [])
            bound = {} if not refs else {'library_deploy_address': '0x' + hex_value(lib['address'], 20).rjust(2 * refs[0]['length'], '0')}
            verify_runtime(build, lib_name, lib, bound)
        require(checked_code(entry) == materialize(compiled, libraries, immutables),
                qualified + ' runtime differs from its reviewed compiler artifact')

    def address_read(target, signature):
        selector = keccak(signature.encode().hex())[:10]
        return hex_value(rpc('eth_call', [{'to': target, 'data': selector}, block]), 32)

    check_block()
    old = load_compilation(baseline)
    local = manifest['beacon']
    beacon = hex_value(local['address'], 20)
    proxy = manifest['proxy']
    mirrors = bytecode_for(old, PROXY).get('immutableReferences', {})
    require(len(mirrors) == 1, 'unknown immutable beacon proxy format')
    verify_runtime(old, PROXY, proxy, {next(iter(mirrors)): '0x' + beacon.rjust(64, '0')})
    require(hex_value(rpc('eth_getStorageAt', [proxy['address'], BEACON_SLOT, block]), 32) ==
            beacon.rjust(64, '0'), 'unexpected proxy beacon slot')
    kind = local.get('contract', STANDARD_BEACON)
    require(kind in (STANDARD_BEACON, SWITCHABLE_BEACON), 'unsupported beacon format')
    verify_runtime(old, kind, local)
    root = manifest.get('upgrade_beacon', local)
    if hex_value(root['address'], 20) != beacon:
        require(kind == SWITCHABLE_BEACON and int(address_read(local['address'], 'mode()'), 16) == 0 and
                address_read(local['address'], 'mirrorBeacon()') == hex_value(root['address'], 20).rjust(64, '0'),
                'local beacon is not following the supplied upgrade beacon')
        verify_runtime(old, STANDARD_BEACON, root)
    prior = hex_value(manifest['predecessor']['address'], 20)
    for address in {local['address'], root['address']}:
        require(address_read(address, 'implementation()') == prior.rjust(64, '0'), 'unexpected beacon implementation')
    require(prior != hex_value(manifest['candidate']['address'], 20), 'candidate already active')
    qualified = manifest['predecessor']['contract']
    require(qualified == manifest['candidate']['contract'] and tuple(qualified.rsplit(':', 1)) in TARGETS,
            'the approved pair must identify the same layout-checked implementation')
    verify_runtime(old, qualified, manifest['predecessor'])
    verify_runtime(load_compilation(candidate), qualified, manifest['candidate'])
    check_block()


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('manifest', type=Path)
    parser.add_argument('baseline_build', type=Path)
    parser.add_argument('candidate_build', type=Path)
    args = parser.parse_args()
    try:
        verify(json.loads(args.manifest.read_text()), args.baseline_build, args.candidate_build)
    except (ValueError, OSError, KeyError, TypeError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
    print('Verified chain, finalized block, proxy, beacon, linked libraries, immutables and both implementation builds.')
