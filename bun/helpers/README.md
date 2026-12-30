Native JavaScript helpers
-------------------------

This directory contains the JavaScript helpers used by the bun ecosystem. The
Ruby code calls them via `run.js`, passing arguments on stdin and reading JSON
from stdout.

The only function exposed is `npm:vulnerabilityAuditor`
(`lib/npm/vulnerability-auditor.js`), used by
`Dependabot::Bun::UpdateChecker::VulnerabilityAuditor`. It requires an npm
lockfile (`package-lock.json` or `npm-shrinkwrap.json`) and cannot audit
`bun.lock`.
