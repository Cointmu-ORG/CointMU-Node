#!/usr/bin/env node
// Offline signer for a batch of 1912 transactions (migration plan 4.5 and 4.6). It runs on a
// maintainer's own machine with the network off, shows every transaction, asks for the private key
// on the terminal (hidden) and writes the signed transactions to a new file. It sends nothing.
// Usage: node sign-batch.mjs <batch.json> <output.signed.json>
// Setup, once, online: npm ci --ignore-scripts
import { createHash } from "node:crypto";
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import os from "node:os";
import { Wallet } from "ethers";
import { CHAIN_ID, SignError, describeBatch, readBatch, signBatch } from "./batch.mjs";

const CTRL_C = "\u0003";
const CTRL_D = "\u0004";
const BACKSPACE = ["\u007f", "\b"];
const OWNER_ONLY = 0o600;
const say = (text) => process.stderr.write(`${text}\n`);

function requireOffline() {
  const active = Object.entries(os.networkInterfaces())
    .filter(([, addresses]) => addresses.some((address) => !address.internal))
    .map(([name]) => name);
  if (active.length > 0) throw new SignError(`the network is on. Turn off these interfaces, then run it again: ${active.join(", ")}`);
}

/** Reads one line from the terminal; the input is shown only when `echo` is true. */
function ask(prompt, echo) {
  return new Promise((resolve, reject) => {
    const input = process.stdin;
    let line = "";
    const finish = (settle) => {
      input.off("data", onData);
      input.setRawMode(false);
      input.pause();
      process.stderr.write("\n");
      settle();
    };
    const onData = (chunk) => {
      for (const char of chunk) {
        if (char === "\r" || char === "\n") return finish(() => resolve(line));
        if (char === CTRL_C || char === CTRL_D) return finish(() => reject(new SignError("cancelled, nothing signed")));
        if (BACKSPACE.includes(char)) line = line.slice(0, -1);
        else {
          line += char;
          if (echo) process.stderr.write(char);
        }
      }
    };
    input.setEncoding("utf8");
    input.setRawMode(true);
    input.on("data", onData);
    input.resume();
    process.stderr.write(prompt);
  });
}

async function askWallet() {
  const key = (await ask("Private key (hidden): ", false)).trim();
  if (!/^(0x)?[0-9a-fA-F]{64}$/.test(key)) throw new SignError("that is not a private key (64 hex characters)");
  try {
    return new Wallet(key.startsWith("0x") ? key : `0x${key}`);
  } catch {
    throw new SignError("the private key is out of range"); // never pass on an error that may hold the key
  }
}

function readInput(path) {
  try {
    return readFileSync(path);
  } catch {
    throw new SignError(`cannot read ${path}`);
  }
}

async function main() {
  const [batchFile, outFile, ...rest] = process.argv.slice(2);
  if (!batchFile || !outFile || rest.length > 0) throw new SignError("usage: node sign-batch.mjs <batch.json> <output.signed.json>");
  const bytes = readInput(batchFile);
  const batch = readBatch(bytes.toString("utf8"));
  if (existsSync(outFile)) throw new SignError(`${outFile} exists already: it is not overwritten`);
  requireOffline();
  if (!process.stdin.isTTY) throw new SignError("run it in a terminal: the key is not read from a pipe or file");

  const batchSha256 = createHash("sha256").update(bytes).digest("hex");
  say(`batch ${batchFile}\nsha256 ${batchSha256}`);
  describeBatch(batch).forEach(say);
  say("\nCompare the sha256 and the data hashes with the output of the script that wrote the batch.");
  const wallet = await askWallet();
  if (wallet.address !== batch.from) throw new SignError(`the key belongs to ${wallet.address}, not to the batch's sender ${batch.from}`);
  const phrase = `sign ${batch.items.length}`;
  if ((await ask(`Sign all ${batch.items.length}? Type "${phrase}": `, true)).trim() !== phrase) throw new SignError("not confirmed, nothing signed");

  const transactions = signBatch(batch, wallet);
  const output = { chainId: CHAIN_ID, from: batch.from, batchSha256, transactions };
  writeFileSync(outFile, `${JSON.stringify(output, null, 2)}\n`, { mode: OWNER_ONLY, flag: "wx" });
  say(`Signed, NOT sent: ${transactions.length} transaction(s) in ${outFile}`);
  transactions.forEach(({ nonce, hash }) => say(`  nonce ${nonce}  ${hash}`));
}

main().catch((error) => {
  say(`error: ${error instanceof SignError ? error.message : "unexpected failure, no signed file was completed"}`);
  process.exitCode = 1;
});
