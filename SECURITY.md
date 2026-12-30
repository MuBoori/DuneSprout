# Reporting security vulnerabilities

**Keep reports private.** Avoid issues, pull requests, discussions, public
forks and CI logs. Never include real credentials, customer data or key files.

## Where to report

Use **Security → Report a vulnerability** in
[MuBoori/DuneSprout](https://github.com/MuBoori/DuneSprout/security) when
the private reporting button is available. Verify the repository name
before submitting. If the button is missing, use a known private maintainer
channel and ask for a secure way to exchange details. If neither route is
available, withhold details until one is available.

## What to include

Give the affected commit or version, component, platform, expected and
observed behavior and likely impact. Include the smallest safe reproduction
using synthetic data in an isolated environment you control. Describe any
workaround. Stop testing if you encounter other people's data.

## Scope and response

The current development branch accepts security reports. There are no
supported production versions or promised backports. For current limitations,
see [security status](docs/security-status.md) and the [release plan](docs/release-plan.md).

The repository owner coordinates triage. Maintainers should acknowledge
privately, confirm scope, arrange a fix and regression test, then coordinate
disclosure and credit with the reporter. Request consent before naming a
reporter. No response or patch deadline is guaranteed.

The owner must enable [GitHub private vulnerability
reporting](https://docs.github.com/en/code-security/how-tos/report-and-fix-vulnerabilities/configure-vulnerability-reporting/configure-for-a-repository)
on the destination repository and verify delivery and private replies with
a harmless test report before inviting submissions.
