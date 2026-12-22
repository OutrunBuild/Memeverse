#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat >&2 <<'EOF'
Usage: bash ./script/harness/check-adr.sh [--json] [--root <dir>]

Validates ADR files, their supersession links, the ADR index table, and the ADR template.
Numbered ADR files must not reference code: no source, script, or test filenames, relative source/test/script paths, or code anchors.
When orchestration_rules.adr.local_only is true and the ADR directory is absent, checks are skipped.
Paths are read from .harness/policy.json orchestration_rules.adr (dir, index, template, local_only).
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
            echo "[check-adr] ERROR: unknown argument: $1" >&2
            exit 2
            ;;
    esac
done

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
default_root="$(cd "$script_dir/../.." && pwd)"
root="${root_arg:-$default_root}"

if [ ! -d "$root" ]; then
    echo "[check-adr] ERROR: root directory does not exist: $root" >&2
    exit 2
fi
root="$(cd "$root" && pwd)"

CHECKER_COMMON_MODULE="$script_dir/lib/checker-common.js" \
ADR_FILENAME_MODULE="$script_dir/lib/adr-filename.js" \
CHECK_ADR_ROOT="$root" \
CHECK_ADR_JSON="$json_output" \
node <<'EOF'
'use strict';

const fs = require('fs');
const path = require('path');
const { createCheckerBase } = require(process.env.CHECKER_COMMON_MODULE);
const { matchAdrFilename } = require(process.env.ADR_FILENAME_MODULE);
const checkerBase = createCheckerBase({ label: 'check-adr', root: process.env.CHECK_ADR_ROOT });
const {
  root,
  failConfig,
  toPosix,
  compareStrings,
  isWithinRootReal,
  isPlainObject,
  statMaybe,
  readFileStrict,
  loadPolicyDocument,
} = checkerBase;
const jsonOutput = process.env.CHECK_ADR_JSON === '1';

const REQUIRED_KEYS = ['id', 'title', 'status', 'date'];
const ALLOWED_KEYS = new Set(['id', 'title', 'status', 'date', 'supersedes', 'superseded_by']);
const STATUSES = new Set(['proposed', 'accepted', 'rejected', 'superseded', 'deprecated']);
const REQUIRED_SECTIONS = ['Context', 'Decision', 'Consequences'];

function resolveRepoPath(value, label) {
  const normalized = value.replace(/\\/g, '/');
  if (normalized.startsWith('/') || path.isAbsolute(value) || normalized.split('/').includes('..')) {
    failConfig(label + ' must be a repository-relative path: ' + value);
  }
  const abs = path.resolve(root, normalized);
  if (abs !== root && !abs.startsWith(root + path.sep)) {
    failConfig(label + ' escapes repository root: ' + value);
  }
  return abs;
}

function loadAdrConfig() {
  const policyPath = path.join(root, '.harness/policy.json');
  const parsed = loadPolicyDocument(policyPath, { required: false });
  let config = {};
  if (parsed && parsed.orchestration_rules !== undefined) {
    const rules = parsed.orchestration_rules;
    if (!isPlainObject(rules)) {
      failConfig('invalid orchestration_rules in policy');
    }
    if (rules.adr !== undefined) {
      if (!isPlainObject(rules.adr)) {
        failConfig('invalid orchestration_rules.adr in policy');
      }
      config = rules.adr;
    }
  }

  const readPath = (key, fallback) => {
    let value = fallback;
    if (config[key] !== undefined) {
      if (typeof config[key] !== 'string' || config[key].length === 0) {
        failConfig('orchestration_rules.adr.' + key + ' must be a non-empty string');
      }
      value = config[key];
    }
    return resolveRepoPath(value, 'orchestration_rules.adr.' + key);
  };

  let localOnly = false;
  if (config.local_only !== undefined) {
    if (typeof config.local_only !== 'boolean') {
      failConfig('orchestration_rules.adr.local_only must be a boolean');
    }
    localOnly = config.local_only;
  }

  return {
    dir: readPath('dir', 'docs/adr'),
    index: readPath('index', 'docs/adr/README.md'),
    template: readPath('template', 'docs/adr/template.md'),
    localOnly,
  };
}

function normalizeLines(text) {
  return text.replace(/\r\n/g, '\n').replace(/\r/g, '\n').split('\n');
}

function parseScalar(raw) {
  const value = raw.trim();
  if (value.length >= 2 && value[0] === '"' && value[value.length - 1] === '"') {
    try {
      const parsed = JSON.parse(value);
      if (typeof parsed === 'string') return parsed;
    } catch (_err) {
      return value;
    }
    return value;
  }
  if (value.length >= 2 && value[0] === "'" && value[value.length - 1] === "'") {
    return value.slice(1, -1).replace(/''/g, "'");
  }
  return value;
}

function isValidDate(value) {
  const match = /^(\d{4})-(\d{2})-(\d{2})$/.exec(value);
  if (!match) return false;
  const year = Number(match[1]);
  const month = Number(match[2]);
  const day = Number(match[3]);
  if (year < 1 || month < 1 || month > 12 || day < 1) return false;
  const leap = (year % 4 === 0 && year % 100 !== 0) || year % 400 === 0;
  const daysInMonth = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][month - 1];
  return day <= daysInMonth;
}

const violations = [];

function addViolation(file, rule, message) {
  violations.push({ file, rule, message });
}

function parseFrontmatter(lines, rel, options) {
  const rule = options && options.rule ? options.rule : 'frontmatter';
  const isTemplate = Boolean(options && options.isTemplate);
  const result = { values: new Map(), fatal: false, bodyStart: null };
  if (lines.length === 0 || lines[0].trim() !== '---') {
    addViolation(rel, rule, 'missing YAML frontmatter opening ---');
    result.fatal = true;
    return result;
  }
  let closeIndex = -1;
  for (let index = 1; index < lines.length; index += 1) {
    if (lines[index].trim() === '---') {
      closeIndex = index;
      break;
    }
  }
  if (closeIndex === -1) {
    addViolation(rel, rule, 'missing YAML frontmatter closing ---');
    result.fatal = true;
    return result;
  }
  for (let index = 1; index < closeIndex; index += 1) {
    const raw = lines[index];
    const line = raw.trim();
    if (line.length === 0 || line.startsWith('#')) continue;
    const match = /^([A-Za-z_][A-Za-z0-9_]*)\s*:\s*(.*)$/.exec(line);
    if (!match) {
      addViolation(rel, rule, 'invalid frontmatter line: ' + line);
      continue;
    }
    const key = match[1];
    const value = match[2].trim();
    if (!isTemplate && !ALLOWED_KEYS.has(key)) {
      addViolation(rel, rule, 'unknown frontmatter key: ' + key);
    }
    if (result.values.has(key)) {
      addViolation(rel, rule, 'duplicate frontmatter key: ' + key);
      continue;
    }
    result.values.set(key, value);
  }
  result.bodyStart = closeIndex + 1;
  return result;
}

function parseArrayValue(raw, key, rel) {
  const value = raw.trim();
  if (/^\[\s*\]$/.test(value)) return [];
  const arrayPattern = /^\[\s*"(?:[^"\\]|\\.)*"(?:\s*,\s*"(?:[^"\\]|\\.)*")*\s*\]$/;
  if (!arrayPattern.test(value)) {
    addViolation(rel, 'frontmatter', key + ' must be [] or an inline double-quoted array such as ["ADR-0001", "ADR-0002"]');
    return null;
  }
  const values = [];
  let valid = true;
  const itemPattern = /"((?:[^"\\]|\\.)*)"/g;
  let match;
  while ((match = itemPattern.exec(value)) !== null) {
    let item;
    try {
      item = JSON.parse('"' + match[1] + '"');
    } catch (_err) {
      item = match[1];
    }
    if (!/^ADR-\d{4}$/.test(item)) {
      addViolation(rel, 'frontmatter', key + ' entries must be ADR ids like ADR-0001: ' + JSON.stringify(item));
      valid = false;
    }
    values.push(item);
  }
  return valid ? values : null;
}

const CODE_REFERENCE_PATTERNS = [
  {
    label: 'code anchor',
    pattern: /[A-Za-z0-9_][A-Za-z0-9_.\/-]*\.sol::[A-Za-z0-9_]+/g,
  },
  {
    label: 'source filename',
    pattern: /\b[A-Za-z0-9_]+\.sol\b/g,
  },
  {
    label: 'source/script path',
    pattern: /(^|[^A-Za-z0-9_.-])(src|test|script)\/[A-Za-z0-9_.\/-]+/g,
  },
  {
    label: 'script filename',
    pattern: /\b[A-Za-z0-9_][A-Za-z0-9_.-]*\.(?:sh|py|js|ts)\b/g,
  },
];

function checkCodeReferences(rel, lines) {
  for (let index = 0; index < lines.length; index += 1) {
    const line = lines[index];
    for (const { label, pattern } of CODE_REFERENCE_PATTERNS) {
      const re = new RegExp(pattern.source, pattern.flags);
      let match;
      while ((match = re.exec(line)) !== null) {
        if (match[0].length === 0) {
          re.lastIndex += 1;
          continue;
        }
        addViolation(
          rel,
          'code_reference',
          'line ' + (index + 1) + ': forbidden ' + label + ' reference: ' + match[0].trim()
        );
      }
    }
  }
}

function parseAdrFile(file) {
  const rel = file.rel;
  const text = readFileStrict(file.abs, 'ADR file');
  const lines = normalizeLines(text);
  checkCodeReferences(rel, lines);
  const fm = parseFrontmatter(lines, rel, { rule: 'frontmatter' });
  const record = {
    file,
    rel,
    expectedId: file.expectedId,
    id: null,
    idValid: false,
    title: null,
    titleValid: false,
    status: null,
    statusValid: false,
    date: null,
    dateValid: false,
    supersedes: [],
    supersededBy: [],
  };

  if (fm.values.has('id')) {
    const id = parseScalar(fm.values.get('id')).trim();
    if (!/^ADR-\d{4}$/.test(id)) {
      addViolation(rel, 'frontmatter', 'id must match ADR-NNNN: ' + JSON.stringify(id));
    } else {
      record.id = id;
      record.idValid = true;
      if (id !== file.expectedId) {
        addViolation(rel, 'frontmatter', 'id ' + id + ' does not match filename prefix ' + file.expectedId);
      }
    }
  }
  if (fm.values.has('title')) {
    const title = parseScalar(fm.values.get('title')).trim();
    if (title.length === 0) {
      addViolation(rel, 'frontmatter', 'title must be non-empty');
    } else {
      record.title = title;
      record.titleValid = true;
    }
  }
  if (fm.values.has('status')) {
    const status = parseScalar(fm.values.get('status')).trim();
    if (!STATUSES.has(status)) {
      addViolation(rel, 'frontmatter', 'status must be one of proposed|accepted|rejected|superseded|deprecated: ' + JSON.stringify(status));
    } else {
      record.status = status;
      record.statusValid = true;
    }
  }
  if (fm.values.has('date')) {
    const date = parseScalar(fm.values.get('date')).trim();
    if (!isValidDate(date)) {
      addViolation(rel, 'frontmatter', 'date must be a real YYYY-MM-DD calendar date: ' + JSON.stringify(date));
    } else {
      record.date = date;
      record.dateValid = true;
    }
  }
  for (const key of REQUIRED_KEYS) {
    if (!fm.values.has(key)) {
      addViolation(rel, 'frontmatter', 'missing required frontmatter key: ' + key);
    }
  }
  if (fm.values.has('supersedes')) {
    record.supersedes = parseArrayValue(fm.values.get('supersedes'), 'supersedes', rel);
  }
  if (fm.values.has('superseded_by')) {
    record.supersededBy = parseArrayValue(fm.values.get('superseded_by'), 'superseded_by', rel);
  } else {
    record.supersededBy = [];
  }

  if (!fm.fatal) {
    const bodyLines = lines.slice(fm.bodyStart);
    let h1Index = -1;
    for (let index = 0; index < bodyLines.length; index += 1) {
      if (/^#\s/.test(bodyLines[index].trim())) {
        h1Index = index;
        break;
      }
    }
    if (h1Index === -1) {
      addViolation(rel, 'heading', 'missing H1 heading');
    } else if (record.titleValid) {
      const expected = '# ADR-' + file.numStr + ': ' + record.title;
      const actual = bodyLines[h1Index].trim();
      if (actual !== expected) {
        addViolation(rel, 'heading', 'H1 heading must be exactly: ' + expected);
      }
    }

    for (const section of REQUIRED_SECTIONS) {
      let found = false;
      let hasContent = false;
      for (let index = 0; index < bodyLines.length; index += 1) {
        if (bodyLines[index].trim() !== '## ' + section) continue;
        found = true;
        for (let cursor = index + 1; cursor < bodyLines.length; cursor += 1) {
          const line = bodyLines[cursor];
          if (/^#{1,2}\s/.test(line)) break;
          if (/^#{3,6}\s/.test(line.trim())) continue;
          if (line.trim().length > 0) {
            hasContent = true;
            break;
          }
        }
        if (hasContent) break;
      }
      if (!found) {
        addViolation(rel, 'sections', 'missing required section: ## ' + section);
      } else if (!hasContent) {
        addViolation(rel, 'sections', 'section has no content: ## ' + section);
      }
    }
  }

  return record;
}

function parseTableCells(line) {
  let text = line.trim();
  if (!text.includes('|')) return null;
  if (text.startsWith('|')) text = text.slice(1);
  if (text.endsWith('|')) text = text.slice(0, -1);
  return text.split('|').map((cell) => cell.trim());
}

function validateIndex(indexPath, indexRel, records, findRecord) {
  const st = statMaybe(indexPath, 'ADR index');
  if (!st) {
    addViolation(indexRel, 'index', 'ADR index is missing: ' + indexRel);
    return;
  }
  if (!st.isFile()) {
    failConfig('ADR index path is not a file: ' + indexPath);
  }
  let real;
  try {
    real = fs.realpathSync(indexPath);
  } catch (_err) {
    failConfig('unable to resolve ADR index: ' + indexPath);
  }
  if (!isWithinRootReal(real)) {
    failConfig('ADR index escapes repository root: ' + indexRel);
  }
  const text = readFileStrict(indexPath, 'ADR index');
  const lines = normalizeLines(text);

  let headerIndex = -1;
  for (let index = 0; index < lines.length; index += 1) {
    const cells = parseTableCells(lines[index]);
    if (cells && cells.length === 5 && cells[0] === 'ID' && cells[1] === 'Title' && cells[2] === 'Status' && cells[3] === 'Date' && cells[4] === 'File') {
      headerIndex = index;
      break;
    }
  }
  if (headerIndex === -1) {
    addViolation(indexRel, 'index', 'index must contain table header columns: ID | Title | Status | Date | File');
    return;
  }

  const rows = [];
  for (let index = headerIndex + 1; index < lines.length; index += 1) {
    const trimmed = lines[index].trim();
    if (trimmed.length === 0 || !trimmed.includes('|')) break;
    const cells = parseTableCells(lines[index]);
    if (!cells) break;
    if (cells.every((cell) => /^:?-{3,}:?$/.test(cell))) continue;
    rows.push({ line: index + 1, cells });
  }

  const rowIdCounts = new Map();
  const presentIds = new Set();
  for (const row of rows) {
    const cells = row.cells;
    if (cells.length !== 5) {
      addViolation(indexRel, 'index', 'index row at line ' + row.line + ' must have 5 columns: ID | Title | Status | Date | File');
      continue;
    }
    const [rid, rtitle, rstatus, rdate, rfile] = cells;
    rowIdCounts.set(rid, (rowIdCounts.get(rid) || 0) + 1);
    presentIds.add(rid);
    const record = findRecord(rid);
    if (!record) {
      addViolation(indexRel, 'index', 'index row at line ' + row.line + ' references unknown ADR: ' + rid);
      continue;
    }
    const mismatches = [];
    const expectedRowId = record.idValid ? record.id : record.expectedId;
    if (rid !== expectedRowId) mismatches.push('ID');
    if (record.titleValid && rtitle !== record.title) mismatches.push('Title');
    if (record.statusValid && rstatus !== record.status) mismatches.push('Status');
    if (record.dateValid && rdate !== record.date) mismatches.push('Date');
    const fileLink = '[' + record.file.name + '](' + record.file.name + ')';
    if (!rfile.includes(fileLink)) mismatches.push('File');
    if (mismatches.length > 0) {
      addViolation(indexRel, 'index', 'index row at line ' + row.line + ' does not match ADR ' + record.expectedId + ' columns: ' + mismatches.join(', '));
    }
  }

  for (const [rid, count] of rowIdCounts) {
    if (count > 1) {
      addViolation(indexRel, 'index', 'duplicate index rows for ADR id: ' + rid);
    }
  }
  for (const record of records) {
    const hasRow = presentIds.has(record.expectedId) || (record.idValid && presentIds.has(record.id));
    if (!hasRow) {
      addViolation(indexRel, 'index', 'index table is missing a row for ADR ' + record.expectedId);
    }
  }
}

function validateTemplate(templatePath, templateRel) {
  const st = statMaybe(templatePath, 'ADR template');
  if (!st) {
    addViolation(templateRel, 'template', 'ADR template is missing: ' + templateRel);
    return;
  }
  if (!st.isFile()) {
    failConfig('ADR template path is not a file: ' + templatePath);
  }
  let real;
  try {
    real = fs.realpathSync(templatePath);
  } catch (_err) {
    failConfig('unable to resolve ADR template: ' + templatePath);
  }
  if (!isWithinRootReal(real)) {
    failConfig('ADR template escapes repository root: ' + templateRel);
  }
  const text = readFileStrict(templatePath, 'ADR template');
  const lines = normalizeLines(text);
  const fm = parseFrontmatter(lines, templateRel, { rule: 'template', isTemplate: true });
  for (const key of REQUIRED_KEYS) {
    if (!fm.values.has(key)) {
      addViolation(templateRel, 'template', 'template frontmatter missing required key: ' + key);
    }
  }
  if (!fm.fatal) {
    const bodyLines = lines.slice(fm.bodyStart);
    for (const section of REQUIRED_SECTIONS) {
      const found = bodyLines.some((line) => line.trim() === '## ' + section);
      if (!found) {
        addViolation(templateRel, 'template', 'template missing section: ## ' + section);
      }
    }
  }
}

const config = loadAdrConfig();

const dirRel = toPosix(path.relative(root, config.dir));
const indexRel = toPosix(path.relative(root, config.index));
const templateRel = toPosix(path.relative(root, config.template));

const dirStat = statMaybe(config.dir, 'ADR directory');
if (!dirStat) {
  if (config.localOnly) {
    const skippedSummary = { ok: true, checked_adrs: 0, adr_ids: [], violations: [], skipped: true };
    if (jsonOutput) {
      process.stdout.write(JSON.stringify(skippedSummary) + '\n');
    } else {
      process.stdout.write('adr check skipped: local-only ADR directory absent\n');
    }
    process.exit(0);
  }
  failConfig('ADR directory does not exist: ' + dirRel);
}
if (!dirStat.isDirectory()) {
  failConfig('ADR path is not a directory: ' + dirRel);
}
let dirReal;
try {
  dirReal = fs.realpathSync(config.dir);
} catch (_err) {
  failConfig('unable to resolve ADR directory: ' + dirRel);
}
if (!isWithinRootReal(dirReal)) {
  failConfig('ADR directory escapes repository root: ' + dirRel);
}

let entries;
try {
  entries = fs.readdirSync(config.dir, { withFileTypes: true });
} catch (err) {
  failConfig('unable to traverse ADR directory: ' + dirRel + ' (' + (err && err.message ? err.message : String(err)) + ')');
}
entries.sort((a, b) => compareStrings(a.name, b.name));

const adrFiles = [];
for (const entry of entries) {
  const name = entry.name;
  if (!name.endsWith('.md')) continue;
  const full = path.join(config.dir, name);
  const rel = toPosix(path.relative(root, full));
  if (!entry.isFile() && !entry.isSymbolicLink()) continue;
  if (entry.isSymbolicLink()) {
    let st;
    try {
      st = fs.statSync(full);
    } catch (err) {
      failConfig('unable to access ADR entry: ' + rel + ' (' + (err && err.message ? err.message : String(err)) + ')');
    }
    if (!st.isFile()) continue;
    let real;
    try {
      real = fs.realpathSync(full);
    } catch (_err) {
      failConfig('unable to resolve ADR entry: ' + rel);
    }
    if (!isWithinRootReal(real)) {
      addViolation(rel, 'path_escape', 'ADR entry escapes repository root');
      continue;
    }
  }
  if (full === config.index || full === config.template || name === 'README.md' || name === 'template.md') {
    continue;
  }
  const match = matchAdrFilename(name);
  if (!match) {
    addViolation(rel, 'invalid_filename', 'ADR filename must match NNNN-lowercase-kebab.md: ' + name);
    continue;
  }
  adrFiles.push({
    name,
    rel,
    abs: full,
    numStr: match[1],
    num: Number(match[1]),
    expectedId: 'ADR-' + match[1],
  });
}

const groups = new Map();
for (const file of adrFiles) {
  if (!groups.has(file.num)) groups.set(file.num, []);
  groups.get(file.num).push(file);
}
const sortedNums = Array.from(groups.keys()).sort((a, b) => a - b);
let expectedNum = 1;
for (const num of sortedNums) {
  const list = groups.get(num);
  const numLabel = String(num).padStart(4, '0');
  if (num !== expectedNum) {
    addViolation(
      list[0].rel,
      'id_sequence',
      'ADR number ' + numLabel + ' found where ' + String(expectedNum).padStart(4, '0') + ' was expected'
    );
  }
  for (let index = 1; index < list.length; index += 1) {
    addViolation(list[index].rel, 'id_sequence', 'duplicate ADR number ' + numLabel);
  }
  expectedNum = num + 1;
}

const records = [];
for (const file of adrFiles) {
  records.push(parseAdrFile(file));
}

function findRecord(id) {
  for (const record of records) {
    if (record.expectedId === id) return record;
  }
  for (const record of records) {
    if (record.idValid && record.id === id) return record;
  }
  return null;
}

for (const record of records) {
  const currentId = record.expectedId;
  if (Array.isArray(record.supersedes)) {
    for (const targetId of record.supersedes) {
      if (targetId === currentId || (record.idValid && targetId === record.id)) {
        addViolation(record.rel, 'supersession', 'ADR cannot supersede itself: ' + targetId);
        continue;
      }
      const target = findRecord(targetId);
      if (!target) {
        addViolation(record.rel, 'supersession', 'supersedes references unknown ADR: ' + targetId);
        continue;
      }
      if (target.status !== 'superseded') {
        addViolation(record.rel, 'supersession', 'ADR ' + targetId + ' superseded by ' + currentId + ' must have status superseded');
      }
      if (!Array.isArray(target.supersededBy) || !target.supersededBy.includes(currentId)) {
        addViolation(record.rel, 'supersession', 'ADR ' + targetId + ' superseded_by must include ' + currentId);
      }
    }
  }
  if (Array.isArray(record.supersededBy)) {
    if (record.supersededBy.length > 0 && record.status !== 'superseded') {
      addViolation(record.rel, 'supersession', 'non-empty superseded_by requires status superseded');
    }
    if (record.status === 'superseded' && record.supersededBy.length === 0) {
      addViolation(record.rel, 'supersession', 'status superseded requires non-empty superseded_by');
    }
    for (const targetId of record.supersededBy) {
      if (targetId === currentId || (record.idValid && targetId === record.id)) {
        addViolation(record.rel, 'supersession', 'ADR cannot be superseded by itself: ' + targetId);
        continue;
      }
      const target = findRecord(targetId);
      if (!target) {
        addViolation(record.rel, 'supersession', 'superseded_by references unknown ADR: ' + targetId);
        continue;
      }
      if (!Array.isArray(target.supersedes) || !target.supersedes.includes(currentId)) {
        addViolation(record.rel, 'supersession', 'ADR ' + targetId + ' supersedes must include ' + currentId);
      }
    }
  }
}

const graph = new Map();
for (const record of records) {
  if (!Array.isArray(record.supersedes)) continue;
  const edges = graph.get(record.expectedId) || [];
  for (const targetId of record.supersedes) {
    const target = findRecord(targetId);
    if (!target) continue;
    if (target.expectedId === record.expectedId) continue;
    edges.push(target.expectedId);
  }
  graph.set(record.expectedId, edges);
}
const visitState = new Map();
function detectCycle(node) {
  visitState.set(node, 1);
  const edges = graph.get(node) || [];
  for (const next of edges) {
    if (visitState.get(next) === 1) {
      const record = findRecord(node);
      if (record) {
        addViolation(record.rel, 'supersession', 'supersession cycle detected: ' + node + ' -> ' + next);
      }
    } else if (!visitState.get(next)) {
      detectCycle(next);
    }
  }
  visitState.set(node, 2);
}
for (const node of graph.keys()) {
  if (!visitState.get(node)) detectCycle(node);
}

validateIndex(config.index, indexRel, records, findRecord);
validateTemplate(config.template, templateRel);

violations.sort((a, b) =>
  compareStrings(a.file + '\0' + a.rule + '\0' + a.message, b.file + '\0' + b.rule + '\0' + b.message)
);

const adrIds = Array.from(
  new Set(records.map((record) => (record.idValid ? record.id : record.expectedId)))
).sort(compareStrings);

const summary = {
  ok: violations.length === 0,
  checked_adrs: adrFiles.length,
  adr_ids: adrIds,
  violations,
};

if (jsonOutput) {
  process.stdout.write(JSON.stringify(summary) + '\n');
} else if (summary.ok) {
  process.stdout.write('adr check ok: adrs=' + summary.checked_adrs + ' ids=' + adrIds.join(',') + '\n');
} else {
  for (const violation of violations) {
    console.error(violation.file + ' [' + violation.rule + '] ' + violation.message);
  }
  process.stdout.write('adr check failed: violations=' + violations.length + ' adrs=' + summary.checked_adrs + '\n');
}

process.exit(summary.ok ? 0 : 1);
EOF
