'use strict';

const fs = require('fs');
const path = require('path');

function createCheckerBase({ label, root }) {
  function failConfig(message) {
    console.error('[' + label + '] ERROR: ' + message);
    process.exit(2);
  }

  process.on('uncaughtException', (err) => {
    console.error('[' + label + '] ERROR: ' + (err && err.message ? err.message : String(err)));
    process.exit(2);
  });

  let rootReal;
  try {
    rootReal = fs.realpathSync(root);
  } catch (_err) {
    failConfig('unable to resolve root directory: ' + root);
  }

  function toPosix(value) {
    return value.split(path.sep).join('/');
  }

  function compareStrings(a, b) {
    return a < b ? -1 : a > b ? 1 : 0;
  }

  function isWithinRootReal(candidate) {
    return candidate === rootReal || candidate.startsWith(rootReal + path.sep);
  }

  function isPlainObject(value) {
    return value !== null && typeof value === 'object' && !Array.isArray(value);
  }

  function statMaybe(filePath, context) {
    try {
      return fs.statSync(filePath);
    } catch (err) {
      if (err && err.code === 'ENOENT') return null;
      failConfig('unable to access ' + context + ': ' + filePath + ' (' + (err && err.message ? err.message : String(err)) + ')');
    }
  }

  function readFileStrict(filePath, context) {
    try {
      return fs.readFileSync(filePath, 'utf8');
    } catch (err) {
      failConfig('unable to read ' + context + ': ' + filePath + ' (' + (err && err.message ? err.message : String(err)) + ')');
    }
  }

  function loadPolicyDocument(policyPath, options) {
    const required = !options || options.required !== false;
    const st = statMaybe(policyPath, 'policy file');
    if (!st) {
      if (required) {
        failConfig('policy file does not exist: ' + policyPath);
      }
      return null;
    }
    if (!st.isFile()) {
      failConfig('policy path is not a file: ' + policyPath);
    }
    const raw = readFileStrict(policyPath, 'policy file');
    let parsed;
    try {
      parsed = JSON.parse(raw);
    } catch (_err) {
      failConfig('invalid policy JSON: ' + policyPath);
    }
    if (!isPlainObject(parsed)) {
      failConfig('invalid policy JSON (expected object): ' + policyPath);
    }
    return parsed;
  }

  return {
    root,
    rootReal,
    failConfig,
    toPosix,
    compareStrings,
    isWithinRootReal,
    isPlainObject,
    statMaybe,
    readFileStrict,
    loadPolicyDocument,
  };
}

module.exports = { createCheckerBase };
