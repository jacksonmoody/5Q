import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { GetObjectCommand, PutObjectCommand, S3ServiceException, type S3Client } from "@aws-sdk/client-s3";
import { ChecksumBoundUploadSigner } from "../src/aws-services.js";
import {
  completeUploadRequestSchema,
  uploadPartKey,
  uploadPartSchema,
} from "../src/contracts.js";
import { assembleUpload } from "../src/staged-upload.js";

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

test("an immutable completion reconstructs exactly the signed bytes and rejects substitutions", async (t) => {
  const directory = await mkdtemp(join(tmpdir(), "fiveq-parts-"));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const chunks = [Buffer.alloc(MiB, 1), Buffer.alloc(4 * MiB, 2), Buffer.alloc(145, 3)];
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
    async send(command: PutObjectCommand | GetObjectCommand) {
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
  await assemble("render.mp4");
  assert.deepEqual(await readFile(join(directory, "render.mp4")), bytes);
  await assert.rejects(assemble("wrong.mp4", { ...attempt, expectedByteLength: 1 }), { code: "object_manifest_mismatch" });
  const last = uploadPartKey(id, parts[2]!);
  keys.set(last, Buffer.alloc(145, 4));
  await assert.rejects(assemble("tampered.mp4"), { code: "upload_part_mismatch" });
  keys.delete(last);
  await assert.rejects(assemble("missing.mp4"), { code: "upload_part_missing" });
});
