import { createHash } from "node:crypto";
import { createWriteStream } from "node:fs";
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

// A versioned manifest is written by the API. Its immutable parts are addressed
// by attempt, index and checksum. No client-supplied object paths are followed.
export async function assembleUpload(
  client: S3Client,
  bucket: string,
  manifestVersion: string,
  attempt: Pick<ValidatorAttempt, "id" | "incomingKey" | "expectedByteLength" | "checksumSha256">,
  destination: string,
): Promise<void> {
  async function read(part?: UploadPart): Promise<Buffer> {
    const object = await client.send(new GetObjectCommand({
      Bucket: bucket,
      ...(part === undefined
        ? { Key: `${attempt.incomingKey}.parts`, VersionId: manifestVersion }
        : { Key: uploadPartKey(attempt.id, part) }),
      ChecksumMode: "ENABLED",
    })).catch((error: unknown) => {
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
    const data = Buffer.from(await object.Body.transformToByteArray());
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

  // Fetch at most four parts at a time and write them in order. Stream the
  // assembled file through the same checksum and media checks as a single PUT.
  const { parts } = manifest;
  async function* orderedBytes() {
    for (let i = 0; i < parts.length; i += 4) {
      yield* await Promise.all(parts.slice(i, i + 4).map(read));
    }
  }
  await pipeline(orderedBytes(), createWriteStream(destination, { flags: "wx" }));
}
