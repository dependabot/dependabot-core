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
import semver from "semver";
import { readFile, mkdtemp, rm, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";

const YAML_DOCUMENT_START = "---\n";
const YAML_DOCUMENT_SEPARATOR = "\n---\n";
const NPM_ALIAS = /^npm:(?<name>@[^/]+\/[^@]+|[^@]+)(?:@(?<version>.+))?$/;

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
  const projectReferencesByName = new Map<
    string,
    ReturnType<typeof normalizeV13Dependency>[]
  >();

  for (const [depPath] of Object.entries(lockfile.packages)) {
    const pkgInfo = dependencyPath.parse(depPath);
    if (pkgInfo.name) {
      const keys = packageKeysByName.get(pkgInfo.name) ?? [];
      keys.push(depPath);
      packageKeysByName.set(pkgInfo.name, keys);
    }
  }

  for (const project of Object.values(lockfile.projects)) {
    for (const [declaredName, entry] of Object.entries({
      ...project.dependencies,
      ...project.devDependencies,
      ...project.optionalDependencies,
    })) {
      const reference = normalizeV13Dependency(declaredName, entry);
      const references = projectReferencesByName.get(reference.name) ?? [];
      references.push(reference);
      projectReferencesByName.set(reference.name, references);
    }
  }

  const findPackageKey = (
    reference: ReturnType<typeof normalizeV13Dependency>
  ) => {
    const resolvedVersion = reference.version;
    if (!resolvedVersion) {
      return;
    }

    return (packageKeysByName.get(reference.name) ?? []).find((depPath) => {
      const pkgInfo = dependencyPath.parse(depPath);
      return matchesV13Version(
        pkgInfo.version ?? pkgInfo.nonSemverVersion,
        resolvedVersion
      );
    });
  };

  const traverse = (
    name: string,
    entry: PnpmV13DependencyEntry,
    packageKeys: Set<string>
  ) => {
    const reference = normalizeV13Dependency(name, entry);
    const depPath = findPackageKey(reference);
    if (!depPath || packageKeys.has(depPath)) {
      return;
    }

    packageKeys.add(depPath);

    const pkgSnapshot = lockfile.packages[depPath];
    for (const [childName, childEntry] of Object.entries({
      ...pkgSnapshot?.dependencies,
      ...pkgSnapshot?.optionalDependencies,
    })) {
      traverse(childName, childEntry, packageKeys);
    }
  };

  for (const project of Object.values(lockfile.projects)) {
    for (const [name, entry] of Object.entries(project.dependencies ?? {})) {
      traverse(name, entry, productionPackageKeys);
    }
    for (const [name, entry] of Object.entries(
      project.optionalDependencies ?? {}
    )) {
      traverse(name, entry, productionPackageKeys);
    }
    for (const [name, entry] of Object.entries(project.devDependencies ?? {})) {
      traverse(name, entry, developmentPackageKeys);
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
    let matchingReferences = 0;
    let allMatchingReferencesAreAliases = true;

    for (const reference of projectReferencesByName.get(name) ?? []) {
      if (
        reference.version &&
        matchesV13Version(version, reference.version)
      ) {
        matchingReferences += 1;
        allMatchingReferencesAreAliases &&= reference.aliased;
        if (reference.specifier) {
          specifiers.push(reference.specifier);
        }
      }
    }
    const aliased =
      matchingReferences > 0 && allMatchingReferencesAreAliases;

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

function normalizeV13Dependency(
  declaredName: string,
  entry: PnpmV13DependencyEntry
): {
  name: string;
  version: string | undefined;
  specifier: string | undefined;
  aliased: boolean;
} {
  const specifier = typeof entry === "string" ? entry : entry.specifier;
  const alias = specifier?.match(NPM_ALIAS);
  const name = alias?.groups?.name ?? declaredName;
  const impliedVersion = alias?.groups?.version ?? specifier;
  const explicitVersion = typeof entry === "object" ? entry.version : undefined;
  const versionPrefix = `${name}@`;
  const version =
    explicitVersion?.startsWith(versionPrefix) === true
      ? explicitVersion.slice(versionPrefix.length)
      : explicitVersion;
  const resolvedVersion =
    version ??
    (impliedVersion && semver.valid(impliedVersion)
      ? impliedVersion
      : impliedVersion?.startsWith("file:") === true ||
          impliedVersion?.startsWith("link:") === true
        ? impliedVersion
        : undefined);

  return {
    name,
    version: resolvedVersion,
    specifier,
    aliased: name !== declaredName,
  };
}

function matchesV13Version(
  packageVersion: string | undefined,
  resolvedVersion: string
): boolean {
  return (
    packageVersion === resolvedVersion ||
    packageVersion?.startsWith(`${resolvedVersion}_`) === true ||
    packageVersion?.startsWith(`${resolvedVersion}(`) === true
  );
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
