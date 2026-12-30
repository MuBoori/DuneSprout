# Reporting security vulnerabilities

**Keep reports private.** Avoid issues, pull requests, discussions, public
forks and CI logs. Never include real credentials, customer data or key files.

## Where to report

- During private development, contact the repository owner through the
  existing private channel you use with the maintainer. Ask for a secure
  exchange method before sending sensitive details.
- At public launch, use **Security → Report a vulnerability** in the public
  repository once the button is available. Check the destination repository
  before submitting. If the button is missing, use a known private maintainer
  channel. If you have neither route, withhold details until one is available.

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

Once the destination is public, the owner must enable [GitHub private vulnerability
reporting](https://docs.github.com/en/code-security/how-tos/report-and-fix-vulnerabilities/configure-vulnerability-reporting/configure-for-a-repository)
on the destination repository and verify delivery and private replies with
a harmless test report before inviting submissions.
