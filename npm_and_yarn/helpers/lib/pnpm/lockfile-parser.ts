/* PNPM-LOCK.YAML PARSER
 *
 * Inputs:
 *  - directory containing a pnpm-lock.yaml file
 *
 * Outputs:
 *  - JSON formatted information of dependencies (name, version, dependency-type)
 */

import {
  readWantedLockfile,
  type CatalogSnapshots,
  type PackageSnapshot,
  type ProjectSnapshot,
} from "@pnpm/lockfile-file";
import * as dependencyPath from "@pnpm/dependency-path";
import { parse as parseYaml } from "yaml";
import { readFile, mkdtemp, rm, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";

const YAML_DOCUMENT_START = "---\n";
const YAML_DOCUMENT_SEPARATOR = "\n---\n";

interface PnpmDependency {
  name: string;
  version: string;
  resolved: string | undefined;
  dev: boolean;
  specifiers: string[];
  aliased: boolean;
}

interface PnpmV13Project {
  dependencies?: Record<string, PnpmV13DependencyEntry>;
  devDependencies?: Record<string, PnpmV13DependencyEntry>;
  optionalDependencies?: Record<string, PnpmV13DependencyEntry>;
}

type PnpmV13DependencyEntry =
  | string
  | {
      specifier?: string;
      version?: string;
    };

interface PnpmV13Package {
  resolution?: {
    tarball?: string;
  };
  tarball?: string;
  dependencies?: Record<string, PnpmV13DependencyEntry>;
  optionalDependencies?: Record<string, PnpmV13DependencyEntry>;
}

interface PnpmV13Lockfile {
  lockfileVersion: "13.0";
  projects: Record<string, PnpmV13Project>;
  packages: Record<string, PnpmV13Package>;
}

export async function parse(directory: string): Promise<PnpmDependency[]> {
  const lockfile = await readLockfile(directory);

  if (!lockfile) {
    return [];
  }

  if (isPnpmV13Lockfile(lockfile)) {
    return parseV13Lockfile(lockfile);
  }

  return Object.entries(lockfile.packages ?? {})
    .filter(([depPath]) => {
      const dp = dependencyPath.parse(depPath);
      return dp && dp.name; // null or undefined checked for dependency path (dp) and empty name dps are filtered.
    })
    .map(([depPath, pkgSnapshot]: [string, PackageSnapshot]) =>
      nameVerDevFromPkgSnapshot(
        depPath,
        pkgSnapshot,
        Object.values(lockfile.importers),
        lockfile.catalogs
      )
    );
}

async function readLockfile(directory: string) {
  const content = await readLockfileContent(directory);
  const mainDocument = content === null ? null : extractMainDocument(content);

  if (content !== null && isPnpmV13Content(mainDocument ?? content)) {
    const lockfileDocument = parseYaml(mainDocument ?? content);
    if (isPnpmV13Lockfile(lockfileDocument)) {
      return lockfileDocument;
    }
  }

  // pnpm 11 can prepend an environment lockfile before the project lockfile.
  if (mainDocument === null) {
    return readWantedLockfile(directory, {
      ignoreIncompatible: true,
    });
  }

  const tempDirectory = await mkdtemp(
    path.join(os.tmpdir(), "dependabot-pnpm-lockfile-")
  );

  try {
    await writeFile(
      path.join(tempDirectory, "pnpm-lock.yaml"),
      mainDocument,
      "utf8"
    );
    return await readWantedLockfile(tempDirectory, {
      ignoreIncompatible: true,
    });
  } finally {
    await rm(tempDirectory, { recursive: true, force: true });
  }
}

function isPnpmV13Content(content: string): boolean {
  return /["']?lockfileVersion["']?\s*:\s*["']?13\.0["']?(?=\s*[,}\n]|$)/.test(
    content
  );
}

function isPnpmV13Lockfile(lockfile: unknown): lockfile is PnpmV13Lockfile {
  return (
    typeof lockfile === "object" &&
    lockfile !== null &&
    "lockfileVersion" in lockfile &&
    lockfile.lockfileVersion === "13.0" &&
    "projects" in lockfile &&
    typeof lockfile.projects === "object" &&
    lockfile.projects !== null &&
    "packages" in lockfile &&
    typeof lockfile.packages === "object" &&
    lockfile.packages !== null
  );
}

function parseV13Lockfile(lockfile: PnpmV13Lockfile): PnpmDependency[] {
  const productionPackageKeys = new Set<string>();
  const developmentPackageKeys = new Set<string>();
  const packageKeysByName = new Map<string, string[]>();

  for (const [depPath] of Object.entries(lockfile.packages)) {
    const pkgInfo = dependencyPath.parse(depPath);
    if (pkgInfo.name) {
      const keys = packageKeysByName.get(pkgInfo.name) ?? [];
      keys.push(depPath);
      packageKeysByName.set(pkgInfo.name, keys);
    }
  }

  const findPackageKey = (name: string, entry: PnpmV13DependencyEntry) => {
    const resolvedVersion = v13ResolvedVersion(entry);
    const matching = (packageKeysByName.get(name) ?? []).find((depPath) => {
      const pkgInfo = dependencyPath.parse(depPath);
      return resolvedVersion
        ? pkgInfo.version === resolvedVersion ||
            pkgInfo.version?.startsWith(`${resolvedVersion}_`) ||
            pkgInfo.version?.startsWith(`${resolvedVersion}(`)
        : true;
    });
    return matching;
  };

  const traverse = (
    name: string,
    entry: PnpmV13DependencyEntry,
    packageKeys: Set<string>,
    visited: Set<string>
  ) => {
    const depPath = findPackageKey(name, entry);
    if (!depPath || visited.has(depPath)) {
      return;
    }

    visited.add(depPath);
    packageKeys.add(depPath);

    const pkgSnapshot = lockfile.packages[depPath];
    for (const [childName, childEntry] of Object.entries({
      ...pkgSnapshot?.dependencies,
      ...pkgSnapshot?.optionalDependencies,
    })) {
      traverse(childName, childEntry, packageKeys, visited);
    }
  };

  for (const project of Object.values(lockfile.projects)) {
    for (const [name, entry] of Object.entries(project.dependencies ?? {})) {
      traverse(name, entry, productionPackageKeys, new Set());
    }
    for (const [name, entry] of Object.entries(
      project.optionalDependencies ?? {}
    )) {
      traverse(name, entry, productionPackageKeys, new Set());
    }
    for (const [name, entry] of Object.entries(project.devDependencies ?? {})) {
      traverse(name, entry, developmentPackageKeys, new Set());
    }
  }

  return Object.entries(lockfile.packages).flatMap(([depPath, pkgSnapshot]) => {
    const pkgInfo = dependencyPath.parse(depPath);
    if (!pkgInfo.name) {
      return [];
    }

    const name = pkgInfo.name;
    const version = pkgInfo.version ?? pkgInfo.nonSemverVersion ?? "";
    const specifiers: string[] = [];
    let aliased = false;

    for (const project of Object.values(lockfile.projects)) {
      for (const entry of Object.values({
        ...project.dependencies,
        ...project.devDependencies,
        ...project.optionalDependencies,
      })) {
        if (typeof entry === "object" && entry !== null) {
          const specifier = entry.specifier;
          const resolvedVersion = entry.version;
          if (
            specifier &&
            (specifier === `npm:${name}` ||
              specifier.startsWith(`npm:${name}@`))
          ) {
            aliased = true;
          }
          if (
            specifier &&
            (!resolvedVersion ||
              resolvedVersion === version ||
              resolvedVersion.startsWith(`${version}_`) ||
              resolvedVersion.startsWith(`${version}(`))
          ) {
            specifiers.push(specifier);
          }
        } else if (typeof entry === "string") {
          if (entry === `npm:${name}` || entry.startsWith(`npm:${name}@`)) {
            aliased = true;
          }
          if (
            entry !== version &&
            (entry.startsWith("^") ||
              entry.startsWith("~") ||
              entry.startsWith(">") ||
              entry.startsWith("<") ||
              entry.startsWith("=") ||
              entry.includes("*") ||
              entry.includes("||"))
          ) {
            specifiers.push(entry);
          }
        }
      }
    }

    return [
      {
        name,
        version,
        resolved: pkgSnapshot.resolution?.tarball ?? pkgSnapshot.tarball,
        dev:
          developmentPackageKeys.has(depPath) &&
          !productionPackageKeys.has(depPath),
        specifiers: Array.from(new Set(specifiers)),
        aliased,
      },
    ];
  });
}

function v13ResolvedVersion(entry: PnpmV13DependencyEntry): string | undefined {
  if (typeof entry === "string") {
    return entry;
  }
  return entry.version;
}

async function readLockfileContent(directory: string): Promise<string | null> {
  try {
    return await readFile(path.join(directory, "pnpm-lock.yaml"), "utf8");
  } catch (error) {
    if (error instanceof Error && "code" in error && error.code === "ENOENT") {
      return null;
    }

    throw error;
  }
}

function extractMainDocument(content: string): string | null {
  content = content.replace(/^\uFEFF/, "").replace(/\r\n/g, "\n");
  if (!content.startsWith(YAML_DOCUMENT_START)) {
    return null;
  }

  const separatorIndex = content.indexOf(
    YAML_DOCUMENT_SEPARATOR,
    YAML_DOCUMENT_START.length
  );
  if (separatorIndex === -1) {
    return null;
  }

  return content.slice(separatorIndex + YAML_DOCUMENT_SEPARATOR.length);
}

function nameVerDevFromPkgSnapshot(
  depPath: string,
  pkgSnapshot: PackageSnapshot,
  projectSnapshots: ProjectSnapshot[],
  catalogs: CatalogSnapshots | undefined
): PnpmDependency {
  let name: string;
  let version: string;

  if (!pkgSnapshot.name) {
    const pkgInfo = dependencyPath.parse(depPath);
    name = pkgInfo.name ?? depPath;
    version = pkgInfo.version ?? "";
  } else {
    name = pkgSnapshot.name;
    version = pkgSnapshot.version ?? "";
  }

  const specifiers: string[] = [];
  let aliased = false;

  projectSnapshots.every((projectSnapshot) => {
    const projectSpecifiers = projectSnapshot.specifiers;

    if (
      Object.values(projectSpecifiers).some(
        (specifier) =>
          specifier.startsWith(`npm:${name}@`) || specifier == `npm:${name}`
      )
    ) {
      aliased = true;
      return false;
    }

    const currentSpecifier = projectSpecifiers[name];

    if (!currentSpecifier) {
      return true;
    }

    const specifierVersion =
      projectSnapshot.dependencies?.[name] ||
      projectSnapshot.devDependencies?.[name] ||
      projectSnapshot.optionalDependencies?.[name];

    if (
      specifierVersion &&
      (specifierVersion == version ||
        specifierVersion.startsWith(`${version}_`) || // lockfileVersion 5.4
        specifierVersion.startsWith(`${version}(`)) // lockfileVersion 6.0
    ) {
      specifiers.push(currentSpecifier);
    }

    return true;
  });

  // An importer that takes a dependency from a catalog records its specifier as
  // the literal "catalog:" (or "catalog:<name>"), never the version range the
  // catalog resolves to. That range lives in the lockfile's own `catalogs` block,
  // and it is also the form a pnpm-workspace.yaml catalog entry is read as, so
  // collect it here too. Without it a catalogued package is only ever matched by
  // a caller that already knows to ask for "catalog:".
  if (!aliased) {
    for (const catalog of Object.values(catalogs ?? {})) {
      const entry = catalog[name];

      if (entry?.version === version && !specifiers.includes(entry.specifier)) {
        specifiers.push(entry.specifier);
      }
    }
  }

  return {
    name: name,
    version: version,
    resolved:
      pkgSnapshot.resolution && "tarball" in pkgSnapshot.resolution
        ? pkgSnapshot.resolution.tarball
        : undefined,
    dev: "dev" in pkgSnapshot && pkgSnapshot.dev === true,
    specifiers: specifiers,
    aliased: aliased,
  };
}
