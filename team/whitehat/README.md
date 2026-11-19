# White-hat team

Added 2026-11-19. Three testers who attack the team's own environments before an outside test does.

| Name | Area |
|---|---|
| Gaon (가온) | Web application and API: access control, object-level authorization, injection, server-side request forgery, secrets in responses |
| Nuri (누리) | Authentication and sessions, messenger access control, approval cards, service hooks, UI injection |
| Dasom (다솜) | Server exposure surface: published ports, front-door bypass, data stores, proxy and TLS configuration, container settings |

- Role definition: [`team/roles/pentester.md`](../roles/pentester.md)
- Rules of engagement template: [`RULES-OF-ENGAGEMENT.template.md`](RULES-OF-ENGAGEMENT.template.md). The PL fills one per job (targets, exclusions, accounts, limits). A filled copy that names real hosts stays out of this public repository.
- Reference persona: [`third_party/security-penetration-tester.md`](third_party/security-penetration-tester.md) from msitarzewski/agency-agents (MIT). See [`third_party/NOTICE.md`](third_party/NOTICE.md).
- The security reviewer reads diffs before merge. The white-hat team tests what is deployed. Findings go to the PL, who assigns fixes to the owning developer and a re-test to the tester.

## Running a job
1. The PL writes the rules of engagement and a brief per tester (scope, accounts, source checkouts to read, report path).
2. Testers work in parallel on separate areas and each writes a report.
3. The PL triages each finding: fix now, accept, or out of scope. Fixes follow the normal brief → review → deploy path.
4. The tester who found an issue re-tests it after the fix is deployed.
