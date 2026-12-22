'use strict';

// Shared single source of truth for the spec-anchor baseline v2 schema,
// version constant, and anchor-key encoding. Used by both the gate's
// baseline-growth guard and the standalone spec-anchor checker.
// Pure validation and formatting only: no file I/O and no process exit.

const BASELINE_VERSION = 2;

function anchorKey(doc, anchor) {
  return doc + '\0' + anchor;
}

function formatAnchorKey(key) {
  return key.replace('\0', ' :: ');
}

function baselineError(code, message, index) {
  const err = new Error(message);
  err.code = code;
  if (index !== undefined) {
    err.index = index;
  }
  return err;
}

function parseBaseline(text) {
  let parsed;
  try {
    parsed = JSON.parse(text);
  } catch (err) {
    throw baselineError(
      'baseline_invalid_json',
      'invalid baseline JSON: ' + (err && err.message ? err.message : String(err))
    );
  }
  if (parsed === null || typeof parsed !== 'object' || Array.isArray(parsed)) {
    throw baselineError('baseline_not_object', 'baseline is not a JSON object');
  }
  if (parsed.version !== BASELINE_VERSION) {
    throw baselineError(
      'baseline_version_mismatch',
      'baseline version must be ' + BASELINE_VERSION
    );
  }
  if (!Array.isArray(parsed.unresolved_anchors)) {
    throw baselineError(
      'baseline_unresolved_anchors_not_array',
      'unresolved_anchors must be an array'
    );
  }
  const entries = [];
  for (let index = 0; index < parsed.unresolved_anchors.length; index += 1) {
    const entry = parsed.unresolved_anchors[index];
    if (entry === null || typeof entry !== 'object' || Array.isArray(entry)) {
      throw baselineError(
        'baseline_entry_not_object',
        'invalid unresolved_anchors entry',
        index
      );
    }
    if (typeof entry.doc !== 'string' || entry.doc.length === 0) {
      throw baselineError(
        'baseline_entry_doc_invalid',
        'invalid unresolved_anchors entry doc',
        index
      );
    }
    if (typeof entry.anchor !== 'string' || entry.anchor.length === 0) {
      throw baselineError(
        'baseline_entry_anchor_invalid',
        'invalid unresolved_anchors entry anchor',
        index
      );
    }
    if (typeof entry.reason !== 'string') {
      throw baselineError(
        'baseline_entry_reason_invalid',
        'invalid unresolved_anchors entry reason',
        index
      );
    }
    entries.push({ doc: entry.doc, anchor: entry.anchor, reason: entry.reason });
  }
  return { version: BASELINE_VERSION, unresolved_anchors: entries };
}

module.exports = {
  BASELINE_VERSION,
  anchorKey,
  formatAnchorKey,
  parseBaseline,
};
