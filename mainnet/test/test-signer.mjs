// Tests of mainnet/offline-sign with a random key made for each run (localhost only; no transaction
// is sent). Needs `npm ci --ignore-scripts` in mainnet/offline-sign, python3 and script (util-linux).
// Run: node --test mainnet/test/test-signer.mjs
import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import { existsSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { createRequire } from "node:module";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { after, test } from "node:test";
import { fileURLToPath } from "node:url";
import { SignError, describeBatch, readBatch, signBatch } from "../offline-sign/batch.mjs";

const here = dirname(fileURLToPath(import.meta.url));
const signer = join(here, "../offline-sign/sign-batch.mjs");
const { Transaction, Wallet, getCreateAddress, keccak256 } = createRequire(signer)("ethers");
const CONTRACT = "0x4242424242424242424242424242424242424242";
const wallet = new Wallet(Wallet.createRandom().privateKey);
const work = mkdtempSync(join(tmpdir(), "signer-"));
after(() => rmSync(work, { recursive: true }));

/** Runs tx_batch.py, the script that writes the real batches. */
function writeBatch(name, command, ...args) {
  const file = join(work, `${name}.batch.json`);
  const text = execFileSync("python3", ["-I", join(here, "../scripts/py/tx_batch.py"), command, "--from", wallet.address,
    "--nonce", "1", "--gas", "200000", "--gas-price", "3000000000", "--out", file, ...args], { encoding: "utf8" });
  return { file, text };
}
writeFileSync(join(work, "none.txt"), "");
const deposits = writeBatch("deposits", "deposits", "--contract", CONTRACT, "--done", join(work, "none.txt"),
  join(here, "fixtures/lighthouse-hoodi-0x01-deposits.json"));
const creation = writeBatch("creation", "deposit-contract", join(here, "../contracts/deposit-contract.json"));

/** Runs the signer. On a terminal (script's pty) it answers each prompt; the network looks as given. */
function runSigner({ batch, out, interfaces, answers }) {
  const preload = join(work, `net-${interfaces.join("-")}.mjs`);
  const fake = Object.fromEntries(interfaces.map((name) => [name, [{ address: "192.0.2.1", internal: name === "lo" }]]));
  writeFileSync(preload, `import os from "node:os"; import { syncBuiltinESMExports } from "node:module";
os.networkInterfaces = () => (${JSON.stringify(fake)}); syncBuiltinESMExports();`);
  const command = [process.execPath, "--import", preload, signer, batch, out];
  const child = answers ? spawn("script", ["-qefc", command.map((part) => `'${part}'`).join(" "), "/dev/null"])
    : spawn(command[0], command.slice(1), { stdio: ["ignore", "pipe", "pipe"] });
  const waiting = answers ? [...answers] : [];
  let text = "";
  const read = (chunk) => {
    text += chunk;
    if (waiting.length > 0 && text.includes(waiting[0].prompt)) child.stdin.write(`${waiting.shift().reply}\r`);
  };
  child.stdout.on("data", read);
  child.stderr.on("data", read);
  return new Promise((resolve) => child.on("close", (code) => resolve({ code, text })));
}
const answers = (key, phrase) => [{ prompt: "Private key (hidden): ", reply: key }, { prompt: "Type \"", reply: phrase }];

test("shows to, value, nonce, gas and the same data hash as the script that wrote the batch", () => {
  const shown = describeBatch(readBatch(readFileSync(deposits.file, "utf8"))).join("\n");
  const { transactions } = JSON.parse(readFileSync(deposits.file, "utf8"));
  for (const tx of transactions) {
    assert.ok(shown.includes(keccak256(tx.data)) && deposits.text.includes(keccak256(tx.data)));
    assert.match(shown, new RegExp(`to +${CONTRACT}\n +value +32000000000000000000 wei = 32.0 CMU\n +nonce +${tx.nonce}\n +gas +200000`));
  }
  assert.match(shown, /total value {2}64000000000000000000 wei/);
});

test("shows the address of a new contract, as the script does", () => {
  const address = getCreateAddress({ from: wallet.address, nonce: 1 });
  assert.ok(describeBatch(readBatch(readFileSync(creation.file, "utf8"))).join("\n").includes(address));
  assert.ok(creation.text.includes(address));
});

test("signs exactly the reviewed transactions for chain 1912", () => {
  const batch = JSON.parse(readFileSync(deposits.file, "utf8"));
  signBatch(readBatch(JSON.stringify(batch)), wallet).forEach(({ raw, hash }, i) => {
    const tx = Transaction.from(raw);
    const want = batch.transactions[i];
    assert.deepEqual([tx.from, tx.to, tx.value, tx.nonce, tx.gasLimit, tx.gasPrice, tx.data, tx.chainId, tx.type, tx.hash],
      [wallet.address, want.to, BigInt(want.value), want.nonce, BigInt(want.gas), BigInt(want.gasPrice), want.data, 1912n, 0, hash]);
  });
});

test("refuses a bad batch", () => {
  const cases = [
    [(b) => { b.chainId = 1; }, /chain 1, not 1912/],
    [(b) => { b.transactions[1].nonce += 1; }, /nonces must rise by 1/],
    [(b) => { b.transactions[0].gasPrice = "10000000001"; }, /above the cap of 10\.0 gwei/],
    [(b) => { b.transactions[0].to = wallet.address.toLowerCase(); }, /not an EIP-55/],
    [(b) => { b.transactions[0].to = null; b.transactions[0].data = "0x"; }, /creation needs data/],
    [(b) => { b.transactions[0].extra = 1; }, /exactly the fields/],
    [(b) => { b.transactions[0].label = "a\u001b[2K"; }, /printable ASCII/],
    [(b) => { b.transactions = []; }, /no transactions/],
  ];
  for (const [change, message] of cases) {
    const batch = JSON.parse(readFileSync(deposits.file, "utf8"));
    change(batch);
    assert.throws(() => readBatch(JSON.stringify(batch)), (error) => error instanceof SignError && message.test(error.message));
  }
});

test("refuses while the network is on and names the interfaces", async () => {
  const { code, text } = await runSigner({ batch: deposits.file, out: join(work, "a.signed.json"), interfaces: ["lo", "wlan0", "tun0"] });
  assert.equal(code, 1);
  assert.match(text, /Turn off these interfaces, then run it again: wlan0, tun0\n/);
});

test("refuses a key that does not come from a terminal", async () => {
  const { code, text } = await runSigner({ batch: deposits.file, out: join(work, "a.signed.json"), interfaces: ["lo"] });
  assert.equal(code, 1);
  assert.match(text, /run it in a terminal/);
});

test("on a terminal: signs into a new 0600 file and never shows the key", async () => {
  const out = join(work, "good.signed.json");
  const run = { batch: deposits.file, out, interfaces: ["lo"], answers: answers(wallet.privateKey, "sign 2") };
  const { code, text } = await runSigner(run);
  assert.equal(code, 0, "signer failed");
  assert.match(text, /Signed, NOT sent: 2 transaction/);
  const written = readFileSync(out, "utf8");
  // Booleans, so a failure does not print the key.
  assert.equal((text + written).toLowerCase().includes(wallet.privateKey.slice(2)), false, "the key was shown or written");
  assert.equal(statSync(out).mode & 0o777, 0o600);
  assert.ok(deposits.text.includes(JSON.parse(written).batchSha256));
  const again = await runSigner(run);
  assert.equal(again.code, 1);
  assert.match(again.text, /exists already/);
});

test("on a terminal: writes nothing for another key or without the exact confirmation", async () => {
  const out = join(work, "refused.signed.json");
  const other = await runSigner({ batch: deposits.file, out, interfaces: ["lo"], answers: answers(Wallet.createRandom().privateKey, "sign 2") });
  assert.match(other.text, /not to the batch's sender/);
  const unconfirmed = await runSigner({ batch: deposits.file, out, interfaces: ["lo"], answers: answers(wallet.privateKey, "yes") });
  assert.match(unconfirmed.text, /not confirmed, nothing signed/);
  assert.deepEqual([other.code, unconfirmed.code, existsSync(out)], [1, 1, false]);
});
