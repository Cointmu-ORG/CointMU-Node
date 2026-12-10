# Pull Request

## Description

Provide a clear and concise description of the changes in this pull request and the
motivation behind them.

## Related Issues

Link any issues this pull request addresses (for example, `Closes #123`).

## Type of Change

- [ ] Bug fix (non-breaking change that fixes an issue)
- [ ] New feature (non-breaking change that adds functionality)
- [ ] Breaking change (changes a script's options, a config key, a published port or a file layout)
- [ ] Documentation update
- [ ] Build, CI, or tooling change

## Checklist

- [ ] I have described my changes clearly above.
- [ ] I have linked any related issues.
- [ ] `shellcheck --severity=warning` passes on every changed script.
- [ ] Host-specific values (IP addresses, LAN ranges, ports, host names) live in the untracked
      `kit.env`, `bootnodes.txt` or `devnet/config/host.env`, with a fake value in the matching
      `*.example` file.
- [ ] No secrets (nodekeys, private keys, mnemonics, JWT secrets, passwords, TLS keys), internal IP
      addresses or host names are committed, including in docs and this description.
- [ ] READMEs are updated if commands, options or published ports change.

## How It Was Tested

Commands run and their result (for example `--dry-run` output). Redact addresses and host names.

## Notes

Add any additional context for reviewers.
