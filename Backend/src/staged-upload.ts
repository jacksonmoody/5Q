import { createHash } from "node:crypto";
import { createWriteStream } from "node:fs";
import { addAbortSignal, Readable, Transform } from "node:stream";
import { pipeline } from "node:stream/promises";
import {
  GetObjectCommand,
  S3ServiceException,
  type S3Client,
} from "@aws-sdk/client-s3";
import {
  completeUploadRequestSchema,
  uploadPartKey,
  type UploadPart,
} from "./contracts.js";
import type { ValidatorAttempt } from "./db/repository.js";
import { MediaValidationError } from "./media-validation.js";

const downloadWindow = 4;

// Hash the exact byte stream written to disk, in order, for both upload paths.
// No caller can probe or promote a file before the write and digest both finish.
export async function writeVerifiedUpload(
  source: AsyncIterable<Uint8Array>,
  destination: string,
  attempt: Pick<ValidatorAttempt, "expectedByteLength" | "checksumSha256">,
  downloads?: AbortController,
): Promise<void> {
  const hash = createHash("sha256");
  let length = 0;
  const verify = new Transform({
    transform(data: Buffer, _encoding, callback) {
      length += data.length;
      if (length > attempt.expectedByteLength) {
        callback(new MediaValidationError("object_manifest_mismatch", "The upload exceeds its frozen length."));
        return;
      }
      hash.update(data);
      callback(null, data);
    },
  });
  const output = createWriteStream(destination, { flags: "wx" });
  // A failed write must interrupt a generator blocked on a slow GET.
  if (downloads) output.once("error", (error) => downloads.abort(error));
  await pipeline(source, verify, output);
  if (length !== attempt.expectedByteLength || hash.digest("hex") !== attempt.checksumSha256) {
    throw new MediaValidationError("checksum_mismatch", "The downloaded media checksum differs.");
  }
}

// A versioned manifest is written by the API. Its immutable parts are addressed
// by attempt, index and checksum. No client-supplied object paths are followed.
export async function assembleUpload(
  client: S3Client,
  bucket: string,
  manifestVersion: string,
  attempt: Pick<ValidatorAttempt, "id" | "incomingKey" | "expectedByteLength" | "checksumSha256">,
  destination: string,
): Promise<void> {
  const downloads = new AbortController();
  async function read(part?: UploadPart): Promise<Buffer> {
    const object = await client.send(new GetObjectCommand({
      Bucket: bucket,
      ...(part === undefined
        ? { Key: `${attempt.incomingKey}.parts`, VersionId: manifestVersion }
        : { Key: uploadPartKey(attempt.id, part) }),
      ChecksumMode: "ENABLED",
    }), { abortSignal: downloads.signal }).catch((error: unknown) => {
      // The validator has no ListBucket permission. A missing key can
      // therefore be reported as AccessDenied as well as NoSuchKey.
      if (error instanceof S3ServiceException
        && (error.$metadata.httpStatusCode === 404 || error.$metadata.httpStatusCode === 403)) {
        throw new MediaValidationError("upload_part_missing", "Part of the uploaded video is missing.");
      }
      throw error;
    });
    if (!object.Body || object.ServerSideEncryption !== "AES256"
      || object.ContentLength === undefined || object.ContentLength < 1
      || (part === undefined
        ? object.ContentType !== "application/json" || object.ContentLength > 32 * 1_024
        : object.ContentType !== "video/mp4" || object.ContentLength !== part.byteLength)) {
      if (object.Body && "destroy" in object.Body) object.Body.destroy();
      throw new MediaValidationError("upload_part_invalid", "Invalid upload part metadata.");
    }
    if (object.Body instanceof Readable) addAbortSignal(downloads.signal, object.Body);
    const bytes = await object.Body.transformToByteArray();
    const data = Buffer.from(bytes.buffer, bytes.byteOffset, bytes.byteLength);
    const checksum = createHash("sha256").update(data).digest();
    if (data.length !== object.ContentLength || checksum.toString("base64") !== object.ChecksumSHA256
      || (part !== undefined && checksum.toString("hex") !== part.checksumSha256)) {
      throw new MediaValidationError("upload_part_mismatch", "Part of the upload differs from its manifest.");
    }
    return data;
  }

  const raw = await read();
  let manifest;
  try {
    manifest = completeUploadRequestSchema.parse(JSON.parse(raw.toString("utf8")));
  } catch {
    throw new MediaValidationError("invalid_upload_manifest", "The upload manifest is invalid.");
  }
  if (manifest.byteLength !== attempt.expectedByteLength || manifest.checksumSha256 !== attempt.checksumSha256) {
    throw new MediaValidationError("object_manifest_mismatch", "The upload does not match its frozen metadata.");
  }

  // A sliding window bounds BOTH in-flight reads and out-of-order results.
  // Refill as soon as the writer consumes one part, even if others are slow.
  const { parts } = manifest;
  const pending: Promise<Buffer>[] = [];
  async function* orderedBytes() {
    let next = 0;
    while (next < parts.length || pending.length > 0) {
      downloads.signal.throwIfAborted();
      while (next < parts.length && pending.length < downloadWindow) {
        const request = read(parts[next++]!);
        // A later part may fail before the first request finishes. Observe
        // every rejection immediately and cancel the other requests.
        request.catch((error: unknown) => downloads.abort(error));
        pending.push(request);
      }
      yield await pending.shift()!;
    }
  }
  try {
    await writeVerifiedUpload(orderedBytes(), destination, attempt, downloads);
  } catch (error) {
    downloads.abort(error);
    await Promise.allSettled(pending);
    throw downloads.signal.reason;
  }
}
