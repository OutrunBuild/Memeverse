#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat >&2 <<'EOF'
Usage: bash ./script/harness/check-repo-hygiene.sh [--json] [--root <dir>]

Enforces repository hygiene rules across Solidity sources/tests, product docs,
and harness runtime documentation.
EOF
}

json_output=0
root_arg=""

while [ "$#" -gt 0 ]; do
    case "$1" in
        --json)
            json_output=1
            shift
            ;;
        --root)
            if [ "$#" -lt 2 ]; then
                usage
                exit 2
            fi
            root_arg="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            usage
            echo "[repo-hygiene] ERROR: unknown argument: $1" >&2
            exit 2
            ;;
    esac
done

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
default_root="$(cd "$script_dir/../.." && pwd)"
root="${root_arg:-$default_root}"

if [ ! -d "$root" ]; then
    echo "[repo-hygiene] ERROR: root directory does not exist: $root" >&2
    exit 2
fi
root="$(cd "$root" && pwd)"

CHECKER_COMMON_MODULE="$script_dir/lib/checker-common.js" \
REPO_HYGIENE_ROOT="$root" \
REPO_HYGIENE_DEFAULT_ROOT="$default_root" \
REPO_HYGIENE_JSON="$json_output" \
node <<'EOF'
'use strict';

const fs = require('fs');
const path = require('path');
const { createCheckerBase } = require(process.env.CHECKER_COMMON_MODULE);
const checkerBase = createCheckerBase({ label: 'repo-hygiene', root: process.env.REPO_HYGIENE_ROOT });
const {
  root,
  failConfig,
  compareStrings,
  isWithinRootReal,
  isPlainObject,
  statMaybe,
  readFileStrict,
  loadPolicyDocument,
} = checkerBase;
const jsonOutput = process.env.REPO_HYGIENE_JSON === '1';

const SKIP_DIR_NAMES = new Set([
  '.git',
  'lib',
  'out',
  'cache',
  'broadcast',
  'node_modules',
  '.worktrees',
  '.opencode',
  '.superpowers',
  '.vscode',
  'deployments',
]);

const SKIP_REL_PATHS = new Set([
  '.claude/worktrees',
  '.harness/tmp',
  '.harness/.runs',
]);

const CJK_RE = /[\u4e00-\u9fff]/;
const AUDIT_FINDING_RE = /\b(?:F|L|M|H|C)-\d{2,3}\b/;
const AUDIT_DOC_REF_RE = /\bdocs\/(?:audits|review|superpowers)\//;
const DOC_AUDIT_REF_RE = /\bdocs\/(?:audits|review)\//;
const SOL_LINE_NUM_RE = /\b[A-Za-z0-9_]+\.sol:\d+\b/;

const defaultRoot = process.env.REPO_HYGIENE_DEFAULT_ROOT || root;

function isRepoRelativePolicyPath(value) {
  if (typeof value !== 'string' || value.length === 0 || value.trim().length === 0) return false;
  if (value.includes('\0') || value.includes('\\')) return false;
  if (path.posix.isAbsolute(value) || /^[A-Za-z]:/.test(value)) return false;
  return !value.split('/').includes('..');
}

function loadProductTruthRootDocs() {
  const rootPolicyPath = path.join(root, '.harness/policy.json');
  const rootPolicyStat = statMaybe(rootPolicyPath, 'policy file');
  const policyPath = rootPolicyStat ? rootPolicyPath : path.join(defaultRoot, '.harness/policy.json');
  const policy = loadPolicyDocument(policyPath, { required: true });
  const rules = policy.orchestration_rules;
  if (rules === undefined || !isPlainObject(rules)) {
    failConfig('invalid orchestration_rules in policy: ' + policyPath);
  }
  const specAnchors = rules.spec_anchors;
  if (specAnchors === undefined || !isPlainObject(specAnchors)) {
    failConfig('invalid orchestration_rules.spec_anchors in policy: ' + policyPath);
  }
  const docs = specAnchors.product_truth_root_docs;
  if (!Array.isArray(docs)) {
    failConfig('orchestration_rules.spec_anchors.product_truth_root_docs must be an array');
  }
  const result = [];
  for (const item of docs) {
    if (typeof item !== 'string' || item.length === 0) {
      failConfig('orchestration_rules.spec_anchors.product_truth_root_docs entries must be non-empty strings');
    }
    if (!isRepoRelativePolicyPath(item)) {
      failConfig('product_truth_root_docs entry must be a repository-relative path: ' + item);
    }
    result.push(item);
  }
  return result;
}

const productTruthRootDocs = new Set(loadProductTruthRootDocs());

function shouldSkipDir(name, rel) {
  return SKIP_DIR_NAMES.has(name) || SKIP_REL_PATHS.has(rel);
}

function isSolFile(rel) {
  return /^(?:src|script|test)\/.*\.sol$/.test(rel);
}

function isProductTruthRootDoc(rel) {
  return productTruthRootDocs.has(rel);
}

function isSuperpowersCheckDoc(rel) {
  if (isProductTruthRootDoc(rel)) return true;
  if (rel === 'README.md') return true;
  if (!rel.startsWith('docs/') || !rel.endsWith('.md')) return false;
  if (
    rel.startsWith('docs/prompts/') ||
    rel.startsWith('docs/audits/') ||
    rel.startsWith('docs/review/') ||
    rel.startsWith('docs/superpowers/')
  ) {
    return false;
  }
  return true;
}

function isLineNumCheckDoc(rel) {
  if (isProductTruthRootDoc(rel)) return true;
  if (!rel.startsWith('docs/') || !rel.endsWith('.md')) return false;
  if (
    rel.startsWith('docs/review/') ||
    rel.startsWith('docs/prompts/') ||
    rel.startsWith('docs/audits/') ||
    rel.startsWith('docs/superpowers/') ||
    rel === 'docs/LESSONS.md'
  ) {
    return false;
  }
  return true;
}

function isDocAuditRefCheckDoc(rel) {
  if (isProductTruthRootDoc(rel)) return true;
  if (rel === 'README.md') return true;
  if (!rel.startsWith('docs/') || !rel.endsWith('.md')) return false;
  if (
    rel.startsWith('docs/audits/') ||
    rel.startsWith('docs/review/') ||
    rel.startsWith('docs/prompts/') ||
    rel.startsWith('docs/superpowers/') ||
    rel === 'docs/LESSONS.md'
  ) {
    return false;
  }
  return true;
}

function isRelevantFile(rel) {
  return (
    isSolFile(rel) ||
    isSuperpowersCheckDoc(rel) ||
    isLineNumCheckDoc(rel) ||
    isDocAuditRefCheckDoc(rel)
  );
}

function splitLines(text) {
  const lines = text.replace(/\r\n/g, '\n').replace(/\r/g, '\n').split('\n');
  if (lines.length > 0 && lines[lines.length - 1] === '') lines.pop();
  return lines;
}

function* iterNonFencedLines(text) {
  const lines = splitLines(text);
  let inFence = false;
  for (let i = 0; i < lines.length; i += 1) {
    const trimmed = lines[i].trim();
    if (trimmed.startsWith('```') || trimmed.startsWith('~~~')) {
      inFence = !inFence;
      continue;
    }
    if (!inFence) {
      yield { line: i + 1, text: lines[i] };
    }
  }
}

// Strip // and /* ... */ comments and string literal bodies while preserving
// newlines so character offsets map directly to 1-based line numbers.
function stripSolidityCommentsAndStrings(text) {
  const normalized = text.replace(/\r\n/g, '\n').replace(/\r/g, '\n');
  const out = [];
  const len = normalized.length;
  let i = 0;

  while (i < len) {
    const ch = normalized[i];
    const next = i + 1 < len ? normalized[i + 1] : '';

    if (ch === '/' && next === '/') {
      out.push('  ');
      i += 2;
      while (i < len && normalized[i] !== '\n') {
        out.push(' ');
        i += 1;
      }
      continue;
    }

    if (ch === '/' && next === '*') {
      out.push('  ');
      i += 2;
      while (i < len) {
        if (normalized[i] === '*' && i + 1 < len && normalized[i + 1] === '/') {
          out.push('  ');
          i += 2;
          break;
        }
        out.push(normalized[i] === '\n' ? '\n' : ' ');
        i += 1;
      }
      continue;
    }

    if (ch === '"' || ch === "'") {
      const quote = ch;
      out.push(quote);
      i += 1;
      while (i < len) {
        const sc = normalized[i];
        if (sc === '\\' && i + 1 < len) {
          out.push(' ');
          out.push(normalized[i + 1] === '\n' ? '\n' : ' ');
          i += 2;
          continue;
        }
        if (sc === quote) {
          out.push(quote);
          i += 1;
          break;
        }
        out.push(sc === '\n' ? '\n' : ' ');
        i += 1;
      }
      continue;
    }

    out.push(ch);
    i += 1;
  }

  return out.join('');
}

function lineNumberAt(text, index) {
  let line = 1;
  for (let i = 0; i < index; i += 1) {
    if (text.charCodeAt(i) === 10) line += 1;
  }
  return line;
}

function parseSolidityContracts(text) {
  const stripped = stripSolidityCommentsAndStrings(text);
  const aliasMap = new Map();
  const importRe = /\bimport\s*\{([^}]*)\}\s*from\b/g;
  let importMatch;
  while ((importMatch = importRe.exec(stripped)) !== null) {
    for (const specifier of importMatch[1].split(',')) {
      const aliasMatch = /\b([A-Za-z_]\w*)\s+as\s+([A-Za-z_]\w*)\b/.exec(specifier);
      if (aliasMatch) {
        aliasMap.set(aliasMatch[2], aliasMatch[1]);
      }
    }
  }
  const contracts = [];
  const contractRe = /\b(?:(abstract)\s+)?contract\s+(\w+)\b([^{;]*)\{/g;
  let match;

  while ((match = contractRe.exec(stripped)) !== null) {
    const isAbstract = Boolean(match[1]);
    const name = match[2];
    const header = match[3] || '';
    const line = lineNumberAt(stripped, match.index);
    const bases = [];

    const isMatch = /\bis\b([\s\S]*?)(?:\blayout\s+at\b|$)/.exec(header);
    if (isMatch) {
      let baseList = isMatch[1];
      let prev;
      do {
        prev = baseList;
        baseList = baseList.replace(/\([^()]*\)/g, ' ');
      } while (baseList !== prev);

      for (const rawPart of baseList.split(',')) {
        const trimmed = rawPart.trim();
        if (!trimmed) continue;
        const idMatch = /^(?:[A-Za-z_]\w*\.)*([A-Za-z_]\w*)$/.exec(trimmed);
        if (idMatch) {
          const baseName = idMatch[1];
          bases.push(aliasMap.get(baseName) || baseName);
        }
      }
    }

    contracts.push({ name, isAbstract, bases, line });
  }

  return contracts;
}

function isUpgradeableName(name) {
  return name.includes('Upgradeable') || name === 'Initializable' || name.endsWith('Init');
}

const collectedFiles = new Map();

function walk(absDir, relDir, ancestors) {
  let realDir;
  try {
    realDir = fs.realpathSync(absDir);
  } catch (err) {
    failConfig(
      'unable to resolve directory: ' + (relDir || '.') + ' (' + (err && err.message ? err.message : String(err)) + ')'
    );
  }
  if (!isWithinRootReal(realDir)) {
    return;
  }
  if (ancestors.has(realDir)) return;
  ancestors.add(realDir);

  let entries;
  try {
    entries = fs.readdirSync(absDir, { withFileTypes: true });
  } catch (err) {
    failConfig(
      'unable to traverse directory: ' + (relDir || '.') + ' (' + (err && err.message ? err.message : String(err)) + ')'
    );
  }
  entries.sort((a, b) => compareStrings(a.name, b.name));

  for (const entry of entries) {
    const rel = relDir ? relDir + '/' + entry.name : entry.name;
    const full = path.join(absDir, entry.name);

    if (shouldSkipDir(entry.name, rel)) {
      continue;
    }

    if (entry.isSymbolicLink()) {
      let real;
      try {
        real = fs.realpathSync(full);
      } catch (_err) {
        if (isRelevantFile(rel)) {
          failConfig('unable to resolve symbolic link: ' + rel);
        }
        continue;
      }
      if (!isWithinRootReal(real)) {
        continue;
      }
      let st;
      try {
        st = fs.statSync(full);
      } catch (err) {
        if (isRelevantFile(rel)) {
          failConfig('unable to access path: ' + rel + ' (' + (err && err.message ? err.message : String(err)) + ')');
        }
        continue;
      }
      if (st.isDirectory()) {
        walk(full, rel, ancestors);
      } else if (st.isFile() && isRelevantFile(rel)) {
        collectedFiles.set(rel, full);
      }
      continue;
    }

    if (entry.isDirectory()) {
      walk(full, rel, ancestors);
      continue;
    }
    if (entry.isFile() && isRelevantFile(rel)) {
      collectedFiles.set(rel, full);
    }
  }

  ancestors.delete(realDir);
}

walk(root, '', new Set());

const sortedRels = Array.from(collectedFiles.keys()).sort(compareStrings);
const violations = [];
const srcContracts = [];
const testContractsByFile = [];
let checkedFilesCount = 0;

for (const rel of sortedRels) {
  const full = collectedFiles.get(rel);
  const text = readFileStrict(full, 'repository file');
  checkedFilesCount += 1;

  if (isSolFile(rel)) {
    const lines = splitLines(text);
    for (let i = 0; i < lines.length; i += 1) {
      const line = lines[i];
      if (CJK_RE.test(line)) {
        violations.push({
          rule: 'sol_english_only',
          file: rel,
          line: i + 1,
          message: 'Solidity file contains non-English CJK characters',
        });
      }
      const findingMatch = AUDIT_FINDING_RE.exec(line);
      const docRefMatch = AUDIT_DOC_REF_RE.exec(line);
      if (findingMatch || docRefMatch) {
        const hit = findingMatch ? findingMatch[0] : docRefMatch[0];
        violations.push({
          rule: 'sol_no_audit_refs',
          file: rel,
          line: i + 1,
          message: 'Solidity file contains prohibited audit/review reference: ' + hit,
        });
      }
    }

    if (rel.startsWith('src/')) {
      for (const contract of parseSolidityContracts(text)) {
        srcContracts.push({ ...contract, file: rel });
      }
    } else if (rel.startsWith('test/')) {
      const parsed = parseSolidityContracts(text);
      if (parsed.length > 0) {
        testContractsByFile.push({ file: rel, contracts: parsed });
      }
    }
    continue;
  }

  const checkSuperpowers = isSuperpowersCheckDoc(rel);
  const checkLineNums = isLineNumCheckDoc(rel);
  const checkAuditRefs = isDocAuditRefCheckDoc(rel);
  if (checkSuperpowers || checkLineNums || checkAuditRefs) {
    for (const { line: lineNumber, text: line } of iterNonFencedLines(text)) {
      if (checkSuperpowers && line.includes('docs/superpowers')) {
        violations.push({
          rule: 'doc_no_superpowers_ref',
          file: rel,
          line: lineNumber,
          message: 'product documentation references docs/superpowers',
        });
      }
      if (checkLineNums) {
        const lineNumMatch = SOL_LINE_NUM_RE.exec(line);
        if (lineNumMatch) {
          violations.push({
            rule: 'doc_no_sol_line_numbers',
            file: rel,
            line: lineNumber,
            message: 'documentation contains fragile Solidity line-number citation: ' + lineNumMatch[0],
          });
        }
      }
      if (checkAuditRefs) {
        const docAuditRefMatch = DOC_AUDIT_REF_RE.exec(line);
        const findingMatch = AUDIT_FINDING_RE.exec(line);
        if (docAuditRefMatch || findingMatch) {
          const hit = docAuditRefMatch ? docAuditRefMatch[0] : findingMatch[0];
          violations.push({
            rule: 'doc_no_audit_refs',
            file: rel,
            line: lineNumber,
            message: 'documentation contains prohibited audit/review reference: ' + hit,
          });
        }
      }
    }
  }
}

// Rule 5: transitive upgradeability across src/**/*.sol
const upgradeableNames = new Set();
for (const contract of srcContracts) {
  if (isUpgradeableName(contract.name)) {
    upgradeableNames.add(contract.name);
  }
  for (const base of contract.bases) {
    if (isUpgradeableName(base)) {
      upgradeableNames.add(base);
    }
  }
}

let changed = true;
while (changed) {
  changed = false;
  for (const contract of srcContracts) {
    if (!upgradeableNames.has(contract.name) && contract.bases.some((b) => upgradeableNames.has(b))) {
      upgradeableNames.add(contract.name);
      changed = true;
    }
  }
}

const concreteUpgradeable = new Set();
const abstractUpgradeable = new Set();
for (const contract of srcContracts) {
  if (!upgradeableNames.has(contract.name)) continue;
  if (contract.isAbstract) {
    abstractUpgradeable.add(contract.name);
  } else {
    concreteUpgradeable.add(contract.name);
  }
}

const localContractBases = new Map();
function registerContractBases(contract) {
  if (!localContractBases.has(contract.name)) {
    localContractBases.set(contract.name, new Set());
  }
  const bases = localContractBases.get(contract.name);
  for (const base of contract.bases) {
    bases.add(base);
  }
}
for (const contract of srcContracts) {
  registerContractBases(contract);
}
for (const entry of testContractsByFile) {
  for (const contract of entry.contracts) {
    registerContractBases(contract);
  }
}

function collectTransitiveAncestors(baseNames) {
  const ancestors = new Set();
  const stack = [...baseNames];
  while (stack.length > 0) {
    const current = stack.pop();
    if (ancestors.has(current)) continue;
    ancestors.add(current);
    const bases = localContractBases.get(current);
    if (!bases) continue;
    for (const base of bases) {
      if (!ancestors.has(base)) {
        stack.push(base);
      }
    }
  }
  return ancestors;
}

for (const entry of testContractsByFile) {
  const inTestMocks = entry.file.startsWith('test/mocks/');
  for (const contract of entry.contracts) {
    const ancestors = collectTransitiveAncestors(contract.bases);
    const concreteHits = [...ancestors].filter((base) => concreteUpgradeable.has(base)).sort(compareStrings);
    const abstractHits = [...ancestors].filter((base) => abstractUpgradeable.has(base)).sort(compareStrings);
    if (concreteHits.length > 0) {
      violations.push({
        rule: 'test_no_upgradeable_src_inheritance',
        file: entry.file,
        line: contract.line,
        message:
          'test contract ' +
          contract.name +
          ' inherits concrete upgradeable src contract ' +
          concreteHits[0],
      });
    } else if (!inTestMocks && abstractHits.length > 0) {
      violations.push({
        rule: 'test_no_upgradeable_src_inheritance',
        file: entry.file,
        line: contract.line,
        message:
          'test contract ' +
          contract.name +
          ' outside test/mocks/ inherits abstract upgradeable src contract ' +
          abstractHits[0],
      });
    }
  }
}

// Rule 6: every .harness/runtime/*.md must be registered in docs/TRACEABILITY.md
const runtimeDirAbs = path.join(root, '.harness/runtime');
const traceabilityAbs = path.join(root, 'docs/TRACEABILITY.md');
const runtimeDirSt = statMaybe(runtimeDirAbs, '.harness/runtime directory');
const traceabilitySt = statMaybe(traceabilityAbs, 'docs/TRACEABILITY.md');

function escapeRegExp(value) {
  return value.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

if (runtimeDirSt && runtimeDirSt.isDirectory() && traceabilitySt && traceabilitySt.isFile()) {
  const traceabilityText = readFileStrict(traceabilityAbs, 'docs/TRACEABILITY.md');
  let runtimeEntries;
  try {
    runtimeEntries = fs.readdirSync(runtimeDirAbs, { withFileTypes: true });
  } catch (err) {
    failConfig(
      'unable to read .harness/runtime directory (' + (err && err.message ? err.message : String(err)) + ')'
    );
  }
  runtimeEntries.sort((a, b) => compareStrings(a.name, b.name));

  for (const entry of runtimeEntries) {
    if (!entry.name.endsWith('.md')) continue;
    const full = path.join(runtimeDirAbs, entry.name);
    let st;
    try {
      st = fs.statSync(full);
    } catch (err) {
      failConfig('unable to access .harness/runtime/' + entry.name + ' (' + (err && err.message ? err.message : String(err)) + ')');
    }
    if (!st.isFile()) continue;
    const rel = '.harness/runtime/' + entry.name;
    checkedFilesCount += 1;
    const refRe = new RegExp('(?:^|[^A-Za-z0-9_./-])' + escapeRegExp(rel) + '(?:$|[^A-Za-z0-9_./-])');
    if (!refRe.test(traceabilityText)) {
      violations.push({
        rule: 'runtime_doc_registered',
        file: rel,
        line: 1,
        message: 'runtime doc is not registered in docs/TRACEABILITY.md: ' + rel,
      });
    }
  }
}

violations.sort((a, b) => {
  const fileCmp = compareStrings(a.file, b.file);
  if (fileCmp !== 0) return fileCmp;
  const lineA = typeof a.line === 'number' ? a.line : 0;
  const lineB = typeof b.line === 'number' ? b.line : 0;
  if (lineA !== lineB) return lineA - lineB;
  const ruleCmp = compareStrings(a.rule, b.rule);
  if (ruleCmp !== 0) return ruleCmp;
  return compareStrings(a.message, b.message);
});

const summary = {
  ok: violations.length === 0,
  checked_files: checkedFilesCount,
  violations,
};

if (jsonOutput) {
  process.stdout.write(JSON.stringify(summary) + '\n');
} else if (summary.ok) {
  process.stdout.write('repo hygiene ok: checked_files=' + summary.checked_files + '\n');
} else {
  for (const violation of violations) {
    console.error(violation.file + ':' + violation.line + ' [' + violation.rule + '] ' + violation.message);
  }
  process.stdout.write(
    'repo hygiene failed: violations=' + violations.length + ' checked_files=' + summary.checked_files + '\n'
  );
}

process.exit(summary.ok ? 0 : 1);
EOF
