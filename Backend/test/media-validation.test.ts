import assert from "node:assert/strict";
import { mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import type { CreatePublishAttemptRequest } from "../src/contracts.js";
import {
  isTransientMediaToolFailure,
  MediaValidationError,
  reelCoverFrameMs,
  validateMediaDuration,
  verifyProgressiveMp4,
} from "../src/media-validation.js";

test("ffprobe timeouts and spawn failures remain retryable infrastructure errors", () => {
  assert.equal(isTransientMediaToolFailure(Object.assign(new Error("timed out"), {
    code: null,
    killed: true,
    signal: "SIGTERM",
  })), true);
  assert.equal(isTransientMediaToolFailure(Object.assign(new Error("missing binary"), {
    code: "ENOENT",
  })), true);
  assert.equal(isTransientMediaToolFailure(Object.assign(new Error("invalid media"), {
    code: 1,
    killed: false,
    signal: null,
  })), false);
});

function atom(type: string, payload = Buffer.alloc(0)): Buffer {
  const header = Buffer.alloc(8);
  header.writeUInt32BE(header.length + payload.length, 0);
  header.write(type, 4, 4, "ascii");
  return Buffer.concat([header, payload]);
}

async function withMp4(
  bytes: Buffer,
  assertion: (path: string) => Promise<void>,
): Promise<void> {
  const directory = await mkdtemp(join(tmpdir(), "fiveq-mp4-"));
  const path = join(directory, "fixture.mp4");
  try {
    await writeFile(path, bytes);
    await assertion(path);
  } finally {
    await rm(directory, { recursive: true, force: true });
  }
}

test("progressive MP4 verification requires moov before mdat", async () => {
  await withMp4(Buffer.concat([atom("ftyp"), atom("moov"), atom("mdat")]), async (path) => {
    await verifyProgressiveMp4(path);
  });
  await withMp4(Buffer.concat([atom("ftyp"), atom("mdat"), atom("moov")]), async (path) => {
    await assert.rejects(
      verifyProgressiveMp4(path),
      (error: unknown) => error instanceof MediaValidationError
        && error.code === "mp4_not_progressive",
    );
  });
});

test("progressive MP4 verification rejects truncated atom tables", async () => {
  const malformed = Buffer.alloc(8);
  malformed.writeUInt32BE(32, 0);
  malformed.write("moov", 4, 4, "ascii");
  await withMp4(malformed, async (path) => {
    await assert.rejects(
      verifyProgressiveMp4(path),
      (error: unknown) => error instanceof MediaValidationError
        && error.code === "invalid_mp4_atoms",
    );
  });
});

const legacy: CreatePublishAttemptRequest = {
  chapters: [{
    position: 1,
    questionId: "11111111-1111-4111-8111-111111111111",
    titleCardDurationMs: 3_000,
    answerDurationMs: 8_000,
    transitionDurationMs: 0,
    totalDurationMs: 11_000,
    theme: "light",
    transition: "cut",
    transitionAccentColor: { red: 43, green: 120, blue: 183 },
    coverFrameMs: 1_250,
  }],
};
const branded: CreatePublishAttemptRequest = { ...legacy, endCardDurationMs: 2_000 };

test("the cover offsets the answer-relative frame by its title card only", () => {
  assert.equal(reelCoverFrameMs(legacy), 4_250);
  assert.equal(reelCoverFrameMs(branded), 4_250);
});

test("the media must match the frozen timeline, including exactly one declared end card", () => {
  for (const durationMs of [10_000, 11_000, 12_000]) {
    validateMediaDuration(durationMs, legacy);
  }
  for (const durationMs of [12_900, 13_000, 13_100]) {
    validateMediaDuration(durationMs, branded);
  }
  for (const durationMs of [9_999, 12_001, 13_000]) {
    assert.throws(() => validateMediaDuration(durationMs, legacy), { code: "timeline_mismatch" });
  }
  for (const durationMs of [11_000, 12_899, 13_101, 15_000]) {
    assert.throws(() => validateMediaDuration(durationMs, branded), { code: "timeline_mismatch" });
  }
  for (const durationMs of [Number.NaN, 0, 600_001]) {
    assert.throws(() => validateMediaDuration(durationMs, branded), { code: "invalid_duration" });
  }
});

test("the exported MP4 may reach ten minutes but frame rounding cannot push it past the limit", () => {
  const fullLength = {
    ...branded,
    chapters: branded.chapters.map((chapter) => ({
      ...chapter, answerDurationMs: 595_000, totalDurationMs: 598_000,
    })),
  };
  validateMediaDuration(600_000, fullLength);
  assert.throws(() => validateMediaDuration(600_001, fullLength), {
    code: "invalid_duration", message: /10 minutes/u,
  });
});
