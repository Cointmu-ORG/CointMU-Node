---
name: "Bug report"
about: "Report a problem in the node kit or the devnet (not a security vulnerability)"
title: "[Bug]: "
labels: "bug"
assignees: ""
---

<!--
Security vulnerabilities must NOT be reported here. Use private vulnerability reporting instead:
https://github.com/Cointmu-ORG/CointMU-Node/security/advisories/new (see SECURITY.md).
-->

## Describe the Bug

A clear and concise description of what the bug is.

## Affected Files

For example `scripts/new-node.sh` or `devnet/compose.yaml`.

## Steps to Reproduce

1. Check out commit '...'
2. Run '...' (for example `scripts/new-node.sh --role node ... --dry-run`)
3. See the error

## Expected Behavior

A clear and concise description of what you expected to happen.

## Actual Behavior

A clear and concise description of what actually happened. Include any error messages.

## Logs

If applicable, paste relevant output.
Remove nodekeys, private keys, mnemonics, JWT secrets, passwords, and your own IP addresses and
host names before posting.

## Environment

- Commit or tag: [e.g. a1b2c3d]
- geth / Lighthouse / Nimbus version: [e.g. geth 1.10.26]
- Docker and Compose version (devnet only): [e.g. 29.1.3 / 2.40.3]
- Operating system: [e.g. Ubuntu 24.04]

## Additional Context

Add any other context about the problem here.
