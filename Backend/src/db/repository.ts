import { randomUUID } from "node:crypto";
import { avatarUploadTarget } from "../avatar.js";
import {
  chapterManifestSchema,
  profilePageSchema,
  profileSchema,
  profileSummarySchema,
  publishAttemptSchema,
  questionPageSchema,
  questionSchema,
  reelPageSchema,
  reelSchema,
  type ChapterManifest,
  type CreatePublishAttemptRequest,
  type CreateQuestionRequest,
  type CreateUploadRequest,
  type Profile,
  type PublishAttempt,
  type Question,
  type Reel,
  type UpsertProfileRequest,
} from "../contracts.js";
import {
  decodeSearchCursor,
  decodeTimelineCursor,
  encodeCursor,
} from "../cursor.js";
import { DomainError, isUniqueViolation } from "../errors.js";
import { stableRequestHash } from "../security.js";
import type { RuntimeConfig } from "../runtime-config.js";
import type {
  Database,
  DatabaseTransaction,
  SqlParameters,
} from "./data-api.js";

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

function jsonColumn(row: Row, key: string): unknown {
  const value = row[key];
  if (typeof value === "string") {
    return JSON.parse(value);
  }
  return value;
}

function first<RowType extends Row>(rows: RowType[]): RowType {
  const row = rows[0];
  if (row === undefined) {
    throw new Error("Expected the database statement to return one row");
  }
  return row;
}

const profileProjection = (profileAlias: string, viewerIdExpression: string): string => `
  jsonb_build_object(
    'id', ${profileAlias}.id::text,
    'handle', ${profileAlias}.handle,
    'displayName', ${profileAlias}.display_name,
    'avatarUrl', ${profileAlias}.avatar_url,
    'bio', ${profileAlias}.bio,
    'contactNameDiscoverable', true,
    'isFollowedByViewer', EXISTS (
      SELECT 1 FROM app.follows viewer_follow
      WHERE viewer_follow.follower_id = ${viewerIdExpression}
        AND viewer_follow.followed_id = ${profileAlias}.id
    ),
    'followerCount', (SELECT count(*)::integer FROM app.follows f WHERE f.followed_id = ${profileAlias}.id),
    'followingCount', (SELECT count(*)::integer FROM app.follows f WHERE f.follower_id = ${profileAlias}.id),
    'createdAt', ${profileAlias}.created_at
  )`;

const profileSummaryProjection = (profileAlias: string): string => `
  jsonb_build_object(
    'id', ${profileAlias}.id::text,
    'handle', ${profileAlias}.handle,
    'displayName', ${profileAlias}.display_name,
    'avatarUrl', ${profileAlias}.avatar_url
  )`;

export interface FrozenUpload {
  readonly attempt: PublishAttempt;
  readonly incomingKey: string;
}

export interface DeviceInstallationRecord {
  readonly endpointArn: string | null;
  readonly environment: "sandbox" | "production" | null;
}

export interface ValidatorAttempt {
  readonly eventId: string;
  readonly claimToken: string;
  readonly id: string;
  readonly creatorId: string;
  readonly manifest: CreatePublishAttemptRequest;
  readonly expectedByteLength: number;
  readonly checksumSha256: string;
  readonly incomingKey: string;
  readonly leaseExpiresAt: string;
}

export interface ValidatedMedia {
  readonly objectVersion: string;
  readonly publishedObjectVersion: string;
  readonly publishedKey: string;
  readonly byteLength: number;
  readonly checksumSha256: string;
  readonly width: number;
  readonly height: number;
  readonly durationMs: number;
  readonly coverFrameMs: number;
}

export class FiveQRepository {
  public constructor(
    private readonly database: Database,
    private readonly config: Pick<
      RuntimeConfig,
      | "publishLeaseSeconds"
      | "maxReelBytes"
      | "maxUserPublishedBytes"
      | "maxAccountPublishedBytes"
      | "mediaBaseUrl"
    >,
  ) {}

  private async profileIdForSubject(
    subject: string,
    executor: DatabaseTransaction = this.database,
    requireOnboarding = true,
  ): Promise<string> {
    const rows = await executor.query<Row>(`
      SELECT id::text AS "id", handle, display_name AS "displayName"
      FROM app.profiles
      WHERE cognito_sub = :subject AND account_state = 'active'
      LIMIT 1
    `, { subject });
    const row = rows[0];
    if (row === undefined) {
      throw new DomainError(403, "profile_required", "Complete profile onboarding first.");
    }
    if (
      requireOnboarding
      && (typeof row["handle"] !== "string" || typeof row["displayName"] !== "string")
    ) {
      throw new DomainError(403, "profile_required", "Complete profile onboarding first.");
    }
    return requiredString(row, "id");
  }

  public async getMe(subject: string, transaction?: DatabaseTransaction): Promise<Profile> {
    const sql = `
      SELECT ${profileProjection("p", "p.id")} AS "profile"
      FROM app.profiles p
      WHERE p.cognito_sub = :subject AND p.account_state = 'active'
        AND p.handle IS NOT NULL AND p.display_name IS NOT NULL
      LIMIT 1
    `;
    const rows = transaction
      ? await transaction.query<Row>(sql, { subject })
      : await this.database.query<Row>(sql, { subject }, { retryTransient: true });
    const row = rows[0];
    if (row === undefined) {
      throw new DomainError(404, "profile_not_found", "No completed profile exists.");
    }
    return profileSchema.parse(jsonColumn(row, "profile"));
  }

  public async avatarState(
    subject: string,
    transaction?: DatabaseTransaction,
  ): Promise<{ avatarUrl: string | null; revision: string }> {
    // Include the writing transaction as well as the timestamp to distinguish
    // rapid edits, even when both changes leave the profile without a picture.
    const sql = `
      SELECT p.avatar_url AS "avatarUrl",
             concat_ws('-', CAST(p.id AS text), EXTRACT(epoch FROM p.updated_at),
                       CAST(p.xmin AS text)) AS "revision"
      FROM app.profiles p
      WHERE p.cognito_sub = :subject
      ${transaction ? "FOR UPDATE" : ""}
    `;
    const rows = transaction
      ? await transaction.query<Row>(sql, { subject })
      : await this.database.query<Row>(sql, { subject }, { retryTransient: true });
    const row = rows[0];
    if (!row) return { avatarUrl: null, revision: "new" };
    return { avatarUrl: nullableString(row, "avatarUrl"), revision: requiredString(row, "revision") };
  }

  public async upsertProfile(
    subject: string,
    request: UpsertProfileRequest,
    lookupTokenHex: string,
    tokenVersion = 1,
  ): Promise<{ profile: Profile; retiredAvatarUrl: string | null }> {
    try {
      return await this.database.transaction(async (transaction) => {
        // Serialize initial profile creation too, when there is no row to lock.
        await transaction.query(`
          SELECT 1 AS "locked" FROM pg_advisory_xact_lock(hashtext(:lockKey))
        `, { lockKey: `profile:${subject}` });
        const current = await this.avatarState(subject, transaction);
        const avatarUrl = request.removeAvatar ? null : request.avatarUrl ?? current.avatarUrl;
        if (avatarUrl !== null && avatarUrl !== current.avatarUrl) {
          // An unchanged URL (including a legacy profile.jpg) is a safe retry.
          // A changed URL must have been staged against this exact revision.
          const checksum = new URL(avatarUrl).searchParams.get("v") ?? "";
          const target = avatarUploadTarget(
            this.config.mediaBaseUrl, subject, current.revision, checksum,
          );
          if (avatarUrl !== target.avatarUrl) {
            throw new DomainError(
              409, "stale_avatar_upload", "Your profile changed. Upload the picture again.",
              false, { avatarUrl: ["Upload the picture again before saving."] },
            );
          }
        }
        const id = randomUUID();
        const rows = await transaction.query<Row>(`
          INSERT INTO app.profiles (
            id, cognito_sub, handle, display_name, avatar_url, bio,
            contact_discoverable, account_state, updated_at
          ) VALUES (
            CAST(:id AS uuid), :subject, :handle, :displayName, :avatarUrl,
            :bio, :discoverable, 'active', now()
          )
          ON CONFLICT (cognito_sub) DO UPDATE SET
            handle = EXCLUDED.handle,
            display_name = EXCLUDED.display_name,
            avatar_url = EXCLUDED.avatar_url,
            bio = EXCLUDED.bio,
            contact_discoverable = EXCLUDED.contact_discoverable,
            updated_at = now()
          RETURNING id::text AS "id"
        `, {
          id,
          subject,
          handle: request.handle,
          displayName: request.displayName,
          avatarUrl,
          bio: request.bio ?? null,
          discoverable: true,
        });
        const profileId = requiredString(first(rows), "id");
        await transaction.query(`
          DELETE FROM app.contact_name_tokens
          WHERE profile_id = CAST(:profileId AS uuid)
        `, { profileId });
        await transaction.query(`
          INSERT INTO app.contact_name_tokens (
            profile_id, token_version, lookup_token
          ) VALUES (
            CAST(:profileId AS uuid), :tokenVersion, decode(:lookupToken, 'hex')
          )
        `, { profileId, tokenVersion, lookupToken: lookupTokenHex });
        const profile = await this.getMe(subject, transaction);
        return {
          profile,
          retiredAvatarUrl: current.avatarUrl === profile.avatarUrl ? null : current.avatarUrl,
        };
      });
    } catch (error) {
      if (isUniqueViolation(error)) {
        throw new DomainError(
          409,
          "handle_unavailable",
          "That handle is already in use.",
          false,
          { handle: ["Choose a different handle."] },
        );
      }
      throw error;
    }
  }

  public async getProfile(subject: string, profileId: string): Promise<Profile> {
    const viewerId = await this.profileIdForSubject(subject);
    const rows = await this.database.query<Row>(`
      SELECT ${profileProjection("p", "CAST(:viewerId AS uuid)")} AS "profile"
      FROM app.profiles p
      WHERE p.id = CAST(:profileId AS uuid) AND p.account_state = 'active'
        AND p.handle IS NOT NULL AND p.display_name IS NOT NULL
      LIMIT 1
    `, { viewerId, profileId }, { retryTransient: true });
    const row = rows[0];
    if (row === undefined) {
      throw new DomainError(404, "profile_not_found", "The profile does not exist.");
    }
    return profileSchema.parse(jsonColumn(row, "profile"));
  }

  public async searchProfiles(
    subject: string,
    query: string,
    cursorValue: string | undefined,
    limit: number,
  ): Promise<{ items: unknown[]; nextCursor: string | null }> {
    const viewerId = await this.profileIdForSubject(subject);
    const cursor = decodeSearchCursor(cursorValue);
    const rows = await this.database.query<Row>(`
      SELECT ${profileSummaryProjection("p")} AS "profile",
             lower(p.handle) AS "sortHandle", p.id::text AS "sortId"
      FROM app.profiles p
      WHERE p.account_state = 'active'
        AND p.handle IS NOT NULL AND p.display_name IS NOT NULL
        AND starts_with(lower(p.handle), lower(:query))
        AND p.id <> CAST(:viewerId AS uuid)
        AND (
          CAST(:cursorHandle AS text) IS NULL
          OR (lower(p.handle), p.id) > (
            CAST(:cursorHandle AS text), CAST(:cursorId AS uuid)
          )
        )
      ORDER BY lower(p.handle), p.id
      LIMIT :rowLimit
    `, {
      query,
      viewerId,
      cursorHandle: cursor?.handle ?? null,
      cursorId: cursor?.id ?? null,
      rowLimit: limit + 1,
    }, { retryTransient: true });
    const visible = rows.slice(0, limit);
    const last = visible.at(-1);
    return profilePageSchema.parse({
      items: visible.map((row) => jsonColumn(row, "profile")),
      nextCursor: rows.length > limit && last !== undefined
        ? encodeCursor({
            handle: requiredString(last, "sortHandle"),
            id: requiredString(last, "sortId"),
          })
        : null,
    });
  }

  public async followingProfiles(
    subject: string,
    cursorValue: string | undefined,
    limit: number,
  ): Promise<{ items: unknown[]; nextCursor: string | null }> {
    const viewerId = await this.profileIdForSubject(subject);
    const cursor = decodeSearchCursor(cursorValue);
    const rows = await this.database.query<Row>(`
      SELECT ${profileSummaryProjection("p")} AS "profile",
             lower(p.handle) AS "sortHandle", p.id::text AS "sortId"
      FROM app.follows f
      JOIN app.profiles p ON p.id = f.followed_id
      WHERE f.follower_id = CAST(:viewerId AS uuid)
        AND p.account_state = 'active'
        AND p.handle IS NOT NULL AND p.display_name IS NOT NULL
        AND (
          CAST(:cursorHandle AS text) IS NULL
          OR (lower(p.handle), p.id) > (
            CAST(:cursorHandle AS text), CAST(:cursorId AS uuid)
          )
        )
      ORDER BY lower(p.handle), p.id
      LIMIT :rowLimit
    `, {
      viewerId,
      cursorHandle: cursor?.handle ?? null,
      cursorId: cursor?.id ?? null,
      rowLimit: limit + 1,
    }, { retryTransient: true });
    const visible = rows.slice(0, limit);
    const last = visible.at(-1);
    return profilePageSchema.parse({
      items: visible.map((row) => jsonColumn(row, "profile")),
      nextCursor: rows.length > limit && last !== undefined
        ? encodeCursor({
            handle: requiredString(last, "sortHandle"),
            id: requiredString(last, "sortId"),
          })
        : null,
    });
  }

  public async followersForProfile(
    subject: string,
    profileId: string,
    cursorValue: string | undefined,
    limit: number,
  ): Promise<{ items: unknown[]; nextCursor: string | null }> {
    return this.relationshipProfiles(subject, profileId, "followers", cursorValue, limit);
  }

  public async followingForProfile(
    subject: string,
    profileId: string,
    cursorValue: string | undefined,
    limit: number,
  ): Promise<{ items: unknown[]; nextCursor: string | null }> {
    return this.relationshipProfiles(subject, profileId, "following", cursorValue, limit);
  }

  private async relationshipProfiles(
    subject: string,
    profileId: string,
    relationship: "followers" | "following",
    cursorValue: string | undefined,
    limit: number,
  ): Promise<{ items: unknown[]; nextCursor: string | null }> {
    await this.profileIdForSubject(subject);
    const cursor = decodeSearchCursor(cursorValue);
    const profileJoin = relationship === "followers"
      ? "p.id = f.follower_id"
      : "p.id = f.followed_id";
    const profileFilter = relationship === "followers"
      ? "f.followed_id = CAST(:profileId AS uuid)"
      : "f.follower_id = CAST(:profileId AS uuid)";
    const rows = await this.database.query<Row>(`
      SELECT ${profileSummaryProjection("p")} AS "profile",
             lower(p.handle) AS "sortHandle", p.id::text AS "sortId"
      FROM app.follows f
      JOIN app.profiles p ON ${profileJoin}
      WHERE ${profileFilter}
        AND p.account_state = 'active'
        AND p.handle IS NOT NULL AND p.display_name IS NOT NULL
        AND (
          CAST(:cursorHandle AS text) IS NULL
          OR (lower(p.handle), p.id) > (
            CAST(:cursorHandle AS text), CAST(:cursorId AS uuid)
          )
        )
      ORDER BY lower(p.handle), p.id
      LIMIT :rowLimit
    `, {
      profileId,
      cursorHandle: cursor?.handle ?? null,
      cursorId: cursor?.id ?? null,
      rowLimit: limit + 1,
    }, { retryTransient: true });
    const visible = rows.slice(0, limit);
    const last = visible.at(-1);
    return profilePageSchema.parse({
      items: visible.map((row) => jsonColumn(row, "profile")),
      nextCursor: rows.length > limit && last !== undefined
        ? encodeCursor({
            handle: requiredString(last, "sortHandle"),
            id: requiredString(last, "sortId"),
          })
        : null,
    });
  }

  public async setFollowing(
    subject: string,
    followedProfileId: string,
    following: boolean,
  ): Promise<{
    profileId: string;
    following: boolean;
    pushActorId: string | null;
  }> {
    const viewerId = await this.profileIdForSubject(subject);
    if (viewerId === followedProfileId) {
      throw new DomainError(422, "cannot_follow_self", "You cannot follow yourself.");
    }
    const target = await this.database.query<Row>(`
      SELECT id::text AS "id" FROM app.profiles
      WHERE id = CAST(:profileId AS uuid) AND account_state = 'active'
        AND handle IS NOT NULL
    `, { profileId: followedProfileId }, { retryTransient: true });
    if (target.length === 0) {
      throw new DomainError(404, "profile_not_found", "The profile does not exist.");
    }
    let pushActorId: string | null = null;
    if (following) {
      const inserted = await this.database.query<Row>(`
        INSERT INTO app.follows (follower_id, followed_id)
        VALUES (CAST(:viewerId AS uuid), CAST(:followedId AS uuid))
        ON CONFLICT DO NOTHING
        RETURNING follower_id::text AS "followerId"
      `, { viewerId, followedId: followedProfileId });
      const insertedRow = inserted[0];
      if (insertedRow !== undefined) {
        pushActorId = requiredString(insertedRow, "followerId");
      }
    } else {
      await this.database.query(`
        DELETE FROM app.follows
        WHERE follower_id = CAST(:viewerId AS uuid)
          AND followed_id = CAST(:followedId AS uuid)
      `, { viewerId, followedId: followedProfileId });
    }
    return { profileId: followedProfileId, following, pushActorId };
  }

  public async contactMatches(
    subject: string,
    lookupTokenHexes: readonly string[],
    tokenVersion = 1,
  ): Promise<{ items: unknown[]; nextCursor: string | null }> {
    const viewerId = await this.profileIdForSubject(subject);
    const placeholders = lookupTokenHexes.map((_, index) => `decode(:token${index}, 'hex')`);
    const parameters: Record<string, string | number> = { viewerId, tokenVersion };
    lookupTokenHexes.forEach((token, index) => {
      parameters[`token${index}`] = token;
    });
    const rows = await this.database.query<Row>(`
      SELECT matched.profile
      FROM (
        SELECT DISTINCT ON (p.id)
          ${profileSummaryProjection("p")} AS "profile",
          lower(p.handle) AS "sortHandle",
          p.id AS "sortId"
        FROM app.contact_name_tokens token
        JOIN app.profiles p ON p.id = token.profile_id
        WHERE token.token_version = :tokenVersion
          AND token.lookup_token IN (${placeholders.join(", ")})
          AND p.account_state = 'active'
          AND p.handle IS NOT NULL AND p.display_name IS NOT NULL
          AND p.id <> CAST(:viewerId AS uuid)
        ORDER BY p.id
      ) matched
      ORDER BY matched."sortHandle", matched."sortId"
      LIMIT 200
    `, parameters, { retryTransient: true });
    return profilePageSchema.parse({
      items: rows.map((row) => profileSummarySchema.parse(jsonColumn(row, "profile"))),
      nextCursor: null,
    });
  }

  public async existingDeviceInstallation(
    subject: string,
    deviceId: string,
  ): Promise<DeviceInstallationRecord> {
    const profileId = await this.profileIdForSubject(subject);
    const rows = await this.database.query<Row>(`
      SELECT platform_endpoint_arn AS "endpointArn", environment
      FROM app.device_installations
      WHERE profile_id = CAST(:profileId AS uuid) AND device_id = :deviceId
    `, { profileId, deviceId }, { retryTransient: true });
    const row = rows[0];
    const environment = row === undefined ? null : nullableString(row, "environment");
    if (environment !== null && environment !== "sandbox" && environment !== "production") {
      throw new Error("Database contains an invalid push environment");
    }
    return {
      endpointArn: row === undefined ? null : nullableString(row, "endpointArn"),
      environment,
    };
  }

  public async upsertDeviceInstallation(
    subject: string,
    deviceId: string,
    environment: "sandbox" | "production",
    tokenHashHex: string,
    endpointArn: string | null,
  ): Promise<string[]> {
    const profileId = await this.profileIdForSubject(subject);
    const displacedEndpoints: string[] = [];
    await this.database.transaction(async (transaction) => {
      await transaction.query(`
        SELECT pg_advisory_xact_lock(
          hashtext('fiveq-device-installation-ownership')
        ) AS "locked"
      `);
      const displaced = await transaction.query<Row>(`
        DELETE FROM app.device_installations
        WHERE (
            (environment = :environment AND token_hash = decode(:tokenHash, 'hex'))
            OR (
              CAST(:endpointArn AS text) IS NOT NULL
              AND platform_endpoint_arn = CAST(:endpointArn AS text)
            )
          )
          AND NOT (
            profile_id = CAST(:profileId AS uuid) AND device_id = :deviceId
          )
        RETURNING platform_endpoint_arn AS "endpointArn"
      `, { profileId, deviceId, tokenHash: tokenHashHex, environment, endpointArn });
      for (const row of displaced) {
        const displacedEndpoint = nullableString(row, "endpointArn");
        if (displacedEndpoint !== null && displacedEndpoint !== endpointArn) {
          displacedEndpoints.push(displacedEndpoint);
        }
      }
      await transaction.query(`
        INSERT INTO app.device_installations (
          id, profile_id, device_id, token_hash, environment,
          platform_endpoint_arn, enabled, updated_at
        ) VALUES (
          CAST(:id AS uuid), CAST(:profileId AS uuid), :deviceId,
          decode(:tokenHash, 'hex'), :environment, :endpointArn, true, now()
        )
        ON CONFLICT (profile_id, device_id) DO UPDATE SET
          token_hash = EXCLUDED.token_hash,
          environment = EXCLUDED.environment,
          platform_endpoint_arn = EXCLUDED.platform_endpoint_arn,
          enabled = true,
          updated_at = now()
      `, {
        id: randomUUID(), profileId, deviceId, tokenHash: tokenHashHex,
        environment, endpointArn,
      });
    });
    return displacedEndpoints;
  }

  public async removeDeviceInstallation(
    subject: string,
    deviceId: string,
  ): Promise<string | null> {
    const profileId = await this.profileIdForSubject(subject);
    const rows = await this.database.query<Row>(`
      DELETE FROM app.device_installations
      WHERE profile_id = CAST(:profileId AS uuid) AND device_id = :deviceId
      RETURNING platform_endpoint_arn AS "endpointArn"
    `, { profileId, deviceId });
    return rows[0] === undefined ? null : nullableString(rows[0], "endpointArn");
  }

  private async questionById(
    questionId: string,
    viewerId: string,
    executor: DatabaseTransaction = this.database,
  ): Promise<Question> {
    const rows = await executor.query<Row>(`
      SELECT jsonb_build_object(
        'id', q.id::text,
        'asker', ${profileSummaryProjection("asker")},
        'recipient', ${profileSummaryProjection("recipient")},
        'text', q.text,
        'state', q.state,
        'sourceChapterId', q.source_chapter_id::text,
        'reservedUntil', CASE
          WHEN q.reserved_by_attempt_id IS NOT NULL AND q.reserved_until > now()
          THEN q.reserved_until ELSE NULL END,
        'createdAt', q.created_at,
        'updatedAt', q.updated_at
      ) AS "question"
      FROM app.questions q
      JOIN app.profiles asker ON asker.id = q.asker_id
      JOIN app.profiles recipient ON recipient.id = q.recipient_id
      WHERE q.id = CAST(:questionId AS uuid)
        AND (q.asker_id = CAST(:viewerId AS uuid) OR q.recipient_id = CAST(:viewerId AS uuid))
      LIMIT 1
    `, { questionId, viewerId });
    const row = rows[0];
    if (row === undefined) {
      throw new DomainError(404, "question_not_found", "The question does not exist.");
    }
    return questionSchema.parse(jsonColumn(row, "question"));
  }

  public async createQuestion(
    subject: string,
    request: CreateQuestionRequest,
    idempotencyKey: string,
  ): Promise<{ question: Question; pushRequired: boolean }> {
    let questionId = "";
    let pushRequired = false;
    const askerId = await this.profileIdForSubject(subject);
    await this.database.transaction(async (transaction) => {
      await transaction.query(`
        SELECT pg_advisory_xact_lock(hashtext(:lockKey)) AS "locked"
      `, { lockKey: `question:${askerId}:${idempotencyKey}` });
      const existing = await transaction.query<Row>(`
        SELECT id::text AS "id", recipient_id::text AS "recipientId",
               text, source_chapter_id::text AS "sourceChapterId"
        FROM app.questions
        WHERE asker_id = CAST(:askerId AS uuid) AND idempotency_key = :idempotencyKey
      `, { askerId, idempotencyKey });
      if (existing[0] !== undefined) {
        const row = existing[0];
        const sameRequest = requiredString(row, "recipientId") === request.recipientId
          && requiredString(row, "text") === request.text
          && nullableString(row, "sourceChapterId") === (request.sourceChapterId ?? null);
        if (!sameRequest) {
          throw new DomainError(
            409,
            "idempotency_conflict",
            "This Idempotency-Key was already used for a different question.",
          );
        }
        questionId = requiredString(row, "id");
        return;
      }

      const allowed = await transaction.query<Row>(`
        SELECT 1 AS "allowed"
        FROM app.follows f
        JOIN app.profiles recipient ON recipient.id = f.followed_id
        WHERE f.follower_id = CAST(:askerId AS uuid)
          AND f.followed_id = CAST(:recipientId AS uuid)
          AND recipient.account_state = 'active'
      `, { askerId, recipientId: request.recipientId });
      if (allowed.length === 0) {
        throw new DomainError(
          403,
          "recipient_not_followed",
          "Follow this person before asking a question.",
        );
      }
      if (request.sourceChapterId !== undefined && request.sourceChapterId !== null) {
        const source = await transaction.query<Row>(`
          SELECT 1 AS "valid"
          FROM app.reel_chapters chapter
          JOIN app.reels reel ON reel.id = chapter.reel_id
          WHERE chapter.id = CAST(:chapterId AS uuid)
            AND reel.publication_state = 'published' AND reel.deleted_at IS NULL
            AND reel.author_id = CAST(:recipientId AS uuid)
        `, { chapterId: request.sourceChapterId, recipientId: request.recipientId });
        if (source.length === 0) {
          throw new DomainError(422, "invalid_source_chapter", "The follow-up chapter is unavailable.");
        }
      }

      questionId = randomUUID();
      pushRequired = true;
      await transaction.query(`
        INSERT INTO app.questions (
          id, asker_id, recipient_id, idempotency_key, text, source_chapter_id
        ) VALUES (
          CAST(:id AS uuid), CAST(:askerId AS uuid), CAST(:recipientId AS uuid),
          :idempotencyKey, :text, CAST(:sourceChapterId AS uuid)
        )
      `, {
        id: questionId,
        askerId,
        recipientId: request.recipientId,
        idempotencyKey,
        text: request.text,
        sourceChapterId: request.sourceChapterId ?? null,
      });
    });
    return {
      question: await this.questionById(questionId, askerId),
      pushRequired,
    };
  }

  public async declineQuestion(
    subject: string,
    questionId: string,
  ): Promise<Question> {
    const viewerId = await this.profileIdForSubject(subject);
    await this.database.transaction(async (transaction) => {
      const rows = await transaction.query<Row>(`
        SELECT asker_id::text AS "askerId", recipient_id::text AS "recipientId",
               state, reserved_by_attempt_id::text AS "reservedByAttemptId",
               reserved_until AS "reservedUntil"
        FROM app.questions
        WHERE id = CAST(:questionId AS uuid)
        FOR UPDATE
      `, { questionId });
      const row = rows[0];
      if (row === undefined) {
        throw new DomainError(404, "question_not_found", "The question does not exist.");
      }
      if (requiredString(row, "recipientId") !== viewerId) {
        throw new DomainError(403, "question_action_forbidden", "You cannot perform that action.");
      }
      const state = requiredString(row, "state");
      if (state === "declined") {
        return;
      }
      if (state !== "pending") {
        throw new DomainError(409, "question_not_pending", "The question is no longer pending.");
      }
      const reservedByAttemptId = nullableString(row, "reservedByAttemptId");
      const reservedUntil = nullableString(row, "reservedUntil");
      if (reservedByAttemptId !== null) {
        await transaction.query(`
          UPDATE app.publish_attempts SET
            state = CASE
              WHEN CAST(:reservedUntil AS timestamptz) > now() THEN 'failed'
              ELSE 'expired'
            END,
            error_code = CASE
              WHEN CAST(:reservedUntil AS timestamptz) > now() THEN 'question_changed'
              ELSE 'publish_attempt_expired'
            END,
            updated_at = now()
          WHERE id = CAST(:attemptId AS uuid)
            AND state IN ('waitingForUpload', 'validating')
        `, { attemptId: reservedByAttemptId, reservedUntil });
        await transaction.query(`
          UPDATE app.questions SET
            reserved_by_attempt_id = NULL, reserved_until = NULL,
            version = version + 1, updated_at = now()
          WHERE reserved_by_attempt_id = CAST(:attemptId AS uuid)
            AND state = 'pending'
        `, { attemptId: reservedByAttemptId });
      }
      await transaction.query(`
        UPDATE app.questions SET
          state = 'declined',
          reserved_by_attempt_id = NULL,
          reserved_until = NULL,
          version = version + 1,
          updated_at = now()
        WHERE id = CAST(:questionId AS uuid)
      `, { questionId });
    });
    return this.questionById(questionId, viewerId);
  }

  public async pushEndpointsForProfiles(
    profileIds: readonly string[],
    actorId: string,
  ): Promise<{ endpointArns: string[]; actorDisplayName: string | null }> {
    const ids = [...new Set(profileIds)];
    if (ids.length === 0) {
      return { endpointArns: [], actorDisplayName: null };
    }
    const placeholders = ids.map((_, index) => `CAST(:profile${index} AS uuid)`);
    const parameters: Record<string, string> = { actorId };
    ids.forEach((id, index) => {
      parameters[`profile${index}`] = id;
    });
    const rows = await this.database.query<Row>(`
      SELECT DISTINCT platform_endpoint_arn AS "endpointArn",
        (SELECT display_name FROM app.profiles
          WHERE id = CAST(:actorId AS uuid) AND account_state = 'active'
        ) AS "actorDisplayName"
      FROM app.device_installations
      WHERE profile_id IN (${placeholders.join(", ")})
        AND enabled = true AND platform_endpoint_arn IS NOT NULL
    `, parameters, { retryTransient: true });
    return {
      endpointArns: rows.map((row) => requiredString(row, "endpointArn")),
      actorDisplayName: rows[0] ? nullableString(rows[0], "actorDisplayName") : null,
    };
  }

  public async answerableQuestions(
    subject: string,
    cursorValue: string | undefined,
    limit: number,
  ): Promise<{ items: unknown[]; nextCursor: string | null }> {
    const viewerId = await this.profileIdForSubject(subject);
    const cursor = decodeTimelineCursor(cursorValue);
    const rows = await this.database.query<Row>(`
      SELECT jsonb_build_object(
        'id', q.id::text,
        'asker', ${profileSummaryProjection("asker")},
        'recipient', ${profileSummaryProjection("recipient")},
        'text', q.text,
        'state', q.state,
        'sourceChapterId', q.source_chapter_id::text,
        'reservedUntil', CASE WHEN q.reserved_until > now() THEN q.reserved_until ELSE NULL END,
        'createdAt', q.created_at,
        'updatedAt', q.updated_at
      ) AS "question"
      FROM app.questions q
      JOIN app.profiles asker ON asker.id = q.asker_id
      JOIN app.profiles recipient ON recipient.id = q.recipient_id
      WHERE q.recipient_id = CAST(:viewerId AS uuid)
        AND q.state = 'pending'
        AND (
          q.reserved_by_attempt_id IS NULL
          OR q.reserved_until IS NULL
          OR q.reserved_until <= now()
        )
        AND (
          CAST(:cursorTimestamp AS timestamptz) IS NULL
          OR (q.created_at, q.id) < (CAST(:cursorTimestamp AS timestamptz), CAST(:cursorId AS uuid))
        )
      ORDER BY q.created_at DESC, q.id DESC
      LIMIT :rowLimit
    `, {
      viewerId,
      cursorTimestamp: cursor?.timestamp ?? null,
      cursorId: cursor?.id ?? null,
      rowLimit: limit + 1,
    }, { retryTransient: true });
    const visible = rows.slice(0, limit);
    const items = visible.map((row) => questionSchema.parse(jsonColumn(row, "question")));
    const last = items.at(-1);
    return questionPageSchema.parse({
      items,
      nextCursor: rows.length > limit && last !== undefined
        ? encodeCursor({
            timestamp: last.createdAt,
            id: last.id,
          })
        : null,
    });
  }
}
