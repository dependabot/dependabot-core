Native JavaScript helpers
-------------------------

This directory contains the JavaScript helpers used by the bun ecosystem. The
Ruby code calls them via `run.js`, passing arguments on stdin and reading JSON
from stdout.

Two functions are exposed:

- `npm:vulnerabilityAuditor` (`lib/npm/vulnerability-auditor.js`), used by
  `Dependabot::Bun::UpdateChecker::VulnerabilityAuditor`
- `yarn:findConflictingDependencies`
  (`lib/yarn/conflicting-dependency-parser.js`), used by
  `Dependabot::Bun::UpdateChecker::ConflictingDependencyResolver`

## Testing

When working on these helpers, it's convenient to write some high level tests in
JavaScript to make it easier to debug the code.

You can run the tests from this directory with:

```
npm test -- path/to/test.js
```

### Debugging

In order to run an interactive debugger:

- `node --inspect-brk node_modules/.bin/jest --runInBand path/to/test/test.js`
- In Chrome, navigate to `chrome://inspect`
- Click `Open dedicated DevTools for Node`
- You'll now be able to interactively debug using the Chrome dev tools.
