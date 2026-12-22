'use strict';

// Shared single source of truth for ADR numbered filename matching. Used by
// both the gate's changed-file classification and the standalone ADR checker.
// Pure matching only: no file I/O and no process exit.

const adrFilenamePattern = /^(\d{4})-[a-z0-9]+(?:-[a-z0-9]+)*\.md$/;

function matchAdrFilename(name) {
  if (typeof name !== 'string') return null;
  return adrFilenamePattern.exec(name);
}

function isAdrFilename(name) {
  return matchAdrFilename(name) !== null;
}

module.exports = {
  matchAdrFilename,
  isAdrFilename,
};
