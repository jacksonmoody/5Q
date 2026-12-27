import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Readable } from "node:stream";
import test, { type TestContext } from "node:test";
import { setTimeout as wait } from "node:timers/promises";
import { GetObjectCommand, PutObjectCommand, S3ServiceException, type S3Client } from "@aws-sdk/client-s3";
import { ChecksumBoundUploadSigner } from "../src/aws-services.js";
import {
  completeUploadRequestSchema,
  uploadPartKey,
  uploadPartSchema,
} from "../src/contracts.js";
import { assembleUpload, writeVerifiedUpload } from "../src/staged-upload.js";

const MiB = 1_024 * 1_024;
const digest = (bytes: Buffer) => createHash("sha256").update(bytes).digest();
const part = (index: number, byteLength: number) => ({ index, byteLength, checksumSha256: "a".repeat(64) });

test("upload parts cover the 500 MiB limit exactly and only the final one may be short", () => {
  const parts = [part(0, MiB), ...Array.from({ length: 124 }, (_, i) => part(i + 1, 4 * MiB)), part(125, 3 * MiB)];
  const file = { byteLength: 500 * MiB, checksumSha256: "b".repeat(64), parts };
  assert.ok(completeUploadRequestSchema.safeParse(file).success);
  assert.ok(!uploadPartSchema.safeParse(part(125, 3 * MiB + 1)).success);
  assert.ok(!uploadPartSchema.safeParse(part(126, 1)).success);
  assert.ok(!uploadPartSchema.safeParse(part(0, MiB + 1)).success);
  assert.ok(!uploadPartSchema.safeParse(part(1, 4 * MiB + 1)).success);
  for (const malformed of [
    [], [part(0, 0)], parts.slice(1), parts.toReversed(),
    [part(0, MiB - 1), ...parts.slice(1)], [parts[0], parts[0], ...parts.slice(2)],
  ]) {
    assert.ok(!completeUploadRequestSchema.safeParse({ ...file, parts: malformed }).success);
  }
});

async function fixture(
  t: TestContext,
  partCount = 3,
  beforeRead?: (index: number, signal: AbortSignal) => Promise<void>,
) {
  const directory = await mkdtemp(join(tmpdir(), "fiveq-parts-"));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const chunks: Buffer[] = [
    Buffer.alloc(MiB, 1),
    ...Array.from({ length: partCount - 2 }, (_, i) => Buffer.alloc(4 * MiB, i + 2)),
    Buffer.alloc(145, partCount),
  ];
  const bytes = Buffer.concat(chunks);
  const id = "ad1ce717-c996-4cd7-bc05-5061f625da4c";
  const incomingKey = `incoming/${id}/frozen.mp4`;
  const attempt = { id, incomingKey, expectedByteLength: bytes.length, checksumSha256: digest(bytes).toString("hex") };
  const keys = new Map<string, Buffer>();
  const parts = chunks.map((data, index) => {
    const info = { index, byteLength: data.length, checksumSha256: digest(data).toString("hex") };
    keys.set(uploadPartKey(id, info), data);
    return info;
  });
  const manifest = { parts, checksumSha256: attempt.checksumSha256, byteLength: bytes.length };
  const mediaBucketName = "fiveq-test-media";
  const client = {
    async send(command: PutObjectCommand | GetObjectCommand, options: { abortSignal: AbortSignal }) {
      assert.equal(command.input.Bucket, mediaBucketName);
      const key = command.input.Key!;
      if (command instanceof PutObjectCommand) {
        assert.equal(key, incomingKey + ".parts");
        assert.equal(command.input.IfNoneMatch, "*");
        assert.equal(command.input.ServerSideEncryption, "AES256");
        assert.equal(command.input.ContentType, "application/json");
        assert.ok(Buffer.isBuffer(command.input.Body));
        assert.equal(command.input.ChecksumSHA256, digest(command.input.Body).toString("base64"));
        if (keys.has(key)) {
          throw new S3ServiceException({ name: "PreconditionFailed", $fault: "client", $metadata: { httpStatusCode: 412 } });
        }
        keys.set(key, command.input.Body);
        return {};
      }
      const isManifest = key === incomingKey + ".parts";
      assert.equal(command.input.ChecksumMode, "ENABLED");
      assert.equal(command.input.VersionId, isManifest ? "pinned-version" : undefined);
      const data = keys.get(key);
      if (!data) throw new S3ServiceException({ name: "AccessDenied", $fault: "client", $metadata: { httpStatusCode: 403 } });
      if (!isManifest && beforeRead) await beforeRead(chunks.indexOf(data), options.abortSignal);
      return {
        ContentLength: data.length,
        ServerSideEncryption: "AES256",
        ContentType: isManifest ? "application/json" : "video/mp4",
        Body: { transformToByteArray: async () => data },
        ChecksumSHA256: digest(data).toString("base64"),
      };
    },
  } as unknown as S3Client;
  const store = new ChecksumBoundUploadSigner({ mediaBucketName, uploadUrlTtlSeconds: 600 }, client);
  await store.complete(incomingKey, manifest);
  await store.complete(incomingKey, manifest);
  const assemble = (file: string, source = attempt) =>
    assembleUpload(client, mediaBucketName, "pinned-version", source, join(directory, file));
  return { assemble, attempt, directory, bytes, keys, parts, manifest };
}

test("an immutable completion reconstructs exactly the signed bytes and rejects substitutions", async (t) => {
  const { assemble, attempt, directory, bytes, keys, parts } = await fixture(t);
  await assemble("render.mp4");
  assert.deepEqual(await readFile(join(directory, "render.mp4")), bytes);
  await assert.rejects(assemble("wrong.mp4", { ...attempt, expectedByteLength: 1 }), { code: "object_manifest_mismatch" });
  const last = uploadPartKey(attempt.id, parts[2]!);
  keys.set(last, Buffer.alloc(145, 4));
  await assert.rejects(assemble("tampered.mp4"), { code: "upload_part_mismatch" });
  keys.delete(last);
  await assert.rejects(assemble("missing.mp4"), { code: "upload_part_missing" });
});

test("the download window refills before the slowest part finishes, preserving byte order", async (t) => {
  const fourth = Promise.withResolvers<void>();
  const started: number[] = [];
  let active = 0;
  let peak = 0;
  const { directory, assemble, bytes } = await fixture(t, 6, async (index) => {
    started.push(index);
    peak = Math.max(peak, ++active);
    if (index === 4) fourth.resolve();
    if (index === 3) await fourth.promise;
    await Promise.resolve();
    active--;
  });
  await assemble("ordered.mp4");
  assert.equal(peak, 4);
  assert.deepEqual(started, [0, 1, 2, 3, 4, 5]);
  assert.deepEqual(await readFile(join(directory, "ordered.mp4")), bytes);
});

test("a failed later part cancels earlier downloads and preserves the original error", async (t) => {
  const failure = new Error("lost connection");
  const started: number[] = [];
  const stopped: number[] = [];
  const { assemble } = await fixture(t, 6, async (index, signal) => {
    started.push(index);
    if (index === 2) throw failure;
    try {
      await wait(2_000, undefined, { signal });
    } finally {
      if (signal.aborted) stopped.push(index);
    }
  });
  await assert.rejects(assemble("interrupted.mp4"), (error) => error === failure);
  assert.deepEqual(started, [0, 1, 2, 3]);
  assert.deepEqual(stopped.sort(), [0, 1, 3]);
});

test("a local write error also stops any outstanding downloads", async (t) => {
  let started = 0;
  let stopped = 0;
  const { assemble } = await fixture(t, 6, async (_, signal) => {
    started++;
    try {
      await wait(2_000, undefined, { signal });
    } finally {
      if (signal.aborted) stopped++;
    }
  });
  await assert.rejects(assemble("missing/destination.mp4"), { code: "ENOENT" });
  assert.equal(stopped, started);
});

test("valid individual parts still require the frozen whole-file digest", async (t) => {
  const { assemble, attempt, keys, manifest } = await fixture(t);
  const checksumSha256 = "0".repeat(64);
  keys.set(attempt.incomingKey + ".parts", Buffer.from(JSON.stringify({ ...manifest, checksumSha256 })));
  await assert.rejects(assemble("mismatch.mp4", { ...attempt, checksumSha256 }), { code: "checksum_mismatch" });
});

test("single PUT streams enforce length and digest and cannot overwrite a file", async (t) => {
  const directory = await mkdtemp(join(tmpdir(), "fiveq-put-"));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const bytes = Buffer.from("the complete video");
  const attempt = { expectedByteLength: bytes.length, checksumSha256: digest(bytes).toString("hex") };
  const write = (file: string, data: Buffer) => writeVerifiedUpload(
    Readable.from([data.subarray(0, 3), data.subarray(3)]), join(directory, file), attempt,
  );
  await write("video.mp4", bytes);
  await assert.rejects(write("video.mp4", bytes), { code: "EEXIST" });
  assert.deepEqual(await readFile(join(directory, "video.mp4")), bytes);
  await assert.rejects(write("changed.mp4", Buffer.alloc(bytes.length)), { code: "checksum_mismatch" });
  await assert.rejects(write("short.mp4", bytes.subarray(1)), { code: "checksum_mismatch" });
  await assert.rejects(write("extra.mp4", Buffer.alloc(bytes.length + 1)), { code: "object_manifest_mismatch" });
});
