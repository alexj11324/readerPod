# Discover recovery change analysis

The Jev requirement maps to T026 and T027. The independent access check maps to T028. The verification plan covers duplicate costs, ambiguous access and regressions under T029. ADR-0011 and the public catalog contract retain the distinction between paid extraction and public reading rights. No client API or source activation change is needed.

### FR-015
D1 covers historical candidates and provenance. D2 covers new and recurring inventory, retry and status. D3 isolates authorized scheduled recovery from search, settings and personal imports. D4 covers promotion and retraction. Both cohorts require live tests. The revised operating authority supersedes the prior restriction to manually selected Firecrawl work.
