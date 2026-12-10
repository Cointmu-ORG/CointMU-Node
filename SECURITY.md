# Security policy

## Status

This repo holds operator scripts, not a client: a kit that sets up geth full nodes and miners for
CointMU chain 1912, and a throwaway proof-of-stake devnet (chain 19129) for UI and app testing.
Neither is audited. The devnet is **not** production and must never hold real value.

## Reporting a vulnerability

Report vulnerabilities privately through GitHub private vulnerability reporting:

1. Open the repo's **Security** tab.
2. Choose **Report a vulnerability**
   ([direct link](https://github.com/Cointmu-ORG/CointMU-Node/security/advisories/new)).
3. Describe the issue, the affected file, and how to reproduce it.

Do not open a public issue, pull request or discussion for a vulnerability.

The maintainers aim to acknowledge a report within 7 days. Fixes are coordinated in a private
security advisory and published once a fix is available.

## Scope

- The node kit: `scripts/`, `templates/` (key handling, file permissions, exposed RPC and ports).
- The devnet: `devnet/` (compose services, the beacon read-only proxy, the firewall script,
  secret handling).
- The CI workflows in `.github/workflows/`.

Out of scope: vulnerabilities in geth, Lighthouse, Nimbus, nginx or other upstream software
(report those upstream), and the state of any running node or devnet.

## Secrets

Never commit or paste nodekeys, private keys, mnemonics, JWT secrets, keystore passwords or TLS
keys. Host-specific values (addresses, ports, ranges) go in the untracked `kit.env`,
`bootnodes.txt` and `devnet/config/host.env`, never in tracked files.
