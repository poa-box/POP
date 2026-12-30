#!/usr/bin/env node
/**
 * Settle USDC held by the payer on Base and report the outcome from the
 * settlement transaction. For a non-atomic bridge, deliver to the payer's
 * wallet and confirm the specific bridge transfer before running this script.
 *
 * Required: DEPLOYER_PRIVATE_KEY, CASHOUT_RELAY_ADDRESS, PAYEE_DETAILS_HASH
 * (from the ZKP2P curator), CASHOUT_AMOUNT (USDC units). Optional: BASE_RPC.
 */

import { createWalletClient, createPublicClient, http, keccak256, toBytes, parseUnits, formatUnits, parseAbi, parseEventLogs } from 'viem';
import { base } from 'viem/chains';
import { privateKeyToAccount } from 'viem/accounts';

const BASE_USDC = '0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913';
const ERC20_ABI = parseAbi([
  'function approve(address spender, uint256 amount) returns (bool)',
  'function balanceOf(address account) view returns (uint256)',
]);
const RELAY_ABI = parseAbi([
  'struct CashOutParams { address depositor; bytes32 paymentMethod; bytes32 payeeDetailsHash; bytes32 fiatCurrency; uint256 conversionRate; uint256 minIntentAmount; uint256 maxIntentAmount; }',
  'function usdc() view returns (address)',
  'function createFundedDeposit(uint256 amount, CashOutParams params) returns (bytes32 requestHash)',
  'event CashOutDeposited(address indexed depositor, bytes32 indexed requestHash, uint256 amount, bytes32 paymentMethod)',
  'event CashOutFailed(address indexed depositor, bytes32 indexed requestHash, uint256 amount, bytes reason)',
]);

function requiredEnv(name) {
  const value = process.env[name];
  if (!value) throw new Error(`Set ${name}`);
  return value;
}

async function confirmedReceipt(client, hash) {
  const receipt = await client.waitForTransactionReceipt({ hash });
  if (receipt.status !== 'success') throw new Error(`Transaction reverted: ${hash}`);
  return receipt;
}

async function main() {
  const key = requiredEnv('DEPLOYER_PRIVATE_KEY');
  const relay = requiredEnv('CASHOUT_RELAY_ADDRESS');
  const payeeDetailsHash = requiredEnv('PAYEE_DETAILS_HASH');
  const amount = parseUnits(requiredEnv('CASHOUT_AMOUNT'), 6);
  if (amount <= 0n) throw new Error('CASHOUT_AMOUNT must be positive');
  if (!/^0x[0-9a-f]{64}$/i.test(payeeDetailsHash)) throw new Error('PAYEE_DETAILS_HASH must be bytes32');

  const account = privateKeyToAccount(key.startsWith('0x') ? key : `0x${key}`);
  const transport = http(process.env.BASE_RPC || 'https://base.drpc.org');
  const client = createPublicClient({ chain: base, transport });
  const wallet = createWalletClient({ account, chain: base, transport });

  const relayToken = await client.readContract({ address: relay, abi: RELAY_ABI, functionName: 'usdc' });
  if (relayToken.toLowerCase() !== BASE_USDC.toLowerCase()) throw new Error('Relay token differs from Base USDC');
  const balance = await client.readContract({
    address: BASE_USDC, abi: ERC20_ABI, functionName: 'balanceOf', args: [account.address],
  });
  if (balance < amount) throw new Error('Insufficient USDC in payer wallet on Base');

  const params = {
    depositor: account.address,
    paymentMethod: keccak256(toBytes('venmo')),
    payeeDetailsHash,
    fiatCurrency: keccak256(toBytes('USD')),
    conversionRate: parseUnits('1', 18),
    minIntentAmount: amount,
    maxIntentAmount: amount,
  };
  const approval = await wallet.writeContract({
    address: BASE_USDC, abi: ERC20_ABI, functionName: 'approve', args: [relay, amount],
  });
  await confirmedReceipt(client, approval);

  const { request } = await client.simulateContract({
    account, address: relay, abi: RELAY_ABI, functionName: 'createFundedDeposit', args: [amount, params],
  });
  const hash = await wallet.writeContract(request);
  const receipt = await confirmedReceipt(client, hash);
  const events = parseEventLogs({
    abi: RELAY_ABI,
    logs: receipt.logs.filter(log => log.address.toLowerCase() === relay.toLowerCase()),
    eventName: ['CashOutDeposited', 'CashOutFailed'],
  });

  if (events.length !== 1 || events[0].args.depositor.toLowerCase() !== account.address.toLowerCase()
    || events[0].args.amount !== amount
    || (events[0].eventName === 'CashOutDeposited' && events[0].args.paymentMethod !== params.paymentMethod)) {
    throw new Error(`Unexpected settlement receipt: ${hash}`);
  }
  const [{ eventName, args }] = events;
  if (eventName === 'CashOutFailed') {
    throw new Error(`Settlement failed in ${hash}. Recover ${formatUnits(amount, 6)} USDC with recoverFailed(${args.requestHash}).`);
  }
  console.log(`Listed ${formatUnits(amount, 6)} USDC. Delivery ${args.requestHash}, transaction ${hash}.`);
}

main().catch(error => {
  console.error(error.message);
  process.exitCode = 1;
});
