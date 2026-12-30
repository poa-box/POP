# Governance and accounting regression fixtures

## EntryPoint v0.7

`entrypoint-v07-runtime.hex` contains the deployed runtime returned by `eth_getCode` on Gnosis (chain 100) at `0x0000000071727De22E5E9d8BAf0edAc6f37da032`. Its Keccak-256 hash is `0x8db5ff695839d655407cc8490bb7a5d82337a86a6b39c3f0258aa6c3b582fc58`. The integration test verifies the hash before installing the code on the local test EVM. This fixture includes the deployment's immutable addresses. The tests exercise predeployed accounts.

The upstream EntryPoint source is licensed under GPL-3.0. [EntryPoint v0.7.0 source](https://github.com/eth-infinitism/account-abstraction/blob/v0.7.0/contracts/core/EntryPoint.sol) · [Upstream release and license](https://github.com/eth-infinitism/account-abstraction/tree/v0.7.0)

## PaymentManager predecessor

`legacy-payment-manager.hex` is the creation bytecode of the gross-only PaymentManager from commit `fa37b3e7341c9225bdc1ab6a9ba94ee41a876c8d`, compiled using that revision’s production Foundry profile. The round-trip test pins its Keccak-256 hash `0xd9b19e154306f998b91f52b88b637fbcd9bc8470a564943ac1a42d14c9125090`, initializes a beacon proxy with the predecessor, and exercises both upgrade directions.

## PaymasterHub predecessor

`legacy-paymaster.json` contains the original PaymasterHub creation bytecode and linked library runtimes built from its recorded source commit. The legacy migration test installs that code locally, funds a beacon proxy, seeds a historical deficit and verifies that the new ledger preserves creditor balances. The fixture records the test library addresses through the linked creation bytecode.
