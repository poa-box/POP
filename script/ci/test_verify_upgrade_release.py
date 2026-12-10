import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import verify_upgrade_release as gate


class TestReleaseGate(unittest.TestCase):
    def test_exact_link_and_immutable_bindings(self):
        bytecode = {'object': '0x73' + '_' * 40 + '60ff', 'linkReferences': {'src/L.sol': {
            'L': [{'start': 1, 'length': 20}]}}, 'immutableReferences': {'42': [{'start': 22, 'length': 1}]}}
        libraries = {'src/L.sol:L': {'address': '0x' + '12' * 20}}
        self.assertEqual(gate.materialize(bytecode, libraries, {'42': '0xab'}), '73' + '12' * 20 + '60ab')
        for bindings in [{}, {'42': '0x0001'}]:
            with self.assertRaises(ValueError):
                gate.materialize(bytecode, libraries, bindings)

    def test_snapshot_matches_both_builds_and_rejects_mismatch(self):
        codes = {'0x' + str(i) * 40: f'60{i:02x}' for i in range(1, 5)}
        proxy, beacon, prior, target = codes
        codes[proxy] = '7f' + beacon[2:].rjust(64, '0') + '00'
        def metadata(addr):
            return {'address': addr, 'runtime_hash': gate.keccak(codes[addr])}
        block_hash = '0x' + 'ab' * 32
        manifest = {'block_number': 10, 'block_hash': block_hash, 'chain_id': 1,
                    'proxy': metadata(proxy), 'beacon': metadata(beacon)}
        def chain(method, args):
            if method == 'eth_chainId':
                return '0x1'
            if method == 'eth_getBlockByNumber':
                return {'number': '0xa', 'hash': block_hash}
            if method == 'eth_getStorageAt':
                return '0x' + beacon[2:].rjust(64, '0')
            if method == 'eth_call':
                return '0x' + prior[2:].rjust(64, '0')
            if method == 'eth_getCode':
                return '0x' + codes[args[0]]
            self.fail(method)
        with tempfile.TemporaryDirectory() as directory, patch.object(gate, 'rpc', side_effect=chain):
            path = Path(directory)
            def write_compilation(kind, runtime):
                build = path / kind / 'build-info'
                build.mkdir(parents=True, exist_ok=True)
                def artifact(code, **refs):
                    return {'evm': {'deployedBytecode': {'object': code, **refs}}}

                contracts = {
                    'src/Executor.sol': {'Executor': artifact(runtime)},
                    gate.PROXY.rsplit(':', 1)[0]: {
                        'BeaconProxy': artifact('7f' + '00' * 32 + '00',
                                                immutableReferences={'7': [{'start': 1, 'length': 32}]})},
                    gate.STANDARD_BEACON.rsplit(':', 1)[0]: {'UpgradeableBeacon': artifact(codes[beacon])},
                }
                output_selection = {'*': {'*': ['evm.deployedBytecode.immutableReferences']}}
                compilation = {'input': {'settings': {'outputSelection': output_selection}},
                               'output': {'contracts': contracts}}
                (build / 'compile.json').write_text(json.dumps(compilation))

            for kind, addr in [('predecessor', prior), ('candidate', target)]:
                manifest[kind] = dict(metadata(addr), contract='src/Executor.sol:Executor', libraries={}, immutables={})
                write_compilation(kind, codes[addr])
            gate.verify(manifest, path / 'predecessor', path / 'candidate')
            manifest['candidate']['contract'] = 'src/TaskManager.sol:TaskManager'
            with self.assertRaisesRegex(ValueError, 'same layout-checked'):
                gate.verify(manifest, path / 'predecessor', path / 'candidate')
            manifest['candidate']['contract'] = manifest['predecessor']['contract']
            write_compilation('candidate', '0x6000')
            with self.assertRaisesRegex(ValueError, 'differs'):
                gate.verify(manifest, path / 'predecessor', path / 'candidate')
