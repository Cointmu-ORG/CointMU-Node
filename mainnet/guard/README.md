# Keyless-sender guard for chain 1912

Read-only watch on the four keyless deployer accounts of the EIP-4788, EIP-2935, EIP-7002 and
EIP-7251 system contracts, from now until the 1912 freeze (migration plan
`docs/superpowers/plans/2026-12-16-mainnet-pos-migration.md`, section 4.5.1).

Why: the presigned deploy transactions are public. 1912 still runs London rules, and their init
code uses `PUSH0`. So if anyone funds one of these accounts with 0.25 CMU and broadcasts its
transaction, the creation fails, nonce 0 is spent, and the contract address is lost on 1912 for
good. Without the 7002 and 7251 contracts, Prague cannot activate.

The guard sends no transaction. Per account it reads the balance, the nonce (latest and pending)
and the code at the contract address, through any 1912 RPC that answers `eth_chainId` `0x778`.

| Level | Exit | Meaning | Posted |
|---|---|---|---|
| OK | 0 | nothing funded, nonce 0 (or the contract is deployed) | daily report; "resolved" after an alert |
| WARN | 1 | funded below 0.25 CMU: the deploy cannot pay its gas yet | when it appears or changes; daily |
| CRITICAL | 2 | funded with ≥ 0.25 CMU, or a deploy transaction is pending | within 5 minutes, again every hour |
| LOST | 3 | nonce spent, no code at the contract address | within 5 minutes, again every hour |
| ERROR | 4 | no configured RPC answers as chain 1912 | after 1 hour, again every hour; daily |

What the maintainers do at each level is in the plan, section 4.5.1.

## Files

| File | Use |
|---|---|
| `guard-keyless.sh` | The check. `--no-post` for a manual run, `--daily` for the daily report |
| `guard.env.example` | Config template: `RPC_URLS`, optional `WEBHOOK_FILE`, `STATE_DIR` |
| `cointmu-guard-keyless.cron` | Every 5 minutes plus a daily report at 06:00, as user `cointmu-guard` |
| `test/test-guard-keyless.sh` | Tests against a fake RPC on localhost (`bash`, `curl`, `python3`); run in CI |

## Install on the telemetry VM (maintainers, with sudo)

```bash
sudo useradd --system --no-create-home --shell /usr/sbin/nologin cointmu-guard
sudo install -d -m 755 /opt/cointmu-guard
sudo install -m 755 mainnet/guard/guard-keyless.sh /opt/cointmu-guard/
sudo install -d -m 750 -g cointmu-guard /etc/cointmu-guard
sudo install -m 640 -g cointmu-guard mainnet/guard/guard.env.example /etc/cointmu-guard/guard.env
sudoedit /etc/cointmu-guard/guard.env        # real RPC_URLS: at least two 1912 servers
# Webhook of the Discord telemetry channel, never printed or committed:
sudo install -m 600 -o cointmu-guard /dev/null /etc/cointmu-guard/discord-webhook-url
sudoedit /etc/cointmu-guard/discord-webhook-url
sudo install -d -m 700 -o cointmu-guard /var/lib/cointmu-guard-keyless
```

Uncomment `WEBHOOK_FILE` in `guard.env`. Then check by hand. Expected: exit 0, all four accounts
`OK`:

```bash
sudo -u cointmu-guard /opt/cointmu-guard/guard-keyless.sh --no-post; echo "exit $?"
sudo -u cointmu-guard /opt/cointmu-guard/guard-keyless.sh --daily    # posts one report
sudo install -m 644 mainnet/guard/cointmu-guard-keyless.cron /etc/cron.d/cointmu-guard-keyless
```

Logs: `journalctl -t cointmu-guard-keyless`.

## Remove at the freeze

At freeze step 1, run it once more by hand, then delete `/etc/cron.d/cointmu-guard-keyless`. From
the relaunch on, the deployer funds these accounts on purpose, and the guard would report that as
CRITICAL.
