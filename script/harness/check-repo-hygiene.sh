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

function normalizeRepoRelativePolicyPath(value) {
  if (typeof value !== 'string') return null;
  if (value.trim() !== value || value.length === 0) return null;
  if (value.includes('\0')) return null;
  const slashed = value.replace(/\\/g, '/');
  if (slashed.startsWith('/')) return null;
  if (slashed.split('/').includes('..')) return null;
  const normalized = path.posix.normalize(slashed).replace(/^\.\//, '');
  if (normalized === '.' || normalized === '..' || normalized.startsWith('../')) return null;
  return normalized;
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
    const normalized = normalizeRepoRelativePolicyPath(item);
    if (!normalized) {
      failConfig('product_truth_root_docs entry must be a repository-relative path: ' + item);
    }
    result.push(normalized);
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

function stripBlockquotePrefix(line) {
  let rest = line;
  let depth = 0;
  while (true) {
    const match = /^( {0,3}> ?)/.exec(rest);
    if (!match) break;
    depth += 1;
    rest = rest.slice(match[0].length);
  }
  return { rest, depth };
}

function listMarkerInfo(line) {
  const match = /^( *)([-+*]|\d{1,9}[.)])([ \t]+)(.*)$/.exec(line);
  if (!match) return null;
  const indent = match[1].length;
  const marker = match[2];
  const spaces = match[3].replace(/\t/g, '    ').length;
  const contentIndent = indent + marker.length + Math.max(1, Math.min(spaces, 4));
  return { indent, contentIndent, rest: match[4] };
}

function parseFenceWithBase(candidate, baseIndent) {
  const leadingMatch = /^ */.exec(candidate);
  const leading = leadingMatch ? leadingMatch[0].length : 0;
  if (leading < baseIndent || leading - baseIndent > 3) return null;
  const rest = candidate.slice(leading);
  const match = /^(`{3,}|~{3,})(.*)$/.exec(rest);
  if (!match) return null;
  const fence = match[1];
  const char = fence[0];
  const info = match[2];
  if (char === '`' && info.includes('`')) return null;
  return { char, length: fence.length, baseIndent };
}

function analyzeFenceLine(line, currentStack) {
  const quote = stripBlockquotePrefix(line);
  const rest = quote.rest;
  if (rest.trim() === '') {
    return { listStack: currentStack, opener: null };
  }
  const stack = currentStack.slice();
  const marker = listMarkerInfo(rest);
  let candidate;
  let baseIndent;
  if (marker) {
    while (stack.length > 0 && stack[stack.length - 1] > marker.indent) stack.pop();
    stack.push(marker.contentIndent);
    candidate = marker.rest;
    baseIndent = 0;
  } else {
    const leading = /^ */.exec(rest)[0].length;
    while (stack.length > 0 && leading < stack[stack.length - 1]) stack.pop();
    candidate = rest;
    baseIndent = stack.length > 0 ? stack[stack.length - 1] : 0;
  }
  const opener = parseFenceWithBase(candidate, baseIndent);
  if (opener) {
    return {
      listStack: stack,
      opener: { char: opener.char, length: opener.length, baseIndent, quoteDepth: quote.depth },
    };
  }
  return { listStack: stack, opener: null };
}

function isFenceCloserFor(line, opener) {
  const quote = stripBlockquotePrefix(line);
  if (quote.depth !== opener.quoteDepth) return false;
  const match = /^( *)(`+|~+)[ \t]*$/.exec(quote.rest);
  if (!match) return false;
  const leading = match[1].length;
  if (leading > opener.baseIndent + 3) return false;
  return match[2][0] === opener.char && match[2].length >= opener.length;
}

function* iterNonFencedLines(text) {
  const lines = splitLines(text);
  let i = 0;
  let listStack = [];
  while (i < lines.length) {
    const state = analyzeFenceLine(lines[i], listStack);
    listStack = state.listStack;
    if (!state.opener) {
      yield { line: i + 1, text: lines[i] };
      i += 1;
      continue;
    }
    let closeIndex = -1;
    for (let j = i + 1; j < lines.length; j += 1) {
      if (isFenceCloserFor(lines[j], state.opener)) {
        closeIndex = j;
        break;
      }
    }
    if (closeIndex === -1) {
      yield { line: i + 1, text: lines[i] };
      i += 1;
      continue;
    }
    i = closeIndex + 1;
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

function parseSolidityImports(text) {
  const normalized = text.replace(/\r\n/g, '\n').replace(/\r/g, '\n');
  const n = normalized.length;
  const symbols = new Map();
  const namespaces = new Map();
  const plain = [];
  const isIdentStart = (ch) => /[A-Za-z_$]/.test(ch);
  const isIdentPart = (ch) => /[A-Za-z0-9_$]/.test(ch);
  const skipTrivia = (pos) => {
    let p = pos;
    while (p < n) {
      const ch = normalized[p];
      if (ch === ' ' || ch === '\t' || ch === '\r' || ch === '\n') {
        p += 1;
        continue;
      }
      if (ch === '/' && normalized[p + 1] === '/') {
        p += 2;
        while (p < n && normalized[p] !== '\n') p += 1;
        continue;
      }
      if (ch === '/' && normalized[p + 1] === '*') {
        p += 2;
        while (p < n && !(normalized[p] === '*' && normalized[p + 1] === '/')) p += 1;
        if (p < n) p += 2;
        continue;
      }
      break;
    }
    return p;
  };
  const readIdent = (pos) => {
    const p = skipTrivia(pos);
    if (p >= n || !isIdentStart(normalized[p])) return null;
    let end = p + 1;
    while (end < n && isIdentPart(normalized[end])) end += 1;
    return { value: normalized.slice(p, end), pos: end };
  };
  const readString = (pos) => {
    let p = skipTrivia(pos);
    if (p >= n || (normalized[p] !== '"' && normalized[p] !== "'")) return null;
    const quote = normalized[p];
    p += 1;
    let value = '';
    while (p < n) {
      const ch = normalized[p];
      if (ch === '\\' && p + 1 < n) {
        value += normalized[p + 1];
        p += 2;
        continue;
      }
      if (ch === quote) return { value, pos: p + 1 };
      value += ch;
      p += 1;
    }
    return null;
  };
  const addSymbol = (localName, originalName, importPath) => {
    if (!symbols.has(localName)) symbols.set(localName, []);
    symbols.get(localName).push({ path: importPath, originalName });
  };
  const addNamespace = (ns, importPath) => {
    if (!namespaces.has(ns)) namespaces.set(ns, []);
    namespaces.get(ns).push(importPath);
  };
  const skipStringLiteral = (pos) => {
    const quote = normalized[pos];
    let p = pos + 1;
    while (p < n) {
      if (normalized[p] === '\\' && p + 1 < n) {
        p += 2;
        continue;
      }
      if (normalized[p] === quote) return p + 1;
      p += 1;
    }
    return p;
  };
  let i = 0;
  while (i < n) {
    const ch = normalized[i];
    if (ch === '/' && normalized[i + 1] === '/') {
      i += 2;
      while (i < n && normalized[i] !== '\n') i += 1;
      continue;
    }
    if (ch === '/' && normalized[i + 1] === '*') {
      i += 2;
      while (i < n && !(normalized[i] === '*' && normalized[i + 1] === '/')) i += 1;
      if (i < n) i += 2;
      continue;
    }
    if (ch === '"' || ch === "'") {
      i = skipStringLiteral(i);
      continue;
    }
    if (!isIdentStart(ch)) {
      i += 1;
      continue;
    }
    const ident = readIdent(i);
    if (!ident) {
      i += 1;
      continue;
    }
    if (ident.value !== 'import') {
      i = ident.pos;
      continue;
    }
    let parsed = false;
    const pos = skipTrivia(ident.pos);
    if (normalized[pos] === '{') {
      let p = pos + 1;
      const entries = [];
      let ok = true;
      while (true) {
        p = skipTrivia(p);
        if (normalized[p] === '}') {
          p += 1;
          break;
        }
        const orig = readIdent(p);
        if (!orig) {
          ok = false;
          break;
        }
        p = orig.pos;
        let local = orig.value;
        const maybeAs = readIdent(p);
        if (maybeAs && maybeAs.value === 'as') {
          const alias = readIdent(maybeAs.pos);
          if (!alias) {
            ok = false;
            break;
          }
          local = alias.value;
          p = alias.pos;
        }
        entries.push({ local, original: orig.value });
        p = skipTrivia(p);
        if (normalized[p] === ',') {
          p += 1;
          continue;
        }
        if (normalized[p] === '}') {
          p += 1;
          break;
        }
        ok = false;
        break;
      }
      if (ok) {
        const fromKw = readIdent(p);
        if (fromKw && fromKw.value === 'from') {
          const str = readString(fromKw.pos);
          if (str) {
            for (const entry of entries) {
              addSymbol(entry.local, entry.original, str.value);
            }
            parsed = true;
            let end = skipTrivia(str.pos);
            if (normalized[end] === ';') end += 1;
            i = end;
          }
        }
      }
    } else if (normalized[pos] === '*') {
      const asKw = readIdent(pos + 1);
      if (asKw && asKw.value === 'as') {
        const ns = readIdent(asKw.pos);
        const fromKw = ns ? readIdent(ns.pos) : null;
        if (ns && fromKw && fromKw.value === 'from') {
          const str = readString(fromKw.pos);
          if (str) {
            addNamespace(ns.value, str.value);
            parsed = true;
            let end = skipTrivia(str.pos);
            if (normalized[end] === ';') end += 1;
            i = end;
          }
        }
      }
    } else if (normalized[pos] === '"' || normalized[pos] === "'") {
      const str = readString(pos);
      if (str) {
        let p = skipTrivia(str.pos);
        const maybeAs = readIdent(p);
        if (maybeAs && maybeAs.value === 'as') {
          const ns = readIdent(maybeAs.pos);
          if (ns) {
            addNamespace(ns.value, str.value);
            p = skipTrivia(ns.pos);
            if (normalized[p] === ';') p += 1;
            parsed = true;
            i = p;
          }
        } else {
          plain.push(str.value);
          if (normalized[p] === ';') p += 1;
          parsed = true;
          i = p;
        }
      }
    }
    if (!parsed) i = ident.pos;
  }
  return { symbols, namespaces, plain };
}

function parseSolidityFile(text) {
  const imports = parseSolidityImports(text);
  const stripped = stripSolidityCommentsAndStrings(text);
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
        const idMatch = /^[A-Za-z_]\w*(?:\.[A-Za-z_]\w*)*$/.exec(trimmed);
        if (idMatch) {
          bases.push(trimmed);
        }
      }
    }

    contracts.push({ name, isAbstract, bases, line });
  }

  return { contracts, imports };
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
const contractsByFile = new Map();
const fileImports = new Map();
const globalNameFiles = new Map();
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

    if (rel.startsWith('src/') || rel.startsWith('test/')) {
      const parsed = parseSolidityFile(text);
      const contractMap = new Map();
      for (const contract of parsed.contracts) {
        contractMap.set(contract.name, contract);
        if (!globalNameFiles.has(contract.name)) {
          globalNameFiles.set(contract.name, new Set());
        }
        globalNameFiles.get(contract.name).add(rel);
        if (rel.startsWith('src/')) {
          srcContracts.push({ ...contract, file: rel });
        }
      }
      contractsByFile.set(rel, contractMap);
      fileImports.set(rel, parsed.imports);
      if (rel.startsWith('test/') && parsed.contracts.length > 0) {
        testContractsByFile.push({ file: rel, contracts: parsed.contracts });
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

function resolveImportFiles(fromFile, importPath) {
  const normalizedImport = importPath.replace(/\\/g, '/');
  const candidates = [];
  const tryAdd = (rel) => {
    const normalized = path.posix.normalize(rel).replace(/^\.\//, '');
    if (contractsByFile.has(normalized) && !candidates.includes(normalized)) {
      candidates.push(normalized);
    }
  };
  if (normalizedImport.startsWith('.')) {
    tryAdd(path.posix.join(path.posix.dirname(fromFile), normalizedImport));
  } else {
    tryAdd(normalizedImport);
  }
  return candidates;
}

function dedupeContractRefs(refs) {
  const seen = new Set();
  const out = [];
  for (const ref of refs) {
    const key = ref.file + '::' + ref.name;
    if (!seen.has(key)) {
      seen.add(key);
      out.push(ref);
    }
  }
  return out;
}

function getImports(file) {
  return fileImports.get(file) || { symbols: new Map(), namespaces: new Map(), plain: [] };
}

function exportCandidates(file, name, visited) {
  const key = file + '::' + name;
  if (visited.has(key)) return [];
  visited.add(key);
  const own = contractsByFile.get(file);
  if (own && own.has(name)) {
    return [{ file, name }];
  }
  const refs = [];
  const imports = getImports(file);
  for (const importPath of imports.plain) {
    for (const importedFile of resolveImportFiles(file, importPath)) {
      for (const ref of exportCandidates(importedFile, name, visited)) {
        refs.push(ref);
      }
    }
  }
  return dedupeContractRefs(refs);
}

function globalUniqueCandidate(name) {
  const globalFiles = [...(globalNameFiles.get(name) || new Set())];
  const globalRefs = dedupeContractRefs(globalFiles.map((f) => ({ file: f, name })));
  return globalRefs.length === 1 ? globalRefs : [];
}

function baseHeuristicNames(file, rawBase) {
  const names = new Set();
  names.add(rawBase.split('.').pop());
  if (!rawBase.includes('.')) {
    const imports = getImports(file);
    for (const entry of imports.symbols.get(rawBase) || []) {
      names.add(entry.originalName.split('.').pop());
    }
  }
  return names;
}

function resolveBaseCandidates(file, rawBase) {
  const imports = getImports(file);
  const fallbackNames = [];
  if (rawBase.includes('.')) {
    const parts = rawBase.split('.');
    const name = parts[parts.length - 1];
    const qualifier = parts.slice(0, -1).join('.');
    const paths = imports.namespaces.get(qualifier) || [];
    const refs = [];
    for (const importPath of paths) {
      for (const importedFile of resolveImportFiles(file, importPath)) {
        refs.push(...exportCandidates(importedFile, name, new Set()));
      }
    }
    const unique = dedupeContractRefs(refs);
    if (unique.length === 1) return unique;
    if (unique.length > 1) return [];
    fallbackNames.push(name);
  } else {
    const localMap = contractsByFile.get(file);
    if (localMap && localMap.has(rawBase)) {
      return [{ file, name: rawBase }];
    }
    const symbolEntries = imports.symbols.get(rawBase) || [];
    if (symbolEntries.length > 0) {
      const refs = [];
      for (const entry of symbolEntries) {
        fallbackNames.push(entry.originalName);
        for (const importedFile of resolveImportFiles(file, entry.path)) {
          refs.push(...exportCandidates(importedFile, entry.originalName, new Set()));
        }
      }
      const unique = dedupeContractRefs(refs);
      if (unique.length === 1) return unique;
      if (unique.length > 1) return [];
    }
    const plainRefs = [];
    for (const importPath of imports.plain) {
      for (const importedFile of resolveImportFiles(file, importPath)) {
        plainRefs.push(...exportCandidates(importedFile, rawBase, new Set()));
      }
    }
    const uniquePlain = dedupeContractRefs(plainRefs);
    if (uniquePlain.length === 1) return uniquePlain;
    if (uniquePlain.length > 1) return [];
    fallbackNames.push(rawBase);
  }
  for (const name of fallbackNames) {
    const candidate = globalUniqueCandidate(name);
    if (candidate.length === 1) return candidate;
  }
  return [];
}

// Rule 5: transitive upgradeability across src/**/*.sol
const upgradeableKeys = new Set();
for (const contract of srcContracts) {
  if (isUpgradeableName(contract.name)) {
    upgradeableKeys.add(contract.file + '::' + contract.name);
  }
}

let changed = true;
while (changed) {
  changed = false;
  for (const contract of srcContracts) {
    const key = contract.file + '::' + contract.name;
    if (upgradeableKeys.has(key)) continue;
    let isUpgradeable = false;
    for (const rawBase of contract.bases) {
      const heuristicNames = baseHeuristicNames(contract.file, rawBase);
      if ([...heuristicNames].some((name) => isUpgradeableName(name))) {
        isUpgradeable = true;
        break;
      }
      for (const candidate of resolveBaseCandidates(contract.file, rawBase)) {
        if (upgradeableKeys.has(candidate.file + '::' + candidate.name)) {
          isUpgradeable = true;
          break;
        }
      }
      if (isUpgradeable) break;
    }
    if (isUpgradeable) {
      upgradeableKeys.add(key);
      changed = true;
    }
  }
}

const concreteUpgradeableKeys = new Set();
const abstractUpgradeableKeys = new Set();
for (const contract of srcContracts) {
  const key = contract.file + '::' + contract.name;
  if (!upgradeableKeys.has(key)) continue;
  if (contract.isAbstract) {
    abstractUpgradeableKeys.add(key);
  } else {
    concreteUpgradeableKeys.add(key);
  }
}

function collectUpgradeableAncestors(file, contract) {
  const concrete = new Set();
  const abstract = new Set();
  const visited = new Set();
  const stack = [];
  for (const rawBase of contract.bases) {
    for (const candidate of resolveBaseCandidates(file, rawBase)) {
      stack.push(candidate);
    }
  }
  while (stack.length > 0) {
    const candidate = stack.pop();
    const key = candidate.file + '::' + candidate.name;
    if (visited.has(key)) continue;
    visited.add(key);
    if (concreteUpgradeableKeys.has(key)) {
      concrete.add(candidate.name);
    } else if (abstractUpgradeableKeys.has(key)) {
      abstract.add(candidate.name);
    }
    const contractMap = contractsByFile.get(candidate.file);
    const record = contractMap ? contractMap.get(candidate.name) : null;
    if (!record) continue;
    for (const rawBase of record.bases) {
      for (const parent of resolveBaseCandidates(candidate.file, rawBase)) {
        if (!visited.has(parent.file + '::' + parent.name)) {
          stack.push(parent);
        }
      }
    }
  }
  return { concrete, abstract };
}

for (const entry of testContractsByFile) {
  const inTestMocks = entry.file.startsWith('test/mocks/');
  for (const contract of entry.contracts) {
    const ancestors = collectUpgradeableAncestors(entry.file, contract);
    const concreteHits = [...ancestors.concrete].sort(compareStrings);
    const abstractHits = [...ancestors.abstract].sort(compareStrings);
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
