import { randomUUID } from "node:crypto";
import {
  createPublishAttemptRequestSchema,
  manifestDurationMs,
  publishAttemptSchema,
  uploadPartOffset,
  type CreatePublishAttemptRequest,
  type CreateUploadRequest,
  type PublishAttempt,
  type UploadPart,
} from "../contracts.js";
import { DomainError, ValidationClaimBusyError } from "../errors.js";
import { deterministicReelId } from "../ids.js";
import type { RuntimeConfig } from "../runtime-config.js";
import { stableRequestHash } from "../security.js";
import type { Database, DatabaseTransaction } from "./data-api.js";
import type { ValidatedMedia, ValidatorAttempt } from "./repository.js";

type Row = Record<string, unknown>;

function requiredString(row: Row, key: string): string {
  const value = row[key];
  if (typeof value !== "string") {
    throw new Error(`Database result is missing string field ${key}`);
  }
  return value;
}

function nullableString(row: Row, key: string): string | null {
  const value = row[key];
  if (value === null || value === undefined) {
    return null;
  }
  if (typeof value !== "string") {
    throw new Error(`Database result has invalid field ${key}`);
  }
  return value;
}

function requiredNumber(row: Row, key: string): number {
  const value = row[key];
  if (typeof value === "number") {
    return value;
  }
  if (typeof value === "string" && /^\d+$/.test(value)) {
    return Number(value);
  }
  throw new Error(`Database result is missing numeric field ${key}`);
}

function requiredBoolean(row: Row, key: string): boolean {
  const value = row[key];
  if (typeof value !== "boolean") {
    throw new Error(`Database result is missing boolean field ${key}`);
  }
  return value;
}

function jsonColumn(row: Row, key: string): unknown {
  const value = row[key];
  return typeof value === "string" ? JSON.parse(value) : value;
}

function first<RowType extends Row>(rows: RowType[]): RowType {
  const row = rows[0];
  if (row === undefined) {
    throw new Error("Expected the database statement to return one row");
  }
  return row;
}

function attemptProjection(alias: string): string {
  return `${alias}.manifest || jsonb_build_object(
    'id', ${alias}.id::text,
    'state', ${alias}.state,
    'leaseExpiresAt', ${alias}.lease_expires_at,
    'expectedByteLength', ${alias}.expected_byte_length,
    'checksumSha256', ${alias}.checksum_sha256,
    'reelId', ${alias}.reel_id::text,
    'errorCode', ${alias}.error_code,
    'createdAt', ${alias}.created_at,
    'updatedAt', ${alias}.updated_at
  )`;
}

export class PublicationRepository {
  public constructor(
    private readonly database: Database,
    private readonly config: Pick<
      RuntimeConfig,
      | "publishLeaseSeconds"
      | "uploadLeaseSeconds"
      | "validationClaimLeaseSeconds"
      | "maxReelBytes"
      | "maxUserPublishedBytes"
      | "maxAccountPublishedBytes"
    >,
  ) {}

  private async profileIdForSubject(
    subject: string,
    executor: DatabaseTransaction = this.database,
  ): Promise<string> {
    const rows = await executor.query<Row>(`
      SELECT id::text AS "id"
      FROM app.profiles
      WHERE cognito_sub = :subject AND account_state = 'active'
        AND handle IS NOT NULL AND display_name IS NOT NULL
      LIMIT 1
    `, { subject });
    const row = rows[0];
    if (row === undefined) {
      throw new DomainError(403, "profile_required", "Complete profile onboarding first.");
    }
    return requiredString(row, "id");
  }

  private async attemptForCreator(
    creatorId: string,
    attemptId: string,
    executor: DatabaseTransaction = this.database,
    lock = false,
  ): Promise<PublishAttempt> {
    const rows = await executor.query<Row>(`
      SELECT ${attemptProjection("attempt")} AS "attempt"
      FROM app.publish_attempts attempt
      WHERE attempt.id = CAST(:attemptId AS uuid)
        AND attempt.creator_id = CAST(:creatorId AS uuid)
      ${lock ? "FOR UPDATE" : ""}
    `, { creatorId, attemptId });
    const row = rows[0];
    if (row === undefined) {
      throw new DomainError(404, "publish_attempt_not_found", "The publish attempt does not exist.");
    }
    return publishAttemptSchema.parse(jsonColumn(row, "attempt"));
  }

  public async getAttempt(subject: string, attemptId: string): Promise<PublishAttempt> {
    const creatorId = await this.profileIdForSubject(subject);
    await this.database.transaction(async (transaction) => {
      const attempt = await this.attemptForCreator(
        creatorId,
        attemptId,
        transaction,
        true,
      );
      if (
        (attempt.state === "waitingForUpload" || attempt.state === "validating")
        && new Date(attempt.leaseExpiresAt).getTime() <= Date.now()
      ) {
        await transaction.query(`
          UPDATE app.publish_attempts SET
            state = 'expired', error_code = 'publish_attempt_expired', updated_at = now()
          WHERE id = CAST(:attemptId AS uuid)
        `, { attemptId });
        await transaction.query(`
          UPDATE app.questions SET
            reserved_by_attempt_id = NULL, reserved_until = NULL,
            version = version + 1, updated_at = now()
          WHERE reserved_by_attempt_id = CAST(:attemptId AS uuid) AND state = 'pending'
        `, { attemptId });
      }
    });
    return this.attemptForCreator(creatorId, attemptId);
  }

  public async createAttempt(
    subject: string,
    request: CreatePublishAttemptRequest,
    idempotencyKey: string,
  ): Promise<PublishAttempt> {
    const creatorId = await this.profileIdForSubject(subject);
    const requestHash = stableRequestHash(request);
    let attemptId = "";
    await this.database.transaction(async (transaction) => {
      await transaction.query(`
        SELECT pg_advisory_xact_lock(hashtext(:lockKey)) AS "locked"
      `, { lockKey: `publish:${creatorId}:${idempotencyKey}` });
      const existing = await transaction.query<Row>(`
        SELECT id::text AS "id", request_hash AS "requestHash", manifest
        FROM app.publish_attempts
        WHERE creator_id = CAST(:creatorId AS uuid)
          AND idempotency_key = :idempotencyKey
        FOR UPDATE
      `, { creatorId, idempotencyKey });
      if (existing[0] !== undefined) {
        // Older attempts hashed the original, potentially uppercase iOS UUIDs.
        // Allow their replay only when the complete normalized manifest matches.
        if (
          requiredString(existing[0], "requestHash") !== requestHash
          && stableRequestHash(createPublishAttemptRequestSchema.parse(
            jsonColumn(existing[0], "manifest"),
          )) !== requestHash
        ) {
          throw new DomainError(
            409,
            "idempotency_conflict",
            "This Idempotency-Key was already used for a different publish manifest.",
          );
        }
        attemptId = requiredString(existing[0], "id");
        return;
      }

      await transaction.query(`
        SELECT pg_advisory_xact_lock(hashtext('fiveq-media-quota')) AS "locked"
      `);
      const currentUsage = await transaction.query<Row>(`
        WITH published AS (
          SELECT owner_id, byte_length FROM app.media_assets WHERE state = 'published'
        ), active AS (
          SELECT creator_id AS owner_id, expected_byte_length AS byte_length
          FROM app.publish_attempts
          WHERE state IN ('waitingForUpload', 'validating')
            AND lease_expires_at > now()
            AND expected_byte_length IS NOT NULL
        ), reserved AS (
          SELECT * FROM published UNION ALL SELECT * FROM active
        )
        SELECT
          COALESCE(sum(byte_length) FILTER (
            WHERE owner_id = CAST(:creatorId AS uuid)
          ), 0) AS "userBytes",
          COALESCE(sum(byte_length), 0) AS "accountBytes"
        FROM reserved
      `, { creatorId });
      const usage = currentUsage[0] ?? {};
      if (requiredNumber(usage, "userBytes") >= this.config.maxUserPublishedBytes) {
        throw new DomainError(
          409,
          "user_media_quota_reached",
          "The account media quota was reached.",
        );
      }
      if (requiredNumber(usage, "accountBytes") >= this.config.maxAccountPublishedBytes) {
        throw new DomainError(
          503,
          "service_media_quota_reached",
          "Publishing is temporarily unavailable.",
        );
      }

      const sortedQuestionIds = request.chapters
        .map((chapter) => chapter.questionId)
        .toSorted();
      const placeholders = sortedQuestionIds.map((_, index) => `CAST(:question${index} AS uuid)`);
      const questionParameters: Record<string, string> = {};
      sortedQuestionIds.forEach((id, index) => {
        questionParameters[`question${index}`] = id;
      });
      const questions = await transaction.query<Row>(`
        SELECT id::text AS "id", recipient_id::text AS "recipientId", state,
               reserved_by_attempt_id::text AS "reservedByAttemptId",
               reserved_until AS "reservedUntil"
        FROM app.questions
        WHERE id IN (${placeholders.join(", ")})
        ORDER BY id
        FOR UPDATE
      `, questionParameters);
      if (questions.length !== sortedQuestionIds.length) {
        throw new DomainError(409, "question_unavailable", "One or more questions are unavailable.");
      }
      for (const question of questions) {
        if (
          requiredString(question, "recipientId") !== creatorId
          || requiredString(question, "state") !== "pending"
        ) {
          throw new DomainError(409, "question_unavailable", "One or more questions are unavailable.");
        }
        const reservedByAttemptId = nullableString(question, "reservedByAttemptId");
        const reservedUntil = nullableString(question, "reservedUntil");
        if (
          reservedByAttemptId !== null
          && reservedUntil !== null
          && new Date(reservedUntil).getTime() > Date.now()
        ) {
          throw new DomainError(409, "question_reserved", "One or more questions are being answered.");
        }
      }

      const musicTrackIds = request.chapters
        .map((chapter) => chapter.musicTrackId)
        .filter((id): id is string => id !== undefined && id !== null);
      if (musicTrackIds.length > 0) {
        const uniqueMusicIds = [...new Set(musicTrackIds)];
        const musicPlaceholders = uniqueMusicIds.map((_, index) => `CAST(:music${index} AS uuid)`);
        const musicParameters: Record<string, string> = {};
        uniqueMusicIds.forEach((id, index) => {
          musicParameters[`music${index}`] = id;
        });
        const active = await transaction.query<Row>(`
          SELECT id::text AS "id" FROM app.audio_tracks
          WHERE active = true AND id IN (${musicPlaceholders.join(", ")})
        `, musicParameters);
        if (active.length !== uniqueMusicIds.length) {
          throw new DomainError(422, "music_track_unavailable", "A selected music track is unavailable.");
        }
      }

      attemptId = randomUUID();
      await transaction.query(`
        INSERT INTO app.publish_attempts (
          id, creator_id, idempotency_key, request_hash, manifest, lease_expires_at
        ) VALUES (
          CAST(:attemptId AS uuid), CAST(:creatorId AS uuid), :idempotencyKey,
          :requestHash, CAST(:manifest AS jsonb),
          now() + (:leaseSeconds * interval '1 second')
        )
      `, {
        attemptId, creatorId, idempotencyKey, requestHash,
        manifest: JSON.stringify(request),
        leaseSeconds: this.config.publishLeaseSeconds,
      });
      await transaction.query(`
        UPDATE app.questions SET
          reserved_by_attempt_id = CAST(:attemptId AS uuid),
          reserved_until = now() + (:leaseSeconds * interval '1 second'),
          version = version + 1,
          updated_at = now()
        WHERE id IN (${placeholders.join(", ")})
      `, {
        ...questionParameters,
        attemptId,
        leaseSeconds: this.config.publishLeaseSeconds,
      });
    });
    return this.attemptForCreator(creatorId, attemptId);
  }

  public async renewAttempt(subject: string, attemptId: string): Promise<PublishAttempt> {
    const creatorId = await this.profileIdForSubject(subject);
    await this.database.transaction(async (transaction) => {
      const attempt = await this.attemptForCreator(creatorId, attemptId, transaction, true);
      if (attempt.state !== "waitingForUpload" && attempt.state !== "validating") {
        throw new DomainError(409, "publish_attempt_not_active", "The publish attempt is not active.");
      }
      if (new Date(attempt.leaseExpiresAt).getTime() <= Date.now()) {
        throw new DomainError(409, "publish_attempt_expired", "The publish lease expired.");
      }
      const leaseSeconds = attempt.expectedByteLength !== null
        && attempt.checksumSha256 !== null
        ? this.config.uploadLeaseSeconds
        : this.config.publishLeaseSeconds;
      const updated = await transaction.query<Row>(`
        UPDATE app.questions SET
          reserved_until = GREATEST(
            reserved_until,
            now() + (:leaseSeconds * interval '1 second')
          ),
          version = version + 1,
          updated_at = now()
        WHERE reserved_by_attempt_id = CAST(:attemptId AS uuid)
          AND state = 'pending'
        RETURNING id::text AS "id"
      `, { attemptId, leaseSeconds });
      if (updated.length !== attempt.chapters.length) {
        throw new DomainError(409, "question_reservation_lost", "A question reservation was lost.");
      }
      await transaction.query(`
        UPDATE app.publish_attempts SET
          lease_expires_at = GREATEST(
            lease_expires_at,
            now() + (:leaseSeconds * interval '1 second')
          ),
          updated_at = now()
        WHERE id = CAST(:attemptId AS uuid)
      `, { attemptId, leaseSeconds });
    });
    return this.attemptForCreator(creatorId, attemptId);
  }

  public async cancelAttempt(subject: string, attemptId: string): Promise<PublishAttempt> {
    const creatorId = await this.profileIdForSubject(subject);
    await this.database.transaction(async (transaction) => {
      const attempt = await this.attemptForCreator(creatorId, attemptId, transaction, true);
      if (attempt.state === "canceled") {
        return;
      }
      if (attempt.state !== "waitingForUpload" && attempt.state !== "validating") {
        throw new DomainError(
          409,
          "publish_attempt_not_cancelable",
          "The publish attempt cannot be canceled.",
        );
      }
      await transaction.query(`
        UPDATE app.publish_attempts SET state = 'canceled', updated_at = now()
        WHERE id = CAST(:attemptId AS uuid)
          AND state IN ('waitingForUpload', 'validating')
      `, { attemptId });
      await transaction.query(`
        UPDATE app.questions SET
          reserved_by_attempt_id = NULL, reserved_until = NULL,
          version = version + 1, updated_at = now()
        WHERE reserved_by_attempt_id = CAST(:attemptId AS uuid) AND state = 'pending'
      `, { attemptId });
    });
    return this.attemptForCreator(creatorId, attemptId);
  }

  public async retryAttempt(subject: string, attemptId: string): Promise<PublishAttempt> {
    const creatorId = await this.profileIdForSubject(subject);
    await this.database.transaction(async (transaction) => {
      let attempt = await this.attemptForCreator(creatorId, attemptId, transaction, true);
      if (
        (attempt.state === "waitingForUpload" || attempt.state === "validating")
        && new Date(attempt.leaseExpiresAt).getTime() <= Date.now()
      ) {
        await transaction.query(`
          UPDATE app.publish_attempts SET
            state = 'expired', error_code = 'publish_attempt_expired', updated_at = now()
          WHERE id = CAST(:attemptId AS uuid)
        `, { attemptId });
        await transaction.query(`
          UPDATE app.questions SET
            reserved_by_attempt_id = NULL, reserved_until = NULL,
            version = version + 1, updated_at = now()
          WHERE reserved_by_attempt_id = CAST(:attemptId AS uuid) AND state = 'pending'
        `, { attemptId });
        attempt = await this.attemptForCreator(
          creatorId,
          attemptId,
          transaction,
          true,
        );
      }
      const ids = attempt.chapters.map((chapter) => chapter.questionId).toSorted();
      const placeholders = ids.map((_, index) => `CAST(:question${index} AS uuid)`);
      const parameters: Record<string, string | number> = {
        attemptId,
        leaseSeconds: this.config.publishLeaseSeconds,
      };
      ids.forEach((id, index) => {
        parameters[`question${index}`] = id;
      });
      if (attempt.state === "waitingForUpload") {
        const owned = await transaction.query<Row>(`
          SELECT id::text AS "id", state,
                 reserved_by_attempt_id::text AS "reservedByAttemptId",
                 reserved_until AS "reservedUntil"
          FROM app.questions
          WHERE id IN (${placeholders.join(", ")})
          ORDER BY id FOR UPDATE
        `, parameters);
        const replayed = owned.length === ids.length && owned.every((row) => {
          const until = nullableString(row, "reservedUntil");
          return requiredString(row, "state") === "pending"
            && nullableString(row, "reservedByAttemptId") === attemptId
            && until !== null
            && new Date(until).getTime() > Date.now();
        });
        if (replayed) {
          return;
        }
        throw new DomainError(
          409,
          "question_reservation_lost",
          "A question reservation was lost.",
        );
      }
      if (
        attempt.state !== "failed"
        && attempt.state !== "expired"
      ) {
        throw new DomainError(409, "publish_attempt_not_retryable", "The publish attempt cannot be retried.");
      }
      const retryIncomingKey = attempt.expectedByteLength === null
        ? ""
        : `incoming/${attemptId}/${randomUUID()}.mp4`;
      const questions = await transaction.query<Row>(`
        SELECT id::text AS "id", state, reserved_by_attempt_id::text AS "reservedByAttemptId",
               reserved_until AS "reservedUntil"
        FROM app.questions
        WHERE id IN (${placeholders.join(", ")})
        ORDER BY id FOR UPDATE
      `, parameters);
      if (questions.length !== ids.length || questions.some((row) => {
        if (requiredString(row, "state") !== "pending") return true;
        const owner = nullableString(row, "reservedByAttemptId");
        const until = nullableString(row, "reservedUntil");
        return owner !== null && owner !== attemptId && until !== null
          && new Date(until).getTime() > Date.now();
      })) {
        throw new DomainError(409, "question_unavailable", "One or more questions are unavailable.");
      }
      if (attempt.expectedByteLength !== null) {
        await transaction.query(`
          SELECT pg_advisory_xact_lock(hashtext('fiveq-media-quota')) AS "locked"
        `);
        const quotas = await transaction.query<Row>(`
          WITH published AS (
            SELECT owner_id, byte_length FROM app.media_assets WHERE state = 'published'
          ), active AS (
            SELECT creator_id AS owner_id, expected_byte_length AS byte_length
            FROM app.publish_attempts
            WHERE id <> CAST(:attemptId AS uuid)
              AND state IN ('waitingForUpload', 'validating')
              AND lease_expires_at > now()
              AND expected_byte_length IS NOT NULL
          ), reserved AS (
            SELECT * FROM published UNION ALL SELECT * FROM active
          )
          SELECT
            COALESCE(sum(byte_length) FILTER (
              WHERE owner_id = CAST(:creatorId AS uuid)
            ), 0) AS "userBytes",
            COALESCE(sum(byte_length), 0) AS "accountBytes"
          FROM reserved
        `, { creatorId, attemptId });
        const quota = quotas[0] ?? {};
        if (
          requiredNumber(quota, "userBytes") + attempt.expectedByteLength
          > this.config.maxUserPublishedBytes
        ) {
          throw new DomainError(
            409,
            "user_media_quota_reached",
            "The account media quota was reached.",
          );
        }
        if (
          requiredNumber(quota, "accountBytes") + attempt.expectedByteLength
          > this.config.maxAccountPublishedBytes
        ) {
          throw new DomainError(
            503,
            "service_media_quota_reached",
            "Publishing is temporarily unavailable.",
          );
        }
      }
      await transaction.query(`
        UPDATE app.questions SET
          reserved_by_attempt_id = CAST(:attemptId AS uuid),
          reserved_until = now() + (:leaseSeconds * interval '1 second'),
          version = version + 1, updated_at = now()
        WHERE id IN (${placeholders.join(", ")})
      `, parameters);
      await transaction.query(`
        UPDATE app.publish_attempts SET
          state = 'waitingForUpload', error_code = NULL,
          incoming_key = NULLIF(:retryIncomingKey, ''),
          incoming_object_version = NULL,
          lease_expires_at = now() + (:leaseSeconds * interval '1 second'),
          updated_at = now()
        WHERE id = CAST(:attemptId AS uuid)
      `, { ...parameters, retryIncomingKey });
    });
    return this.attemptForCreator(creatorId, attemptId);
  }

  // A read only lease check avoids locking the attempt or rewriting the
  // question reservations on every chunk. Completion rechecks both under lock.
  public async authorizePart(subject: string, attemptId: string, part: UploadPart): Promise<void> {
    const end = uploadPartOffset(part.index) + part.byteLength;
    if (end > this.config.maxReelBytes) {
      throw new DomainError(413, "reel_too_large", "The part exceeds the video upload limit.");
    }
    const rows = await this.database.query<Row>(`
      SELECT a.id::text AS "id"
      FROM app.publish_attempts a
      JOIN app.profiles p ON p.id = a.creator_id
      WHERE a.id = CAST(:attemptId AS uuid)
        AND p.cognito_sub = :subject AND p.account_state = 'active'
        AND p.handle IS NOT NULL AND p.display_name IS NOT NULL
        AND a.state = 'waitingForUpload' AND a.lease_expires_at > now()
        AND (a.expected_byte_length IS NULL OR a.expected_byte_length >= :partEnd)
    `, { attemptId, subject, partEnd: end }, { retryTransient: true });
    if (rows.length === 0) {
      throw new DomainError(409, "publish_attempt_not_waiting", "This attempt cannot accept upload parts.");
    }
  }

  public async freezeUpload(
    subject: string,
    attemptId: string,
    request: CreateUploadRequest,
  ): Promise<{ attempt: PublishAttempt; incomingKey: string }> {
    if (request.byteLength > this.config.maxReelBytes) {
      throw new DomainError(413, "reel_too_large", "The exported reel exceeds the upload limit.");
    }
    const creatorId = await this.profileIdForSubject(subject);
    let incomingKey = "";
    await this.database.transaction(async (transaction) => {
      const attempt = await this.attemptForCreator(creatorId, attemptId, transaction, true);
      if (attempt.state !== "waitingForUpload") {
        throw new DomainError(409, "publish_attempt_not_waiting", "The attempt is not waiting for upload.");
      }
      if (new Date(attempt.leaseExpiresAt).getTime() <= Date.now()) {
        throw new DomainError(409, "publish_attempt_expired", "The publish lease expired.");
      }
      if (attempt.expectedByteLength !== null || attempt.checksumSha256 !== null) {
        if (
          attempt.expectedByteLength !== request.byteLength
          || attempt.checksumSha256 !== request.checksumSha256
        ) {
          throw new DomainError(
            409,
            "upload_manifest_frozen",
            "The upload byte length and checksum are already frozen.",
          );
        }
        const rows = await transaction.query<Row>(`
          SELECT incoming_key AS "incomingKey" FROM app.publish_attempts
          WHERE id = CAST(:attemptId AS uuid)
        `, { attemptId });
        incomingKey = requiredString(rows[0] ?? {}, "incomingKey");
      } else {
        await transaction.query(`
          SELECT pg_advisory_xact_lock(hashtext('fiveq-media-quota')) AS "locked"
        `);
        const quotas = await transaction.query<Row>(`
          WITH published AS (
            SELECT owner_id, byte_length FROM app.media_assets WHERE state = 'published'
          ), active AS (
            SELECT creator_id AS owner_id, expected_byte_length AS byte_length
            FROM app.publish_attempts
            WHERE id <> CAST(:attemptId AS uuid)
              AND state IN ('waitingForUpload', 'validating')
              AND lease_expires_at > now()
              AND expected_byte_length IS NOT NULL
          ), reserved AS (
            SELECT * FROM published UNION ALL SELECT * FROM active
          )
          SELECT
            COALESCE(sum(byte_length) FILTER (WHERE owner_id = CAST(:creatorId AS uuid)), 0) AS "userBytes",
            COALESCE(sum(byte_length), 0) AS "accountBytes"
          FROM reserved
        `, { creatorId, attemptId });
        const quota = quotas[0] ?? {};
        if (requiredNumber(quota, "userBytes") + request.byteLength > this.config.maxUserPublishedBytes) {
          throw new DomainError(409, "user_media_quota_reached", "The account media quota was reached.");
        }
        if (requiredNumber(quota, "accountBytes") + request.byteLength > this.config.maxAccountPublishedBytes) {
          throw new DomainError(503, "service_media_quota_reached", "Publishing is temporarily unavailable.");
        }
        incomingKey = `incoming/${attemptId}/${randomUUID()}.mp4`;
        await transaction.query(`
          UPDATE app.publish_attempts SET
            expected_byte_length = :byteLength,
            checksum_sha256 = :checksumSha256,
            incoming_key = :incomingKey,
            updated_at = now()
          WHERE id = CAST(:attemptId AS uuid)
        `, {
          attemptId,
          byteLength: request.byteLength,
          checksumSha256: request.checksumSha256,
          incomingKey,
        });
      }
      const leasedQuestions = await transaction.query<Row>(`
        UPDATE app.questions SET
          reserved_until = now() + (:leaseSeconds * interval '1 second'),
          version = version + 1,
          updated_at = now()
        WHERE reserved_by_attempt_id = CAST(:attemptId AS uuid)
          AND state = 'pending'
        RETURNING id::text AS "id"
      `, { attemptId, leaseSeconds: this.config.uploadLeaseSeconds });
      if (leasedQuestions.length !== attempt.chapters.length) {
        throw new DomainError(
          409,
          "question_reservation_lost",
          "A question reservation was lost.",
        );
      }
      await transaction.query(`
        UPDATE app.publish_attempts SET
          lease_expires_at = now() + (:leaseSeconds * interval '1 second'),
          updated_at = now()
        WHERE id = CAST(:attemptId AS uuid) AND state = 'waitingForUpload'
      `, { attemptId, leaseSeconds: this.config.uploadLeaseSeconds });
    });
    return {
      attempt: await this.attemptForCreator(creatorId, attemptId),
      incomingKey,
    };
  }

  public async claimValidationEvent(input: {
    bucketName: string;
    objectKey: string;
    objectVersion: string;
    sequencer: string;
  }): Promise<ValidatorAttempt | null> {
    let claimed: ValidatorAttempt | null = null;
    await this.database.transaction(async (transaction) => {
      let eventId: string = randomUUID();
      const claimToken = randomUUID();
      const inserted = await transaction.query<Row>(`
        INSERT INTO app.media_event_dedup (
          id, bucket_name, object_key, object_version, sequencer,
          claim_token, claim_expires_at
        ) VALUES (
          CAST(:eventId AS uuid), :bucketName, :objectKey, :objectVersion, :sequencer,
          CAST(:claimToken AS uuid), now() + (:claimLeaseSeconds * interval '1 second')
        ) ON CONFLICT (bucket_name, object_key, object_version, sequencer) DO NOTHING
        RETURNING id::text AS "id"
      `, {
        eventId,
        claimToken,
        claimLeaseSeconds: this.config.validationClaimLeaseSeconds,
        ...input,
      });
      if (inserted.length === 0) {
        const existing = await transaction.query<Row>(`
          SELECT id::text AS "id", outcome
          FROM app.media_event_dedup
          WHERE bucket_name = :bucketName AND object_key = :objectKey
            AND object_version = :objectVersion AND sequencer = :sequencer
          FOR UPDATE
        `, input);
        const event = existing[0];
        if (event === undefined || requiredString(event, "outcome") !== "processing") {
          return;
        }
        eventId = requiredString(event, "id");
        const reclaimed = await transaction.query<Row>(`
          UPDATE app.media_event_dedup SET
            claim_token = CAST(:claimToken AS uuid),
            claim_expires_at = now() + (:claimLeaseSeconds * interval '1 second'),
            claim_count = claim_count + 1,
            error_code = NULL,
            completed_at = NULL
          WHERE id = CAST(:eventId AS uuid)
            AND outcome = 'processing'
            AND claim_expires_at <= now()
          RETURNING id::text AS "id"
        `, {
          eventId,
          claimToken,
          claimLeaseSeconds: this.config.validationClaimLeaseSeconds,
        });
        if (reclaimed.length === 0) {
          throw new ValidationClaimBusyError();
        }
      }
      const rows = await transaction.query<Row>(`
        SELECT id::text AS "id", creator_id::text AS "creatorId", manifest,
               expected_byte_length AS "expectedByteLength",
               checksum_sha256 AS "checksumSha256", incoming_key AS "incomingKey",
               incoming_object_version AS "incomingObjectVersion",
               lease_expires_at AS "leaseExpiresAt", state
        FROM app.publish_attempts
        WHERE incoming_key = :objectKey
        FOR UPDATE
      `, { objectKey: input.objectKey.replace(/\.mp4\.parts$/u, ".mp4") });
      const row = rows[0];
      if (row === undefined) {
        await transaction.query(`
          UPDATE app.media_event_dedup SET outcome = 'failed', error_code = 'attempt_not_found', completed_at = now()
          WHERE id = CAST(:eventId AS uuid)
        `, { eventId });
        return;
      }
      const state = requiredString(row, "state");
      // A client recovering from a lost completion response can still send
      // the legacy MP4. Only the first source may validate this attempt.
      if (state === "validating" && nullableString(row, "incomingObjectVersion") !== input.objectVersion) {
        await transaction.query(`
          UPDATE app.media_event_dedup SET
            outcome = 'failed', error_code = 'other_source_claimed', completed_at = now()
          WHERE id = CAST(:eventId AS uuid)
        `, { eventId });
        return;
      }
      const leaseExpiresAt = requiredString(row, "leaseExpiresAt");
      if (
        (state !== "waitingForUpload" && state !== "validating")
        || new Date(leaseExpiresAt).getTime() <= Date.now()
      ) {
        const attemptId = requiredString(row, "id");
        const errorCode = state === "waitingForUpload" || state === "validating"
          ? "publish_attempt_expired"
          : `publish_attempt_${state}`;
        await transaction.query(`
          UPDATE app.publish_attempts SET
            state = 'expired', error_code = :errorCode, updated_at = now()
          WHERE id = CAST(:attemptId AS uuid)
            AND state IN ('waitingForUpload', 'validating')
            AND lease_expires_at <= now()
        `, { attemptId, errorCode });
        await transaction.query(`
          UPDATE app.questions SET
            reserved_by_attempt_id = NULL, reserved_until = NULL,
            version = version + 1, updated_at = now()
          WHERE reserved_by_attempt_id = CAST(:attemptId AS uuid) AND state = 'pending'
        `, { attemptId });
        await transaction.query(`
          UPDATE app.media_event_dedup SET
            publish_attempt_id = CAST(:attemptId AS uuid), outcome = 'failed',
            error_code = :errorCode, completed_at = now()
          WHERE id = CAST(:eventId AS uuid)
        `, { eventId, attemptId, errorCode });
        return;
      }
      const expectedByteLength = requiredNumber(row, "expectedByteLength");
      const checksumSha256 = requiredString(row, "checksumSha256");
      const attemptId = requiredString(row, "id");
      const extended = await transaction.query<Row>(`
        UPDATE app.publish_attempts SET
          state = 'validating',
          incoming_object_version = :objectVersion,
          lease_expires_at = now() + (:leaseSeconds * interval '1 second'),
          updated_at = now()
        WHERE id = CAST(:attemptId AS uuid)
          AND state IN ('waitingForUpload', 'validating')
        RETURNING lease_expires_at AS "leaseExpiresAt"
      `, {
        attemptId,
        objectVersion: input.objectVersion,
        leaseSeconds: this.config.publishLeaseSeconds,
      });
      const extendedLeaseExpiresAt = requiredString(
        first(extended),
        "leaseExpiresAt",
      );
      await transaction.query(`
        UPDATE app.questions SET
          reserved_until = CAST(:leaseExpiresAt AS timestamptz),
          version = version + 1,
          updated_at = now()
        WHERE reserved_by_attempt_id = CAST(:attemptId AS uuid)
          AND state = 'pending'
      `, { attemptId, leaseExpiresAt: extendedLeaseExpiresAt });
      await transaction.query(`
        UPDATE app.media_event_dedup SET publish_attempt_id = CAST(:attemptId AS uuid)
        WHERE id = CAST(:eventId AS uuid)
          AND claim_token = CAST(:claimToken AS uuid)
      `, { eventId, attemptId, claimToken });
      claimed = {
        eventId,
        claimToken,
        id: attemptId,
        creatorId: requiredString(row, "creatorId"),
        manifest: createPublishAttemptRequestSchema.parse(jsonColumn(row, "manifest")),
        expectedByteLength,
        checksumSha256,
        incomingKey: requiredString(row, "incomingKey"),
        leaseExpiresAt: extendedLeaseExpiresAt,
      };
    });
    return claimed;
  }

  public async renewValidationClaim(
    eventId: string,
    claimToken: string,
  ): Promise<boolean> {
    const renewed = await this.database.query<Row>(`
      UPDATE app.media_event_dedup SET
        claim_expires_at = now() + (:claimLeaseSeconds * interval '1 second')
      WHERE id = CAST(:eventId AS uuid)
        AND claim_token = CAST(:claimToken AS uuid)
        AND outcome = 'processing'
      RETURNING id::text AS "id"
    `, {
      eventId,
      claimToken,
      claimLeaseSeconds: this.config.validationClaimLeaseSeconds,
    }, { retryTransient: true });
    return renewed.length === 1;
  }

  public async failValidation(
    eventId: string,
    attemptId: string,
    claimToken: string,
    errorCode: string,
  ): Promise<void> {
    await this.database.transaction(async (transaction) => {
      const owned = await transaction.query<Row>(`
        SELECT id::text AS "id"
        FROM app.media_event_dedup
        WHERE id = CAST(:eventId AS uuid)
          AND claim_token = CAST(:claimToken AS uuid)
          AND outcome = 'processing'
        FOR UPDATE
      `, { eventId, claimToken });
      if (owned.length === 0) {
        return;
      }
      const failed = await transaction.query<Row>(`
        UPDATE app.publish_attempts SET state = 'failed', error_code = :errorCode, updated_at = now()
        WHERE id = CAST(:attemptId AS uuid)
          AND state IN ('waitingForUpload', 'validating')
        RETURNING id::text AS "id"
      `, { attemptId, errorCode });
      if (failed.length > 0) {
        await transaction.query(`
          UPDATE app.questions SET
            reserved_by_attempt_id = NULL, reserved_until = NULL,
            version = version + 1, updated_at = now()
          WHERE reserved_by_attempt_id = CAST(:attemptId AS uuid) AND state = 'pending'
        `, { attemptId });
      }
      await transaction.query(`
        UPDATE app.media_event_dedup SET
          outcome = 'failed', error_code = :errorCode, completed_at = now()
        WHERE id = CAST(:eventId AS uuid)
          AND claim_token = CAST(:claimToken AS uuid)
      `, { eventId, claimToken, errorCode });
    });
  }

  public async reconcilePromotedVersion(
    attemptId: string,
    publishedKey: string,
    publishedObjectVersion: string,
  ): Promise<{ attemptSucceeded: boolean; versionReferenced: boolean }> {
    const rows = await this.database.query<Row>(`
      SELECT
        attempt.state = 'succeeded' AS "attemptSucceeded",
        EXISTS (
          SELECT 1
          FROM app.media_assets media
          WHERE media.publish_attempt_id = attempt.id
            AND media.published_key = :publishedKey
            AND media.published_object_version = :publishedObjectVersion
        ) AS "versionReferenced"
      FROM app.publish_attempts attempt
      WHERE attempt.id = CAST(:attemptId AS uuid)
    `, { attemptId, publishedKey, publishedObjectVersion }, { retryTransient: true });
    const row = rows[0];
    if (row === undefined) {
      return { attemptSucceeded: false, versionReferenced: false };
    }
    return {
      attemptSucceeded: requiredBoolean(row, "attemptSucceeded"),
      versionReferenced: requiredBoolean(row, "versionReferenced"),
    };
  }

  public async publishValidatedMedia(
    eventId: string,
    attempt: ValidatorAttempt,
    media: ValidatedMedia,
  ): Promise<{ reelId: string; pushRecipientIds: string[] }> {
    let reelId = "";
    let pushRecipientIds: string[] = [];
    await this.database.transaction(async (transaction) => {
      const ownedEvent = await transaction.query<Row>(`
        SELECT id::text AS "id"
        FROM app.media_event_dedup
        WHERE id = CAST(:eventId AS uuid)
          AND claim_token = CAST(:claimToken AS uuid)
          AND outcome = 'processing'
        FOR UPDATE
      `, { eventId, claimToken: attempt.claimToken });
      if (ownedEvent.length === 0) {
        throw new DomainError(
          409,
          "validation_claim_lost",
          "Another validator invocation owns this media event.",
          true,
        );
      }
      const attempts = await transaction.query<Row>(`
        SELECT state, lease_expires_at AS "leaseExpiresAt", reel_id::text AS "reelId"
        FROM app.publish_attempts
        WHERE id = CAST(:attemptId AS uuid)
        FOR UPDATE
      `, { attemptId: attempt.id });
      const attemptRow = attempts[0];
      if (attemptRow === undefined) {
        throw new DomainError(404, "publish_attempt_not_found", "The publish attempt no longer exists.");
      }
      if (requiredString(attemptRow, "state") === "succeeded") {
        reelId = requiredString(attemptRow, "reelId");
        await transaction.query(`
          UPDATE app.media_event_dedup SET outcome = 'succeeded', completed_at = now()
          WHERE id = CAST(:eventId AS uuid)
        `, { eventId });
        return;
      }
      if (
        requiredString(attemptRow, "state") !== "validating"
        || new Date(requiredString(attemptRow, "leaseExpiresAt")).getTime() <= Date.now()
      ) {
        throw new DomainError(409, "publish_attempt_expired", "The publish attempt expired during validation.");
      }

      const questionIds = attempt.manifest.chapters.map((chapter) => chapter.questionId).toSorted();
      const placeholders = questionIds.map((_, index) => `CAST(:question${index} AS uuid)`);
      const parameters: Record<string, string> = { attemptId: attempt.id };
      questionIds.forEach((id, index) => {
        parameters[`question${index}`] = id;
      });
      const questions = await transaction.query<Row>(`
        SELECT q.id::text AS "id", q.text, q.asker_id::text AS "askerId",
               asker.handle AS "askerHandle", asker.display_name AS "askerDisplayName",
               asker.avatar_url AS "askerAvatarUrl", q.state,
               q.reserved_by_attempt_id::text AS "reservedByAttemptId"
        FROM app.questions q
        JOIN app.profiles asker ON asker.id = q.asker_id
        WHERE q.id IN (${placeholders.join(", ")})
        ORDER BY q.id
        FOR UPDATE OF q
      `, parameters);
      if (
        questions.length !== questionIds.length
        || questions.some((row) => requiredString(row, "state") !== "pending"
          || requiredString(row, "reservedByAttemptId") !== attempt.id)
      ) {
        throw new DomainError(409, "question_reservation_lost", "A question reservation was lost.");
      }
      pushRecipientIds = [
        ...new Set(questions.map((row) => requiredString(row, "askerId"))),
      ];

      reelId = deterministicReelId(attempt.id);
      const mediaAssetId = randomUUID();
      await transaction.query(`
        INSERT INTO app.media_assets (
          id, owner_id, publish_attempt_id, source_object_version,
          published_object_version,
          published_key, checksum_sha256, byte_length, width, height,
          duration_ms, cover_frame_ms
        ) VALUES (
          CAST(:mediaAssetId AS uuid), CAST(:creatorId AS uuid), CAST(:attemptId AS uuid),
          :objectVersion, :publishedObjectVersion, :publishedKey,
          :checksumSha256, :byteLength,
          :width, :height, :durationMs, :coverFrameMs
        )
      `, {
        mediaAssetId,
        creatorId: attempt.creatorId,
        attemptId: attempt.id,
        objectVersion: media.objectVersion,
        publishedObjectVersion: media.publishedObjectVersion,
        publishedKey: media.publishedKey,
        checksumSha256: media.checksumSha256,
        byteLength: media.byteLength,
        width: media.width,
        height: media.height,
        durationMs: media.durationMs,
        coverFrameMs: media.coverFrameMs,
      });
      await transaction.query(`
        INSERT INTO app.reels (
          id, author_id, publish_attempt_id, media_asset_id,
          publication_state, duration_ms, cover_frame_ms, published_at
        ) VALUES (
          CAST(:reelId AS uuid), CAST(:creatorId AS uuid), CAST(:attemptId AS uuid),
          CAST(:mediaAssetId AS uuid), 'published', :durationMs, :coverFrameMs, now()
        )
      `, {
        reelId,
        creatorId: attempt.creatorId,
        attemptId: attempt.id,
        mediaAssetId,
        durationMs: manifestDurationMs(attempt.manifest),
        coverFrameMs: media.coverFrameMs,
      });

      let timelineStartMs = 0;
      for (const chapter of attempt.manifest.chapters.toSorted((left, right) => left.position - right.position)) {
        const question = questions.find((row) => requiredString(row, "id") === chapter.questionId);
        if (question === undefined) {
          throw new Error("Frozen question disappeared during publication");
        }
        const chapterId = randomUUID();
        await transaction.query(`
          INSERT INTO app.reel_chapters (
            id, reel_id, position, question_id, question_text,
            asker_id, asker_handle, asker_display_name, asker_avatar_url,
            timeline_start_ms, title_duration_ms,
            answer_duration_ms, transition_duration_ms, total_duration_ms,
            theme, transition,
            transition_accent_red, transition_accent_green, transition_accent_blue,
            music_track_id, cover_frame_ms
          ) VALUES (
            CAST(:chapterId AS uuid), CAST(:reelId AS uuid), :position,
            CAST(:questionId AS uuid), :questionText, CAST(:askerId AS uuid),
            :askerHandle, :askerDisplayName, :askerAvatarUrl,
            :timelineStartMs, :titleDurationMs, :answerDurationMs,
            :transitionDurationMs, :totalDurationMs, :theme, :transition,
            :transitionAccentRed, :transitionAccentGreen, :transitionAccentBlue,
            CAST(:musicTrackId AS uuid), :coverFrameMs
          )
        `, {
          chapterId,
          reelId,
          position: chapter.position,
          questionId: chapter.questionId,
          questionText: requiredString(question, "text"),
          askerId: requiredString(question, "askerId"),
          askerHandle: requiredString(question, "askerHandle"),
          askerDisplayName: requiredString(question, "askerDisplayName"),
          askerAvatarUrl: nullableString(question, "askerAvatarUrl"),
          timelineStartMs,
          titleDurationMs: chapter.titleCardDurationMs,
          answerDurationMs: chapter.answerDurationMs,
          transitionDurationMs: chapter.transitionDurationMs,
          totalDurationMs: chapter.totalDurationMs,
          theme: chapter.theme,
          transition: chapter.transition,
          transitionAccentRed: chapter.transitionAccentColor.red,
          transitionAccentGreen: chapter.transitionAccentColor.green,
          transitionAccentBlue: chapter.transitionAccentColor.blue,
          musicTrackId: chapter.musicTrackId ?? null,
          coverFrameMs: chapter.coverFrameMs,
        });
        timelineStartMs += chapter.totalDurationMs;
      }

      const answered = await transaction.query<Row>(`
        UPDATE app.questions SET
          state = 'answered', reserved_by_attempt_id = NULL, reserved_until = NULL,
          version = version + 1, updated_at = now()
        WHERE reserved_by_attempt_id = CAST(:attemptId AS uuid)
          AND state = 'pending'
        RETURNING id::text AS "id"
      `, { attemptId: attempt.id });
      if (answered.length !== attempt.manifest.chapters.length) {
        throw new DomainError(409, "question_reservation_lost", "A question reservation was lost.");
      }
      await transaction.query(`
        UPDATE app.publish_attempts SET
          state = 'succeeded', reel_id = CAST(:reelId AS uuid), error_code = NULL,
          updated_at = now()
        WHERE id = CAST(:attemptId AS uuid)
      `, { attemptId: attempt.id, reelId });
      await transaction.query(`
        UPDATE app.media_event_dedup SET outcome = 'succeeded', completed_at = now()
        WHERE id = CAST(:eventId AS uuid)
      `, { eventId });
    });
    return { reelId, pushRecipientIds };
  }
}
