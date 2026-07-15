import assert from "node:assert/strict";
import test from "node:test";
import {
  promotedVersionAction,
  requirePromotedVersionId,
} from "../src/validator.js";

test("ambiguous copies never adopt an unversioned current object", () => {
  assert.throws(() => requirePromotedVersionId(undefined));
  assert.throws(() => requirePromotedVersionId(""));
  assert.equal(requirePromotedVersionId("owned-version-id"), "owned-version-id");
});

test("ambiguous post-copy failures preserve only the exact committed version", () => {
  assert.equal(promotedVersionAction({
    attemptSucceeded: true,
    versionReferenced: true,
  }), "keepAndComplete");
  assert.equal(promotedVersionAction({
    attemptSucceeded: true,
    versionReferenced: false,
  }), "deleteAndComplete");
  assert.equal(promotedVersionAction({
    attemptSucceeded: false,
    versionReferenced: false,
  }), "deleteAndRetry");
  assert.equal(promotedVersionAction({
    attemptSucceeded: false,
    versionReferenced: true,
  }), "keepAndRetry");
});
