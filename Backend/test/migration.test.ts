import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";

const workflowMigration = readFileSync(
  new URL("../migrations/006_simplify_answer_workflow.sql", import.meta.url),
  "utf8",
);
const accentMigration = readFileSync(
  new URL("../migrations/007_transition_accent_color.sql", import.meta.url),
  "utf8",
);

test("migration 006 removes only the retired question and Activity structures", () => {
  assert.match(workflowMigration, /DROP TABLE app\.notifications/u);
  assert.match(workflowMigration, /DELETE FROM app\.questions\s+WHERE state = 'withdrawn'/u);
  assert.match(workflowMigration, /DROP CONSTRAINT questions_state_check/u);
  assert.match(
    workflowMigration,
    /CHECK \(state IN \('pending', 'answered', 'declined'\)\)/u,
  );
  assert.match(workflowMigration, /DROP INDEX app\.questions_asker_created_idx/u);
  assert.doesNotMatch(
    workflowMigration,
    /DROP (?:INDEX|CONSTRAINT)[^;]*questions_asker_id_idempotency_key_key/u,
  );
  assert.doesNotMatch(workflowMigration, /\bBEGIN\b|\bCOMMIT\b/u);
  assert.doesNotMatch(workflowMigration, /INSERT\s+INTO\s+app\.schema_migrations/u);
});

test("migration 007 replaces dipToBlack and requires bounded RGB storage", () => {
  assert.match(
    accentMigration,
    /UPDATE app\.reel_chapters\s+SET transition = 'colorDip'\s+WHERE transition = 'dipToBlack'/u,
  );
  assert.match(accentMigration, /UPDATE app\.publish_attempts AS attempt/u);
  assert.match(accentMigration, /SET manifest = jsonb_set\(/u);
  assert.match(accentMigration, /'transitionAccentColor'/u);
  for (const channel of ["red", "green", "blue"]) {
    assert.match(
      accentMigration,
      new RegExp(`transition_accent_${channel} smallint NOT NULL DEFAULT 0`, "u"),
    );
    assert.match(
      accentMigration,
      new RegExp(`transition_accent_${channel} BETWEEN 0 AND 255`, "u"),
    );
    assert.match(
      accentMigration,
      new RegExp(`ALTER COLUMN transition_accent_${channel} DROP DEFAULT`, "u"),
    );
  }
  assert.match(
    accentMigration,
    /CHECK \(transition IN \('cut', 'crossfade', 'colorDip'\)\)/u,
  );
  assert.match(
    accentMigration,
    /transition IN \('crossfade', 'colorDip'\) AND transition_duration_ms = 300/u,
  );
  assert.doesNotMatch(accentMigration, /\bBEGIN\b|\bCOMMIT\b/u);
  assert.doesNotMatch(accentMigration, /INSERT\s+INTO\s+app\.schema_migrations/u);
});
