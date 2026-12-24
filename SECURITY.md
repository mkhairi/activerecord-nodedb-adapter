# Security Policy

## Supported Versions

This gem is alpha software. Do not use it in production.

Only the latest `0.1.0.alpha.N` release gets security fixes. Older alpha
releases get none. Upgrade to the latest release to get a fix. The "Security"
sections of [CHANGELOG.md](CHANGELOG.md) list the security fixes of each
release.

## Reporting a Vulnerability

Do not open a public issue for a vulnerability.

Report it in private on GitHub: open the
[Security tab](https://github.com/mkhairi/activerecord-nodedb-adapter/security)
of this repository and choose "Report a vulnerability". Include:

- the versions of the gem, Rails and NodeDB
- the steps or the code that show the vulnerability
- what an attacker can read, change or stop

Use disposable data in the report, not real data or credentials.

A fix ships in a new alpha release, with an entry under "Security" in the
changelog.

This gem is an independent client. Report a vulnerability in the NodeDB server
to the NodeDB project, not here.
