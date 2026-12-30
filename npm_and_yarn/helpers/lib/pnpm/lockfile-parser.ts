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
  type InlineSpecifiersProjectSnapshot,
  type InlineSpecifiersResolvedDependencies,
  type Lockfile,
  type LockfileFileV9,
  type PackageSnapshot,
  type ProjectSnapshot,
} from "@pnpm/lockfile-file";
import * as dependencyPath from "@pnpm/dependency-path";
import type * as PnpmNapi from "@pnpm/napi";
import { readFile, mkdtemp, rm, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";

const YAML_DOCUMENT_START = "---\n";
const YAML_DOCUMENT_SEPARATOR = "\n---\n";

// Use PNPM's Rust lockfile reader for lockfileVersion 13+
const MIN_LOCKFILE_MAJOR_FOR_NAPI = 13;

// Major version of a v13+ JSON lockfile, however it is formatted. A YAML env
// document before it never matches.
const JSON_LOCKFILE_VERSION = /"lockfileVersion"\s*:\s*"(\d+)/;

type ParsedLockfile = Pick<Lockfile, "importers" | "packages" | "catalogs">;

interface PnpmDependency {
  name: string;
  version: string;
  resolved: string | undefined;
  dev: boolean;
  specifiers: string[];
  aliased: boolean;
}

export async function parse(directory: string): Promise<PnpmDependency[]> {
  const lockfile = await readLockfile(directory);

  if (!lockfile) {
    return [];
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

  const major = Number(content?.match(JSON_LOCKFILE_VERSION)?.[1] ?? 0);
  if (major >= MIN_LOCKFILE_MAJOR_FOR_NAPI) {
    const lockfile = await readDocument(directory);
    return lockfile && toParsedLockfile(lockfile);
  }

  // pnpm 11 can prepend an environment lockfile before the project lockfile.
  const mainDocument = content === null ? null : extractMainDocument(content);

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

// Loaded on first use so a missing native addon only breaks v13 reads
export async function readDocument(directory: string) {
  const { readLockfile: readLockfileWithPnpm } =
    // eslint-disable-next-line @typescript-eslint/no-require-imports
    require("@pnpm/napi") as typeof PnpmNapi;
  return readLockfileWithPnpm<LockfileFileV9>({ dir: directory });
}

// Puts the v9 sections napi returns into @pnpm/lockfile-file's shape
function toParsedLockfile({
  snapshots = {},
  packages = {},
  importers = {},
  catalogs,
}: LockfileFileV9): ParsedLockfile {
  // Merge each snapshot with its metadata, keyed without the peer suffix.
  const joinedSnapshots = Object.keys(snapshots)
    .sort()
    .map((depPath) => {
      const metadata = packages[dependencyPath.removeSuffix(depPath)];
      return [depPath, { ...snapshots[depPath], ...metadata }] as const;
    });

  const projectSnapshots = Object.entries(importers).map(
    ([id, importer]) => [id, toProjectSnapshot(importer)] as const
  );

  return {
    packages: Object.fromEntries(joinedSnapshots),
    importers: Object.fromEntries(projectSnapshots),
    catalogs,
  };
}

// Split each importer dependency into the separate specifier and version maps
function toProjectSnapshot({
  dependencies,
  devDependencies,
  optionalDependencies,
}: InlineSpecifiersProjectSnapshot): ProjectSnapshot {
  return {
    dependencies: mapValues(dependencies, "version"),
    devDependencies: mapValues(devDependencies, "version"),
    optionalDependencies: mapValues(optionalDependencies, "version"),
    specifiers: {
      ...mapValues(dependencies, "specifier"),
      ...mapValues(devDependencies, "specifier"),
      ...mapValues(optionalDependencies, "specifier"),
    },
  };
}

function mapValues(
  dependencies: InlineSpecifiersResolvedDependencies | undefined,
  field: "specifier" | "version"
) {
  if (!dependencies) return undefined;

  return Object.fromEntries(
    Object.entries(dependencies).map(
      ([name, dependency]) => [name, dependency[field]] as const
    )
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
  // PNPM's Rust reader drops a name it can derive from the dependency path
  const pkgInfo = dependencyPath.parse(depPath);
  const name = pkgSnapshot.name ?? pkgInfo.name ?? depPath;
  const version = pkgSnapshot.version ?? pkgInfo.version ?? "";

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

  const { resolution } = pkgSnapshot;
  let resolved;

  if (resolution && "tarball" in resolution) {
    resolved = resolution.tarball;
  }

  const dev = "dev" in pkgSnapshot && pkgSnapshot.dev === true;
  return { name, version, resolved, dev, specifiers, aliased };
}
