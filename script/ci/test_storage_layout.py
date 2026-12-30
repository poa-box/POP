import json
from pathlib import Path
import subprocess
import tempfile
import unittest

from check_storage_layout import RETIRED, Layouts, compare, compatible, compiler, load_build


SOURCE = "src/Module.sol"
TARGET = (SOURCE, "Module")
SLOT_HELPER = """
library StorageSlot {
    struct AddressSlot { address value; }
    function getAddressSlot(bytes32 position) internal pure returns (AddressSlot storage s) {
        assembly { s.slot := position }
    }
}
"""


class StorageEncodingTest(unittest.TestCase):
    def test_append_only_root_and_fixed_stride(self):
        word = ("scalar", "inplace", 32, "uint256")
        old = ("struct", 32, (("counter", 0, 0, word),))
        appended = ("struct", 64, (*old[2], ("limit", 1, 0, word)))
        self.assertTrue(compatible(old, appended, append=True))
        self.assertFalse(compatible(old, appended))
        self.assertFalse(compatible(("array", "dynamic_array", 32, "", old),
                                    ("array", "dynamic_array", 32, "", appended)))


class StorageComparisonTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        try:
            cls.solc = compiler("0.8.33")
        except ValueError as exc:
            raise unittest.SkipTest(str(exc)) from exc
        cls.long_version = subprocess.check_output([cls.solc, "--version"], text=True).split("Version: ")[1].strip()

    def fixture(self, source, targets=frozenset({TARGET}), retired=RETIRED):
        sources = {SOURCE: {"content": "pragma solidity 0.8.33;\n" + source}}
        settings = {"outputSelection": {"*": {"*": ["storageLayout"], "": ["ast"]}}}
        data = {"language": "Solidity", "sources": sources, "settings": settings}
        result = subprocess.run(
            [self.solc, "--standard-json"], input=json.dumps(data), check=True, text=True, capture_output=True
        )
        output = json.loads(result.stdout)
        errors = [e["formattedMessage"] for e in output.get("errors", []) if e["severity"] == "error"]
        self.assertEqual(errors, [])
        with tempfile.TemporaryDirectory() as directory:
            Path(directory, "fixture.json").write_text(json.dumps({
                "input": data, "output": output, "solcVersion": "0.8.33", "solcLongVersion": self.long_version,
            }))
            return Layouts(load_build(directory, targets), targets, retired)

    def test_append_to_mapping_or_namespace_root(self):
        template = """
        contract Module {
            struct Item { uint128 amount; EXTRA }
            struct Root { mapping(uint => Item) items; uint256 counter; ROOT_EXTRA }
            function _root() private pure returns (Root storage s) { assembly { s.slot := 42 } }
            function counter() external view returns (uint256) { return _root().counter; }
        }
        """
        old = self.fixture(template.replace("ROOT_EXTRA", "").replace("EXTRA", ""))
        new = self.fixture(template.replace("ROOT_EXTRA", "uint256 budget;").replace("EXTRA", "uint128 limit;"))
        self.assertEqual(compare(old, new), [])

    def test_ordinary_array_stride_and_packing(self):
        template = "contract Module { struct Item { uint128 amount; EXTRA } Item[] private items; }"
        old = self.fixture(template.replace("EXTRA", "uint128 fee;"))
        packed = self.fixture(template.replace("EXTRA", "uint64 padding; uint64 fee;"))
        wider = self.fixture(template.replace("EXTRA", "uint128 fee; uint128 limit;"))
        self.assertTrue(compare(old, packed))
        self.assertTrue(compare(old, wider))
        fixed = self.fixture("contract Module { uint64[2] private items; }")
        same_size = self.fixture("contract Module { uint64[3] private items; }")
        self.assertTrue(compare(fixed, same_size))

    def test_resolved_slots_and_repeated_overloads(self):
        template = """
        contract Module {
            uint256 constant ANCHOR = ANCHOR_VALUE;
            struct Root { uint256 counter; }
            function _root(bool choose) private pure returns (Root storage s) {
                assembly { s.slot := ANCHOR }
                if (choose) { assembly { s.slot := OTHER } }
            }
            function _root() private pure returns (Root storage s) { assembly { s.slot := 51 } }
            function read(bool b) external view returns (uint256) { return _root(b).counter + _root().counter; }
        }
        """
        old = self.fixture(template.replace("ANCHOR_VALUE", "42").replace("OTHER", "42"))
        equivalent = self.fixture(template.replace("ANCHOR_VALUE", "40 + 2").replace("OTHER", "42"))
        changed = self.fixture(template.replace("ANCHOR_VALUE", "42").replace("OTHER", "43"))
        self.assertEqual(sum(map(len, old.accessors.values())), 3)
        self.assertEqual(compare(old, equivalent), [])
        self.assertTrue(compare(old, changed))

    def test_direct_storage_slot_access(self):
        template = SLOT_HELPER + """
        contract Module {
            function migrate() external view returns (address) {
                return StorageSlot.getAddressSlot(bytes32(uint256(SLOT))).value;
            }
        }
        """
        old = self.fixture(template.replace("SLOT", "2"))
        self.assertIn((TARGET, 2), old.roots)
        self.assertTrue(compare(old, self.fixture(template.replace("SLOT", "3"))))

    def test_append_cannot_overlap_an_adjacent_manual_root(self):
        template = SLOT_HELPER + """
        contract Module {
            struct Root { uint256 counter; EXTRA }
            function _root() private pure returns (Root storage s) { assembly { s.slot := 42 } }
            function read() external view returns (uint256, address) {
                return (_root().counter, StorageSlot.getAddressSlot(bytes32(uint256(43))).value);
            }
        }
        """
        old = self.fixture(template.replace("EXTRA", ""))
        new = self.fixture(template.replace("EXTRA", "uint256 limit;"))
        self.assertTrue(any("candidate manual roots overlap" in issue for issue in compare(old, new)))

    def test_unsupported_storage_operation_fails_closed(self):
        with self.assertRaisesRegex(ValueError, "unsupported storage access"):
            self.fixture("""
            contract Module {
                function read(uint position) external view returns (uint value) {
                    assembly { value := sload(position) }
                }
            }
            """)

    def test_retirement_requires_a_compatible_root_in_the_same_consumer(self):
        module = """
        contract Module {
            struct Root { FIELD }
            function _root() private pure returns (Root storage s) { assembly { s.slot := 42 } }
            function read() external view returns (uint128) { return READ; }
        }
        """
        legacy = """
        library Mirror {
            struct Root { uint128 counter; uint128 remaining; }
            function _root() private pure returns (Root storage s) { assembly { s.slot := 42 } }
            function read() internal view returns (uint128) { return _root().counter; }
        }
        """
        replaced = {(SOURCE, "Mirror", "_root"): (SOURCE, "Module", "_root")}
        old = self.fixture(legacy + module.replace("FIELD", "uint128 placeholder;").replace("READ", "Mirror.read()"))
        new = self.fixture(module.replace("FIELD", "uint128 counter; uint128 remaining;").replace("READ", "_root().counter"))
        wrong = self.fixture(module.replace("FIELD", "uint128 counter; uint64 remaining;").replace("READ", "_root().counter"))
        unreachable = self.fixture(module.replace("FIELD", "uint128 counter; uint128 remaining;").replace("READ", "0"))
        self.assertEqual(compare(old, new, replaced), [])
        self.assertTrue(compare(old, new))
        self.assertTrue(compare(old, wrong, replaced))
        self.assertTrue(compare(old, unreachable, replaced))
        other = self.fixture(
            module.replace("FIELD", "uint128 counter; uint128 remaining;").replace("READ", "0")
            + module.replace("contract Module", "contract Other")
            .replace("FIELD", "uint128 counter; uint128 remaining;").replace("READ", "_root().counter"),
            {TARGET, (SOURCE, "Other")},
        )
        wrong_consumer = {(SOURCE, "Mirror", "_root"): (SOURCE, "Other", "_root")}
        self.assertTrue(compare(old, other, wrong_consumer))

    def test_unused_historical_mirror_in_a_consumed_library_is_compared(self):
        retired = {(SOURCE, "Mirror", "_root"): (SOURCE, "Module", "_root")}
        library = """
        library Mirror {
            struct Root { uint256 counter; }
            function _root() private pure returns (Root storage s) { assembly { s.slot := 42 } }
            function ping() internal pure returns (uint256) { return 1; }
        }
        """
        module = """
        contract Module {
            struct Root { uint256 counter; }
            function _root() private pure returns (Root storage s) { assembly { s.slot := 42 } }
            function read() external view returns (uint256) { return READ; }
        }
        """
        old = self.fixture(library + module.replace("READ", "Mirror.ping()"), retired=retired)
        new = self.fixture(module.replace("READ", "_root().counter"), retired=retired)
        self.assertEqual(compare(old, new, retired), [])
        wrong = self.fixture(module.replace("42", "43").replace("READ", "_root().counter"), retired=retired)
        self.assertTrue(compare(old, wrong, retired))

    def test_baseline_mirrors_must_agree(self):
        layout = self.fixture("""
        library Mirror {
            struct Root { uint256 amount; }
            function read() internal view returns (uint256) {
                Root storage s;
                assembly { s.slot := 42 }
                return s.amount;
            }
        }
        contract Module {
            struct Root { uint128 amount; }
            function read() external view returns (uint256) {
                Root storage s;
                assembly { s.slot := 42 }
                return s.amount + Mirror.read();
            }
        }
        """)
        self.assertTrue(any("baseline storage mirrors differ" in issue for issue in compare(layout, layout)))


if __name__ == "__main__":
    unittest.main()
