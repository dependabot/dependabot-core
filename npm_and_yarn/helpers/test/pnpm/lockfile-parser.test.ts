import { parseLockfile } from "../../lib/pnpm/index.js";
import * as dependencyPath from "@pnpm/dependency-path";
import semver from "semver";
import fs from "fs";
import os from "os";
import path from "path";

describe("generates an updated pnpm lock for the original file", () => {
  let tempDir: string;
  beforeEach(() => {
    tempDir = fs.mkdtempSync(os.tmpdir() + path.sep);
  });
  afterEach(() => fs.rm(tempDir, { recursive: true }, () => {}));

  function copyDependencies(
    sourceDir: string,
    destDir: string,
    transform: (content: string) => string = (content) => content
  ) {
    const srcPnpmYaml = path.join(
      __dirname,
      `fixtures/parser/${sourceDir}/pnpm-lock.yaml`
    );
    const content = fs.readFileSync(srcPnpmYaml, "utf8");
    fs.writeFileSync(`${destDir}/pnpm-lock.yaml`, transform(content), "utf8");
  }

  it("that contains duplicate dependencies", async () => {
    copyDependencies("no_lockfile_change", tempDir);
    const result = await parseLockfile(tempDir);

    expect(result.length).toEqual(398);
  });

  it("that uses the v13 lockfile format", async () => {
    fs.writeFileSync(
      path.join(tempDir, "pnpm-lock.yaml"),
      `{
  "lockfileVersion": "13.0",
  "projects": {
    ".": {
      "dependencies": {
        "is-number": "7.0.0",
      },
    },
  },
  "packages": {
    "is-number@7.0.0": {
      "integrity": "sha512-41Cifkg6e8TylSpdtTpeLVMqvSBEVzTttHvERD741+pnZ8ANv0004MRL43QKPDlK9cGvNp6NZWZUBlbGXYxxng==",
      "engines": {"node": ">=0.12.0"},
    },
  },
}`,
      "utf8"
    );
    const result = await parseLockfile(tempDir);

    expect(result).toEqual([
      {
        name: "is-number",
        version: "7.0.0",
        resolved: undefined,
        dev: false,
        specifiers: ["7.0.0"],
        aliased: false,
      },
    ]);
  });

  it("that normalizes ranged and aliased v13 project entries", async () => {
    fs.writeFileSync(
      path.join(tempDir, "pnpm-lock.yaml"),
      `{
  "lockfileVersion": "13.0",
  "projects": {
    ".": {
      "dependencies": {
        "is-number": {"specifier": "^7.0.0", "version": "7.0.0"},
        "my-number": {"specifier": "npm:is-number@^7.0.0", "version": "7.0.0"}
      },
      "devDependencies": {
        "only-dev": {"specifier": "^1.0.0", "version": "1.0.0"}
      }
    }
  },
  "packages": {
    "is-number@7.0.0": {
      "integrity": "sha512-v13",
      "dependencies": {}
    },
    "only-dev@1.0.0": {
      "integrity": "sha512-v13-dev"
    }
  }
}`,
      "utf8"
    );
    const result = await parseLockfile(tempDir);

    expect(result).toEqual(
      expect.arrayContaining([
        expect.objectContaining({
          name: "is-number",
          version: "7.0.0",
          dev: false,
          specifiers: expect.arrayContaining([
            "^7.0.0",
            "npm:is-number@^7.0.0",
          ]),
        }),
        expect.objectContaining({
          name: "only-dev",
          version: "1.0.0",
          dev: true,
        }),
      ])
    );
  });

  it("only assigns v13 project specifiers to their package and resolved version", async () => {
    fs.writeFileSync(
      path.join(tempDir, "pnpm-lock.yaml"),
      `{
  "lockfileVersion": "13.0",
  "projects": {
    ".": {
      "dependencies": {
        "chalk": {"specifier": "1.0.0", "version": "1.0.0"},
        "unrelated": {"specifier": "2.0.0", "version": "2.0.0"},
        "only-exact": {"specifier": "3.0.0"}
      }
    }
  },
  "packages": {
    "chalk@1.0.0": {},
    "chalk@2.0.0": {},
    "unrelated@2.0.0": {},
    "only-exact@3.0.0": {},
    "only-exact@4.0.0": {}
  }
}`,
      "utf8"
    );
    const result = await parseLockfile(tempDir);

    expect(result).toEqual(
      expect.arrayContaining([
        expect.objectContaining({
          name: "chalk",
          version: "1.0.0",
          specifiers: ["1.0.0"],
        }),
        expect.objectContaining({
          name: "chalk",
          version: "2.0.0",
          specifiers: [],
        }),
        expect.objectContaining({
          name: "unrelated",
          version: "2.0.0",
          specifiers: ["2.0.0"],
        }),
        expect.objectContaining({
          name: "only-exact",
          version: "3.0.0",
          specifiers: ["3.0.0"],
        }),
        expect.objectContaining({
          name: "only-exact",
          version: "4.0.0",
          specifiers: [],
        }),
      ])
    );
  });

  it("traverses v13 file references from dev projects", async () => {
    fs.writeFileSync(
      path.join(tempDir, "pnpm-lock.yaml"),
      `{
  "lockfileVersion": "13.0",
  "projects": {
    ".": {
      "devDependencies": {
        "local-file": {"specifier": "file:packages/local-file"}
      }
    }
  },
  "packages": {
    "local-file@file:packages/local-file": {
      "dependencies": {"file-child": "1.0.0"}
    },
    "file-child@1.0.0": {}
  }
}`,
      "utf8"
    );
    const result = await parseLockfile(tempDir);

    expect(result).toEqual(
      expect.arrayContaining([
        expect.objectContaining({
          name: "local-file",
          version: "file:packages/local-file",
          dev: true,
        }),
        expect.objectContaining({
          name: "file-child",
          version: "1.0.0",
          dev: true,
        }),
      ])
    );
  });

  it("normalizes each project dependency once in a large workspace", async () => {
    const packageCount = 30;
    const projectCount = 40;
    const packages = Object.fromEntries(
      Array.from({ length: packageCount }, (_, index) => [
        `pkg-${index}@1.0.0`,
        index + 1 < packageCount
          ? { dependencies: { [`pkg-${index + 1}`]: "1.0.0" } }
          : {},
      ])
    );
    const projects = Object.fromEntries(
      Array.from({ length: projectCount }, (_, index) => [
        `packages/project-${index}`,
        { devDependencies: { "pkg-0": "1.0.0" } },
      ])
    );
    fs.writeFileSync(
      path.join(tempDir, "pnpm-lock.yaml"),
      JSON.stringify({ lockfileVersion: "13.0", projects, packages }),
      "utf8"
    );

    const parseDependencyPath = jest.spyOn(dependencyPath, "parse");
    const validateVersion = jest.spyOn(semver, "valid");
    try {
      await parseLockfile(tempDir);
      expect(parseDependencyPath.mock.calls.length).toBeLessThan(200);
      expect(validateVersion.mock.calls.length).toBeLessThan(300);
    } finally {
      parseDependencyPath.mockRestore();
      validateVersion.mockRestore();
    }
  });

  it("traverses aliased v13 project roots using the target package name", async () => {
    fs.writeFileSync(
      path.join(tempDir, "pnpm-lock.yaml"),
      `{
  "lockfileVersion": "13.0",
  "projects": {
    ".": {
      "devDependencies": {
        "tool": {
          "specifier": "npm:eslint@9.0.0",
          "version": "eslint@9.0.0"
        }
      }
    }
  },
  "packages": {
    "eslint@9.0.0": {
      "dependencies": {"debug": "4.0.0"}
    },
    "debug@4.0.0": {}
  }
}`,
      "utf8"
    );
    const result = await parseLockfile(tempDir);

    expect(result).toEqual(
      expect.arrayContaining([
        expect.objectContaining({
          name: "eslint",
          version: "9.0.0",
          dev: true,
        }),
        expect.objectContaining({
          name: "debug",
          version: "4.0.0",
          dev: true,
        }),
      ])
    );
  });

  it("only marks a v13 package aliased when its matching references are aliases", async () => {
    fs.writeFileSync(
      path.join(tempDir, "pnpm-lock.yaml"),
      `{
  "lockfileVersion": "13.0",
  "projects": {
    ".": {
      "dependencies": {
        "eslint": {"specifier": "^9.0.0", "version": "9.0.0"},
        "tool": {"specifier": "npm:eslint@^9.0.0", "version": "eslint@9.0.0"}
      }
    }
  },
  "packages": {
    "eslint@8.0.0": {},
    "eslint@9.0.0": {}
  }
}`,
      "utf8"
    );
    const result = await parseLockfile(tempDir);

    expect(result).toEqual(
      expect.arrayContaining([
        expect.objectContaining({
          name: "eslint",
          version: "9.0.0",
          aliased: false,
          specifiers: ["^9.0.0", "npm:eslint@^9.0.0"],
        }),
        expect.objectContaining({
          name: "eslint",
          version: "8.0.0",
          aliased: false,
          specifiers: [],
        }),
      ])
    );
  });

  it("that contains only dev dependencies but no (prod) dependencies", async () => {
    copyDependencies("only_dev_dependencies", tempDir);
    const result = await parseLockfile(tempDir);

    expect(result).toEqual([
      {
        name: "etag",
        version: "1.8.0",
        resolved: undefined,
        dev: true,
        specifiers: ["^1.0.0"],
        aliased: false,
      },
    ]);
  });

  it("that contains dependencies which locked to versions with peer disambiguation suffix", async () => {
    copyDependencies("peer_disambiguation", tempDir);
    const result = await parseLockfile(tempDir);

    expect(result.length).toEqual(122);
  });

  it("that contains an environment lockfile document", async () => {
    copyDependencies("multi_document", tempDir);
    const result = await parseLockfile(tempDir);

    expect(result).toEqual([
      {
        name: "etag",
        version: "1.8.0",
        resolved: undefined,
        dev: false,
        specifiers: ["^1.0.0"],
        aliased: false,
      },
    ]);
  });

  it.each([
    ["a byte order mark", (content: string) => `\uFEFF${content}`],
    ["CRLF line endings", (content: string) => content.replace(/\n/g, "\r\n")],
  ])(
    "that contains an environment lockfile document with %s",
    async (_description, transform) => {
      copyDependencies("multi_document", tempDir, transform);
      const result = await parseLockfile(tempDir);

      expect(result).toEqual([
        {
          name: "etag",
          version: "1.8.0",
          resolved: undefined,
          dev: false,
          specifiers: ["^1.0.0"],
          aliased: false,
        },
      ]);
    }
  );

  // A catalogued dependency's importer specifier is the literal "catalog:", so the
  // version range it resolves to is only recoverable from the lockfile's own
  // `catalogs` block. Without it a consumer matching on the range cannot tell the
  // catalogued resolution apart from an older transitive one of the same name.
  it("that contains a catalogued dependency with a second transitive version", async () => {
    copyDependencies("catalog_duplicate_versions", tempDir);
    const result = await parseLockfile(tempDir);

    expect(result).toEqual([
      {
        name: "@eslint/eslintrc",
        version: "3.3.6",
        resolved: undefined,
        dev: false,
        specifiers: ["^3.3.6"],
        aliased: false,
      },
      {
        name: "globals",
        version: "14.0.0",
        resolved: undefined,
        dev: false,
        specifiers: [],
        aliased: false,
      },
      {
        name: "globals",
        version: "17.11.0",
        resolved: undefined,
        dev: false,
        specifiers: ["catalog:", "^17.11.0"],
        aliased: false,
      },
    ]);
  });

  // Should have the version in the lock file.
  it("that contains dependencies with an empty version", async () => {
    copyDependencies("empty_version", tempDir);
    const result = await parseLockfile(tempDir);

    expect(result.length).toEqual(9);
  });
});
