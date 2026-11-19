# Rules of engagement — <job name> (<date>)

Ordered by: <who authorized it, in their words>. Purpose: <why>.

## In scope (only these)
<hosts, URLs, repositories, environments>

## Out of scope (do not touch)
<other teams' services on shared hosts, production, third-party systems, named users' data>

## Method
- Accounts: <where the test accounts are; never print values>. New accounts are prefixed `<prefix>`.
- Data you create is prefixed `<tag>` and left disabled, not deleted.
- At most <N> requests per second. Stop if the service slows down. No denial-of-service testing.
- At most <N> password attempts per account. No credential lists.
- Minimum proof only: no shells, persistence, pivoting, bulk reads, or changes to data you did not create.
- Do not run public exploit code for unpatched vulnerabilities. Confirm reachability from configuration.
- No new scanner installs without PL approval.
- Server access is read-only: <allowed commands>. Never print secret values.
- Mask secrets, tokens and personal data in all output.

## Reporting
Each tester writes `<path>/<name>-report.md`: summary by severity → findings (title, severity, location, reproduction with secrets masked, impact, fix direction) → what held → what was not tested. Mark each claim as confirmed on target, code only, or assumption.
