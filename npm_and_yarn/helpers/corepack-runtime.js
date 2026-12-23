#!/usr/bin/node
"use strict";

const Module = require("node:module");
const path = require("node:path");

const projectNode = process.env.DEPENDABOT_PROJECT_NODE;

const tool = path.basename(process.argv[1]);
if (!["corepack", "npm", "pnpm", "yarn"].includes(tool))
  throw new Error(`Unexpected Corepack tool: ${tool}`);

if (tool === "npm") {
  // The image's npm only supports the image's Node. Loading it here keeps it off
  // the project Node that comes first on PATH (npm-cli.js's shebang uses PATH).
  require(
    path.join(
      path.dirname(process.execPath),
      "../lib/node_modules/npm/bin/npm-cli.js"
    )
  );
} else {
  // Corepack resolves and downloads with the image's proxy-aware Node. Its
  // runMain handoff executes the resolved package manager with the project Node.
  if (projectNode) {
    Module.runMain = () => {
      process.execve(
        projectNode,
        [projectNode, ...process.argv.slice(1)],
        process.env
      );
    };
  }

  require(`/usr/bin/${tool}`);
}
