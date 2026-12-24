// Reads, checks, describes and signs a batch of transactions. No terminal, file or network access:
// sign-batch.mjs does that. The batch files come from mainnet/scripts/py/tx_batch.py.
import { Transaction, dataLength, formatEther, formatUnits, getAddress, getCreateAddress, keccak256 } from "ethers";

export const CHAIN_ID = 1912;
/** 1912's base fee is near zero and miners take a tip of 1 gwei, so more than this is a mistake. */
export const MAX_GAS_PRICE_WEI = 10_000_000_000n;

const BATCH_FIELDS = ["chainId", "from", "transactions"];
const TX_FIELDS = ["data", "gas", "gasPrice", "label", "nonce", "to", "value"];

/** An error whose message is safe to show: it never contains key material. */
export class SignError extends Error {}

function requireFields(object, fields, what) {
  const found = object !== null && typeof object === "object" ? Object.keys(object).sort() : [];
  if (found.join() !== fields.join()) throw new SignError(`${what} must have exactly the fields ${fields.join(", ")}`);
}

function requireAddress(text, what) {
  try {
    if (getAddress(text) === text) return text;
  } catch {
    // reported below
  }
  throw new SignError(`${what} is not an EIP-55 checksummed address`);
}

function requireWei(text, what) {
  if (typeof text !== "string" || !/^[0-9]+$/.test(text)) throw new SignError(`${what} must be a decimal string in wei`);
  return BigInt(text);
}

function requireWhole(number, what) {
  if (!Number.isSafeInteger(number) || number < 0) throw new SignError(`${what} must be a whole number`);
  return number;
}

function readTransaction(entry, index) {
  const name = `transaction ${index + 1}`;
  requireFields(entry, TX_FIELDS, name);
  // The label is shown on the terminal: no control characters that could hide or rewrite a line.
  if (typeof entry.label !== "string" || !/^[\x20-\x7e]{1,80}$/.test(entry.label)) throw new SignError(`${name}: label must be 1 to 80 printable ASCII characters`);
  if (typeof entry.data !== "string" || !/^0x([0-9a-f]{2})*$/.test(entry.data)) throw new SignError(`${name}: data must be lowercase 0x hex`);
  if (entry.to === null && entry.data === "0x") throw new SignError(`${name}: a contract creation needs data`);
  const gasPrice = requireWei(entry.gasPrice, `${name}: gasPrice`);
  if (gasPrice > MAX_GAS_PRICE_WEI) {
    throw new SignError(`${name}: gas price ${formatUnits(gasPrice, "gwei")} gwei is above the cap of ${formatUnits(MAX_GAS_PRICE_WEI, "gwei")} gwei`);
  }
  const tx = Transaction.from({
    type: 0,
    chainId: CHAIN_ID,
    to: entry.to === null ? null : requireAddress(entry.to, `${name}: to`),
    value: requireWei(entry.value, `${name}: value`),
    nonce: requireWhole(entry.nonce, `${name}: nonce`),
    gasLimit: requireWhole(entry.gas, `${name}: gas`),
    gasPrice,
    data: entry.data,
  });
  return { label: entry.label, tx };
}

/** Parses a batch file's text. Throws a SignError on anything unexpected. */
export function readBatch(text) {
  let batch;
  try {
    batch = JSON.parse(text);
  } catch {
    throw new SignError("the batch file is not JSON");
  }
  requireFields(batch, BATCH_FIELDS, "the batch");
  if (batch.chainId !== CHAIN_ID) throw new SignError(`the batch is for chain ${batch.chainId}, not ${CHAIN_ID}`);
  const from = requireAddress(batch.from, "from");
  if (!Array.isArray(batch.transactions) || batch.transactions.length === 0) throw new SignError("the batch has no transactions");
  const items = batch.transactions.map(readTransaction);
  items.forEach(({ tx }, i) => {
    const expected = items[0].tx.nonce + i;
    if (tx.nonce !== expected) throw new SignError(`transaction ${i + 1} has nonce ${tx.nonce}, expected ${expected}: nonces must rise by 1`);
  });
  return { from, items };
}

const cmu = (wei) => `${wei} wei = ${formatEther(wei)} CMU`;

/** The lines a maintainer reviews before signing. */
export function describeBatch({ from, items }) {
  const lines = [`from ${from}, chain ${CHAIN_ID}, ${items.length} transaction(s)`];
  items.forEach(({ label, tx }, i) => {
    lines.push(
      "",
      `[${i + 1}/${items.length}] ${label}`,
      `  to         ${tx.to ?? `none: contract creation, new contract ${getCreateAddress({ from, nonce: tx.nonce })}`}`,
      `  value      ${cmu(tx.value)}`,
      `  nonce      ${tx.nonce}`,
      `  gas        ${tx.gasLimit}`,
      `  gas price  ${tx.gasPrice} wei = ${formatUnits(tx.gasPrice, "gwei")} gwei`,
      `  data hash  ${keccak256(tx.data)} (${dataLength(tx.data)} bytes)`,
    );
  });
  const sum = (pick) => items.reduce((total, { tx }) => total + pick(tx), 0n);
  lines.push("", `total value  ${cmu(sum((tx) => tx.value))}`, `maximum fee  ${cmu(sum((tx) => tx.gasLimit * tx.gasPrice))}`);
  return lines;
}

/** Signs every transaction and reads each result back. Refuses a wallet that is not the sender. */
export function signBatch({ from, items }, wallet) {
  if (wallet.address !== from) throw new SignError(`the key belongs to ${wallet.address}, not to the batch's sender ${from}`);
  return items.map(({ label, tx }) => {
    const signed = tx.clone();
    signed.signature = wallet.signingKey.sign(tx.unsignedHash);
    const check = Transaction.from(signed.serialized);
    if (check.from !== from || check.unsignedHash !== tx.unsignedHash) throw new SignError("self-check failed, nothing written");
    return { label, nonce: tx.nonce, hash: check.hash, raw: signed.serialized };
  });
}
