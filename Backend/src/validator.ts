import { createHash, randomUUID } from "node:crypto";
import { createReadStream, createWriteStream } from "node:fs";
import { unlink } from "node:fs/promises";
import { Readable } from "node:stream";
import { pipeline } from "node:stream/promises";
import {
  CopyObjectCommand,
  DeleteObjectCommand,
  GetObjectCommand,
  HeadObjectCommand,
  PutObjectCommand,
  S3Client,
} from "@aws-sdk/client-s3";
import type { S3Event, S3Handler, S3EventRecord } from "aws-lambda";
import { PushNotifier } from "./aws-services.js";
import { DataApiDatabase } from "./db/data-api.js";
import { PublicationRepository } from "./db/publication-repository.js";
import { FiveQRepository, type ValidatorAttempt } from "./db/repository.js";
import { DomainError } from "./errors.js";
import { deterministicReelId } from "./ids.js";
import {
  MediaValidationError,
  probeMedia,
  reelCoverFrameMs,
} from "./media-validation.js";
import { runtimeConfig } from "./runtime-config.js";
import { assembleUpload } from "./staged-upload.js";

const s3 = new S3Client({});

interface ValidatorDependencies {
  readonly repository: PublicationRepository;
  readonly profileRepository: FiveQRepository;
  readonly pushNotifier: PushNotifier;
}

let cachedDependencies: ValidatorDependencies | undefined;

export type PromotedVersionAction =
  | "keepAndComplete"
  | "deleteAndComplete"
  | "keepAndRetry"
  | "deleteAndRetry";

export function promotedVersionAction(reconciliation: {
  attemptSucceeded: boolean;
  versionReferenced: boolean;
}): PromotedVersionAction {
  if (reconciliation.attemptSucceeded) {
    return reconciliation.versionReferenced
      ? "keepAndComplete"
      : "deleteAndComplete";
  }
  return reconciliation.versionReferenced ? "keepAndRetry" : "deleteAndRetry";
}

export function requirePromotedVersionId(versionId: string | undefined): string {
  if (versionId === undefined || versionId.length === 0) {
    throw new Error(
      "Promotion did not return an owned object version; retry without adopting the current key.",
    );
  }
  return versionId;
}

function validatorDependencies(): ValidatorDependencies {
  if (cachedDependencies !== undefined) {
    return cachedDependencies;
  }
  const config = runtimeConfig();
  const database = new DataApiDatabase(config);
  const applications: Partial<Record<"sandbox" | "production", string>> = {};
  if (config.snsSandboxPlatformApplicationArn !== undefined) {
    applications.sandbox = config.snsSandboxPlatformApplicationArn;
  }
  if (config.snsProductionPlatformApplicationArn !== undefined) {
    applications.production = config.snsProductionPlatformApplicationArn;
  }
  cachedDependencies = {
    repository: new PublicationRepository(database, config),
    profileRepository: new FiveQRepository(database, config),
    pushNotifier: new PushNotifier(applications),
  };
  return cachedDependencies;
}

function validationHeartbeat(
  repository: PublicationRepository,
  eventId: string,
  claimToken: string,
  claimLeaseSeconds: number,
): { assertHealthy: () => void; stop: () => Promise<void> } {
  let failure: unknown;
  let pending: Promise<void> | undefined;
  const intervalMilliseconds = Math.max(
    5_000,
    Math.floor(claimLeaseSeconds * 1_000 / 3),
  );
  const timer = setInterval(() => {
    if (pending !== undefined || failure !== undefined) {
      return;
    }
    pending = repository.renewValidationClaim(eventId, claimToken)
      .then((renewed) => {
        if (!renewed) {
          failure = new Error("The media validation claim was lost.");
        }
      })
      .catch((error: unknown) => {
        failure = error;
      })
      .finally(() => {
        pending = undefined;
      });
  }, intervalMilliseconds);
  timer.unref();
  return {
    assertHealthy: () => {
      if (failure !== undefined) {
        throw failure;
      }
    },
    stop: async () => {
      clearInterval(timer);
      const current = pending;
      if (current !== undefined) {
        await current;
      }
    },
  };
}

async function fileSha256(filePath: string): Promise<string> {
  const hash = createHash("sha256");
  for await (const chunk of createReadStream(filePath)) {
    hash.update(chunk as Buffer);
  }
  return hash.digest("hex");
}

function decodedObjectKey(record: S3EventRecord): string {
  return decodeURIComponent(record.s3.object.key.replace(/\+/gu, " "));
}

async function downloadExactVersion(
  bucketName: string,
  objectKey: string,
  objectVersion: string,
  filePath: string,
  attempt: ValidatorAttempt,
): Promise<void> {
  const head = await s3.send(new HeadObjectCommand({
    Bucket: bucketName,
    Key: objectKey,
    VersionId: objectVersion,
    ChecksumMode: "ENABLED",
  }));
  const checksumHex = head.ChecksumSHA256 === undefined
    ? null
    : Buffer.from(head.ChecksumSHA256, "base64").toString("hex");
  if (
    head.ContentLength !== attempt.expectedByteLength
    || checksumHex !== attempt.checksumSha256
    || head.ContentType !== "video/mp4"
    || head.ServerSideEncryption !== "AES256"
  ) {
    throw new MediaValidationError(
      "object_manifest_mismatch",
      "The uploaded object does not match the frozen upload manifest.",
    );
  }
  const output = await s3.send(new GetObjectCommand({
    Bucket: bucketName,
    Key: objectKey,
    VersionId: objectVersion,
    ChecksumMode: "ENABLED",
  }));
  if (!(output.Body instanceof Readable)) {
    throw new MediaValidationError("object_stream_unavailable", "S3 did not return a readable object.");
  }
  await pipeline(output.Body, createWriteStream(filePath, { flags: "wx" }));
}

function copySource(bucketName: string, objectKey: string, objectVersion: string): string {
  const encodedKey = objectKey.split("/").map(encodeURIComponent).join("/");
  return `${bucketName}/${encodedKey}?versionId=${encodeURIComponent(objectVersion)}`;
}

async function processRecord(
  record: S3EventRecord,
  repository: PublicationRepository,
  profileRepository: FiveQRepository,
  pushNotifier: PushNotifier,
): Promise<void> {
  const config = runtimeConfig();
  const bucketName = record.s3.bucket.name;
  const objectKey = decodedObjectKey(record);
  const objectVersion = record.s3.object.versionId;
  if (bucketName !== config.mediaBucketName || !objectKey.startsWith("incoming/")) {
    return;
  }
  if (objectVersion === undefined || objectVersion.length === 0) {
    throw new Error("Versioned media event did not include an object version");
  }
  const attempt = await repository.claimValidationEvent({
    bucketName,
    objectKey,
    objectVersion,
    sequencer: record.s3.object.sequencer,
  });
  if (attempt === null) {
    return;
  }

  const temporaryPath = `/tmp/${attempt.id}-${randomUUID()}.mp4`;
  const heartbeat = validationHeartbeat(
    repository,
    attempt.eventId,
    attempt.claimToken,
    config.validationClaimLeaseSeconds,
  );
  let promotedKey: string | undefined;
  let promotedVersionId: string | undefined;
  try {
    const staged = objectKey.endsWith(".mp4.parts");
    if (staged) {
      await assembleUpload(s3, bucketName, objectVersion, attempt, temporaryPath);
    } else {
      await downloadExactVersion(bucketName, objectKey, objectVersion, temporaryPath, attempt);
    }
    if (await fileSha256(temporaryPath) !== attempt.checksumSha256) {
      throw new MediaValidationError("checksum_mismatch", "The downloaded media checksum differs.");
    }
    const probe = await probeMedia(temporaryPath, attempt.manifest);
    const coverFrameMs = reelCoverFrameMs(attempt.manifest);
    if (coverFrameMs < 0 || coverFrameMs >= probe.durationMs) {
      throw new MediaValidationError(
        "cover_frame_out_of_bounds",
        "The selected reel cover frame falls outside the validated media.",
      );
    }
    heartbeat.assertHealthy();
    const reelId = deterministicReelId(attempt.id);
    const publishedKey = `published/${reelId}/${attempt.checksumSha256}.mp4`;
    promotedKey = publishedKey;
    let copiedChecksum: string | undefined;
    if (staged) {
      const uploaded = await s3.send(new PutObjectCommand({
        Bucket: bucketName,
        Key: publishedKey,
        Body: createReadStream(temporaryPath),
        ContentType: "video/mp4",
        ContentLength: attempt.expectedByteLength,
        ChecksumSHA256: Buffer.from(attempt.checksumSha256, "hex").toString("base64"),
        ServerSideEncryption: "AES256",
      }));
      promotedVersionId = requirePromotedVersionId(uploaded.VersionId);
      copiedChecksum = uploaded.ChecksumSHA256;
    } else {
      const copy = await s3.send(new CopyObjectCommand({
        Bucket: bucketName,
        Key: publishedKey,
        CopySource: copySource(bucketName, objectKey, objectVersion),
        ChecksumAlgorithm: "SHA256",
        ServerSideEncryption: "AES256",
        MetadataDirective: "COPY",
      }));
      promotedVersionId = requirePromotedVersionId(copy.VersionId);
      copiedChecksum = copy.CopyObjectResult?.ChecksumSHA256;
    }
    if (
      copiedChecksum !== undefined
      && Buffer.from(copiedChecksum, "base64").toString("hex") !== attempt.checksumSha256
    ) {
      throw new MediaValidationError("copy_checksum_mismatch", "S3 reported a different promoted checksum.");
    }
    heartbeat.assertHealthy();
    const published = await repository.publishValidatedMedia(attempt.eventId, attempt, {
      objectVersion,
      publishedObjectVersion: promotedVersionId,
      publishedKey,
      byteLength: attempt.expectedByteLength,
      checksumSha256: attempt.checksumSha256,
      width: probe.width,
      height: probe.height,
      durationMs: probe.durationMs,
      coverFrameMs,
    });
    try {
      const endpoints = await profileRepository.pushEndpointsForProfiles(
        published.pushRecipientIds,
      );
      await pushNotifier.publish(
        endpoints,
        "reelPublished",
        `fiveq://reels/${published.reelId}`,
      );
    } catch {
      // The reel is committed. APNs remains an optional best-effort wake-up and
      // cannot roll back publication.
    }
  } catch (error) {
    if (error instanceof MediaValidationError || error instanceof DomainError) {
      if (promotedKey !== undefined && promotedVersionId !== undefined) {
        await s3.send(new DeleteObjectCommand({
          Bucket: bucketName,
          Key: promotedKey,
          VersionId: promotedVersionId,
        })).catch(() => undefined);
      }
      const code = error instanceof MediaValidationError ? error.code : error.code;
      await repository.failValidation(
        attempt.eventId,
        attempt.id,
        attempt.claimToken,
        code,
      );
      return;
    }
    if (promotedKey !== undefined && promotedVersionId !== undefined) {
      let reconciliation: {
        attemptSucceeded: boolean;
        versionReferenced: boolean;
      };
      try {
        reconciliation = await repository.reconcilePromotedVersion(
          attempt.id,
          promotedKey,
          promotedVersionId,
        );
      } catch {
        // A failed reconciliation cannot prove whether the transaction
        // committed. Preserve the exact object version for the next retry.
        throw error;
      }
      const action = promotedVersionAction(reconciliation);
      if (action === "deleteAndComplete" || action === "deleteAndRetry") {
        try {
          await s3.send(new DeleteObjectCommand({
            Bucket: bucketName,
            Key: promotedKey,
            VersionId: promotedVersionId,
          }));
        } catch {
          // The deterministic key will make this version noncurrent on a
          // successful retry, at which point the seven-day lifecycle removes it.
        }
      }
      if (action === "keepAndComplete" || action === "deleteAndComplete") {
        return;
      }
    }
    throw error;
  } finally {
    await heartbeat.stop();
    await unlink(temporaryPath).catch(() => undefined);
  }
}

export async function handleS3Event(event: S3Event): Promise<void> {
  const { repository, profileRepository, pushNotifier } = validatorDependencies();
  for (const record of event.Records) {
    await processRecord(record, repository, profileRepository, pushNotifier);
  }
}

export const handler: S3Handler = async (event) => handleS3Event(event);
