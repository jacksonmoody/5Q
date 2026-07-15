import { randomUUID } from "node:crypto";
import {
  commentPageSchema,
  commentSchema,
  likeResponseSchema,
  reelPageSchema,
  reelSchema,
  shareResponseSchema,
  viewResponseSchema,
  type Comment,
  type CreateCommentRequest,
  type LikeResponse,
  type Reel,
  type ShareResponse,
  type ViewResponse,
} from "../contracts.js";
import { decodeTimelineCursor, encodeCursor } from "../cursor.js";
import { DomainError } from "../errors.js";
import type { RuntimeConfig } from "../runtime-config.js";
import type { Database, DatabaseTransaction } from "./data-api.js";

type Row = Record<string, unknown>;

function requiredString(row: Row, key: string): string {
  const value = row[key];
  if (typeof value !== "string") {
    throw new Error(`Database result is missing string field ${key}`);
  }
  return value;
}

function requiredNumber(row: Row, key: string): number {
  const value = row[key];
  if (typeof value !== "number" || !Number.isInteger(value)) {
    throw new Error(`Database result is missing integer field ${key}`);
  }
  return value;
}

function jsonColumn(row: Row, key: string): unknown {
  const value = row[key];
  return typeof value === "string" ? JSON.parse(value) : value;
}

function profileSummaryProjection(profileAlias: string): string {
  return `jsonb_build_object(
    'id', ${profileAlias}.id::text,
    'handle', ${profileAlias}.handle,
    'displayName', ${profileAlias}.display_name,
    'avatarUrl', ${profileAlias}.avatar_url
  )`;
}

function commentProjection(commentAlias: string, authorAlias: string): string {
  return `jsonb_build_object(
    'id', ${commentAlias}.id::text,
    'reelId', ${commentAlias}.reel_id::text,
    'author', ${profileSummaryProjection(authorAlias)},
    'text', ${commentAlias}.text,
    'createdAt', ${commentAlias}.created_at
  )`;
}

function reelProjection(mediaBaseUrl: string): string {
  const escapedMediaBaseUrl = mediaBaseUrl.replaceAll("'", "''").replace(/\/$/u, "");
  return `jsonb_build_object(
    'id', reel.id::text,
    'author', ${profileSummaryProjection("author")},
    'chapters', COALESCE((
      SELECT jsonb_agg(
        jsonb_build_object(
          'id', chapter.id::text,
          'position', chapter.position,
          'questionId', chapter.question_id::text,
          'questionText', chapter.question_text,
          'asker', jsonb_build_object(
            'id', chapter.asker_id::text,
            'handle', chapter.asker_handle,
            'displayName', chapter.asker_display_name,
            'avatarUrl', chapter.asker_avatar_url
          ),
          'timelineStartMs', chapter.timeline_start_ms,
          'titleDurationMs', chapter.title_duration_ms,
          'answerDurationMs', chapter.answer_duration_ms,
          'transitionDurationMs', chapter.transition_duration_ms,
          'totalDurationMs', chapter.total_duration_ms,
          'theme', chapter.theme,
          'transition', chapter.transition,
          'musicTrackId', chapter.music_track_id::text,
          'coverFrameMs', chapter.cover_frame_ms
        ) ORDER BY chapter.position
      )
      FROM app.reel_chapters chapter WHERE chapter.reel_id = reel.id
    ), '[]'::jsonb),
    'media', jsonb_build_object(
      'url', '${escapedMediaBaseUrl}/' || media.published_key,
      'durationMs', media.duration_ms,
      'coverFrameMs', media.cover_frame_ms
    ),
    'likeCount', reel.like_count,
    'commentCount', reel.comment_count,
    'uniqueViewCount', reel.unique_view_count,
    'shareCount', reel.share_count,
    'viewerHasLiked', EXISTS (
      SELECT 1 FROM app.reel_likes viewer_like
      WHERE viewer_like.reel_id = reel.id
        AND viewer_like.profile_id = CAST(:viewerId AS uuid)
    ),
    'publishedAt', reel.published_at
  )`;
}

export class FeedRepository {
  public constructor(
    private readonly database: Database,
    private readonly config: Pick<RuntimeConfig, "mediaBaseUrl">,
  ) {}

  private async viewerId(subject: string): Promise<string> {
    const rows = await this.database.query<Row>(`
      SELECT id::text AS "id" FROM app.profiles
      WHERE cognito_sub = :subject AND account_state = 'active'
        AND handle IS NOT NULL AND display_name IS NOT NULL
      LIMIT 1
    `, { subject }, { retryTransient: true });
    const row = rows[0];
    if (row === undefined) {
      throw new DomainError(403, "profile_required", "Complete profile onboarding first.");
    }
    return requiredString(row, "id");
  }

  public async reel(subject: string, reelId: string): Promise<Reel> {
    const viewerId = await this.viewerId(subject);
    const rows = await this.database.query<Row>(`
      SELECT ${reelProjection(this.config.mediaBaseUrl)} AS "reel"
      FROM app.reels reel
      JOIN app.profiles author ON author.id = reel.author_id
      JOIN app.media_assets media ON media.id = reel.media_asset_id
      WHERE reel.id = CAST(:reelId AS uuid)
        AND reel.publication_state = 'published'
        AND reel.deleted_at IS NULL
      LIMIT 1
    `, { reelId, viewerId }, { retryTransient: true });
    const row = rows[0];
    if (row === undefined) {
      throw new DomainError(404, "reel_not_found", "The reel does not exist.");
    }
    return reelSchema.parse(jsonColumn(row, "reel"));
  }

  private async reelPage(
    subject: string,
    cursorValue: string | undefined,
    limit: number,
    restriction: "feed" | "profile",
    profileId?: string,
  ): Promise<{ items: Reel[]; nextCursor: string | null }> {
    const viewerId = await this.viewerId(subject);
    const cursor = decodeTimelineCursor(cursorValue);
    const restrictionSql = restriction === "feed"
      ? `EXISTS (
          SELECT 1 FROM app.follows follow
          WHERE follow.follower_id = CAST(:viewerId AS uuid)
            AND follow.followed_id = reel.author_id
        )`
      : "reel.author_id = CAST(:profileId AS uuid)";
    const rows = await this.database.query<Row>(`
      SELECT ${reelProjection(this.config.mediaBaseUrl)} AS "reel"
      FROM app.reels reel
      JOIN app.profiles author ON author.id = reel.author_id
      JOIN app.media_assets media ON media.id = reel.media_asset_id
      WHERE reel.publication_state = 'published'
        AND reel.deleted_at IS NULL
        AND ${restrictionSql}
        AND (
          CAST(:cursorTimestamp AS timestamptz) IS NULL
          OR (reel.published_at, reel.id) < (
            CAST(:cursorTimestamp AS timestamptz), CAST(:cursorId AS uuid)
          )
        )
      ORDER BY reel.published_at DESC, reel.id DESC
      LIMIT :rowLimit
    `, {
      viewerId,
      profileId: profileId ?? null,
      cursorTimestamp: cursor?.timestamp ?? null,
      cursorId: cursor?.id ?? null,
      rowLimit: limit + 1,
    }, { retryTransient: true });
    const visible = rows.slice(0, limit);
    const items = visible.map((row) => reelSchema.parse(jsonColumn(row, "reel")));
    const last = items.at(-1);
    return reelPageSchema.parse({
      items,
      nextCursor: rows.length > limit && last !== undefined
        ? encodeCursor({
            timestamp: last.publishedAt,
            id: last.id,
          })
        : null,
    });
  }

  public feed(
    subject: string,
    cursor: string | undefined,
    limit: number,
  ): Promise<{ items: Reel[]; nextCursor: string | null }> {
    return this.reelPage(subject, cursor, limit, "feed");
  }

  public profileReels(
    subject: string,
    profileId: string,
    cursor: string | undefined,
    limit: number,
  ): Promise<{ items: Reel[]; nextCursor: string | null }> {
    return this.reelPage(subject, cursor, limit, "profile", profileId);
  }

  private async publishedReelForUpdate(
    transaction: DatabaseTransaction,
    reelId: string,
  ): Promise<{
    authorId: string;
    likeCount: number;
    commentCount: number;
    uniqueViewCount: number;
    shareCount: number;
  }> {
    const rows = await transaction.query<Row>(`
      SELECT author_id::text AS "authorId", like_count AS "likeCount",
             comment_count AS "commentCount",
             unique_view_count AS "uniqueViewCount", share_count AS "shareCount"
      FROM app.reels
      WHERE id = CAST(:reelId AS uuid)
        AND publication_state = 'published' AND deleted_at IS NULL
      FOR UPDATE
    `, { reelId });
    const row = rows[0];
    if (row === undefined) {
      throw new DomainError(404, "reel_not_found", "The reel does not exist.");
    }
    return {
      authorId: requiredString(row, "authorId"),
      likeCount: requiredNumber(row, "likeCount"),
      commentCount: requiredNumber(row, "commentCount"),
      uniqueViewCount: requiredNumber(row, "uniqueViewCount"),
      shareCount: requiredNumber(row, "shareCount"),
    };
  }

  private async assertPublishedReel(reelId: string): Promise<void> {
    const rows = await this.database.query<Row>(`
      SELECT 1 AS "exists"
      FROM app.reels
      WHERE id = CAST(:reelId AS uuid)
        AND publication_state = 'published' AND deleted_at IS NULL
      LIMIT 1
    `, { reelId }, { retryTransient: true });
    if (rows.length === 0) {
      throw new DomainError(404, "reel_not_found", "The reel does not exist.");
    }
  }

  public async setLiked(
    subject: string,
    reelId: string,
    liked: boolean,
  ): Promise<LikeResponse & {
    notificationCreated: boolean;
    notificationRecipientId: string | null;
  }> {
    const viewerId = await this.viewerId(subject);
    let notificationCreated = false;
    let notificationRecipientId: string | null = null;
    const response = await this.database.transaction(async (transaction) => {
      const reel = await this.publishedReelForUpdate(transaction, reelId);
      let likeCount = reel.likeCount;

      if (liked) {
        const inserted = await transaction.query<Row>(`
          INSERT INTO app.reel_likes (reel_id, profile_id)
          VALUES (CAST(:reelId AS uuid), CAST(:viewerId AS uuid))
          ON CONFLICT DO NOTHING
          RETURNING reel_id::text AS "reelId"
        `, { reelId, viewerId });
        if (inserted.length > 0) {
          const updated = await transaction.query<Row>(`
            UPDATE app.reels SET like_count = like_count + 1
            WHERE id = CAST(:reelId AS uuid)
            RETURNING like_count AS "likeCount"
          `, { reelId });
          const updatedRow = updated[0];
          if (updatedRow === undefined) {
            throw new Error("Liked reel disappeared during its transaction");
          }
          likeCount = requiredNumber(updatedRow, "likeCount");

          if (reel.authorId !== viewerId) {
            const notification = await transaction.query<Row>(`
              INSERT INTO app.notifications (
                id, recipient_id, actor_id, type, reel_id, deduplication_key
              ) VALUES (
                CAST(:id AS uuid), CAST(:recipientId AS uuid),
                CAST(:actorId AS uuid), 'like', CAST(:reelId AS uuid),
                :deduplicationKey
              )
              ON CONFLICT (deduplication_key) DO NOTHING
              RETURNING id::text AS "id"
            `, {
              id: randomUUID(),
              recipientId: reel.authorId,
              actorId: viewerId,
              reelId,
              deduplicationKey: `like:${reelId}:${viewerId}`,
            });
            notificationCreated = notification.length > 0;
            notificationRecipientId = notificationCreated ? reel.authorId : null;
          }
        }
      } else {
        const deleted = await transaction.query<Row>(`
          DELETE FROM app.reel_likes
          WHERE reel_id = CAST(:reelId AS uuid)
            AND profile_id = CAST(:viewerId AS uuid)
          RETURNING reel_id::text AS "reelId"
        `, { reelId, viewerId });
        if (deleted.length > 0) {
          const updated = await transaction.query<Row>(`
            UPDATE app.reels SET like_count = GREATEST(like_count - 1, 0)
            WHERE id = CAST(:reelId AS uuid)
            RETURNING like_count AS "likeCount"
          `, { reelId });
          const updatedRow = updated[0];
          if (updatedRow === undefined) {
            throw new Error("Unliked reel disappeared during its transaction");
          }
          likeCount = requiredNumber(updatedRow, "likeCount");
        }
      }

      return likeResponseSchema.parse({ reelId, liked, likeCount });
    });
    return { ...response, notificationCreated, notificationRecipientId };
  }

  private async commentById(
    executor: DatabaseTransaction,
    commentId: string,
  ): Promise<Comment> {
    const rows = await executor.query<Row>(`
      SELECT ${commentProjection("comment", "author")} AS "comment"
      FROM app.comments comment
      JOIN app.profiles author ON author.id = comment.author_id
      WHERE comment.id = CAST(:commentId AS uuid)
      LIMIT 1
    `, { commentId });
    const row = rows[0];
    if (row === undefined) {
      throw new Error("Committed comment could not be read");
    }
    return commentSchema.parse(jsonColumn(row, "comment"));
  }

  public async createComment(
    subject: string,
    reelId: string,
    request: CreateCommentRequest,
    idempotencyKey: string,
  ): Promise<{
    comment: Comment;
    notificationCreated: boolean;
    notificationRecipientId: string | null;
  }> {
    const authorId = await this.viewerId(subject);
    let notificationCreated = false;
    let notificationRecipientId: string | null = null;
    const comment = await this.database.transaction(async (transaction) => {
      await transaction.query(`
        SELECT pg_advisory_xact_lock(hashtext(:lockKey)) AS "locked"
      `, { lockKey: `comment:${authorId}:${idempotencyKey}` });
      const existing = await transaction.query<Row>(`
        SELECT id::text AS "id", reel_id::text AS "reelId", text
        FROM app.comments
        WHERE author_id = CAST(:authorId AS uuid)
          AND idempotency_key = :idempotencyKey
      `, { authorId, idempotencyKey });
      const existingRow = existing[0];
      if (existingRow !== undefined) {
        if (
          requiredString(existingRow, "reelId") !== reelId
          || requiredString(existingRow, "text") !== request.text
        ) {
          throw new DomainError(
            409,
            "idempotency_conflict",
            "This Idempotency-Key was already used for a different comment.",
          );
        }
        await this.publishedReelForUpdate(transaction, reelId);
        return this.commentById(transaction, requiredString(existingRow, "id"));
      }

      const reel = await this.publishedReelForUpdate(transaction, reelId);
      const commentId = randomUUID();
      await transaction.query(`
        INSERT INTO app.comments (
          id, reel_id, author_id, idempotency_key, text
        ) VALUES (
          CAST(:id AS uuid), CAST(:reelId AS uuid), CAST(:authorId AS uuid),
          :idempotencyKey, :text
        )
      `, {
        id: commentId,
        reelId,
        authorId,
        idempotencyKey,
        text: request.text,
      });
      await transaction.query(`
        UPDATE app.reels SET comment_count = comment_count + 1
        WHERE id = CAST(:reelId AS uuid)
      `, { reelId });

      if (reel.authorId !== authorId) {
        const notification = await transaction.query<Row>(`
          INSERT INTO app.notifications (
            id, recipient_id, actor_id, type, reel_id,
            deduplication_key, payload
          ) VALUES (
            CAST(:id AS uuid), CAST(:recipientId AS uuid),
            CAST(:actorId AS uuid), 'comment', CAST(:reelId AS uuid),
            :deduplicationKey, CAST(:payload AS jsonb)
          )
          ON CONFLICT (deduplication_key) DO NOTHING
          RETURNING id::text AS "id"
        `, {
          id: randomUUID(),
          recipientId: reel.authorId,
          actorId: authorId,
          reelId,
          deduplicationKey: `comment:${commentId}`,
          payload: JSON.stringify({ commentId }),
        });
        notificationCreated = notification.length > 0;
        notificationRecipientId = notificationCreated ? reel.authorId : null;
      }
      return this.commentById(transaction, commentId);
    });
    return { comment, notificationCreated, notificationRecipientId };
  }

  public async comments(
    subject: string,
    reelId: string,
    cursorValue: string | undefined,
    limit: number,
  ): Promise<{ items: Comment[]; nextCursor: string | null }> {
    await this.viewerId(subject);
    await this.assertPublishedReel(reelId);
    const cursor = decodeTimelineCursor(cursorValue);
    const rows = await this.database.query<Row>(`
      SELECT ${commentProjection("comment", "author")} AS "comment"
      FROM app.comments comment
      JOIN app.profiles author ON author.id = comment.author_id
      WHERE comment.reel_id = CAST(:reelId AS uuid)
        AND (
          CAST(:cursorTimestamp AS timestamptz) IS NULL
          OR (comment.created_at, comment.id) > (
            CAST(:cursorTimestamp AS timestamptz), CAST(:cursorId AS uuid)
          )
        )
      ORDER BY comment.created_at, comment.id
      LIMIT :rowLimit
    `, {
      reelId,
      cursorTimestamp: cursor?.timestamp ?? null,
      cursorId: cursor?.id ?? null,
      rowLimit: limit + 1,
    }, { retryTransient: true });
    const visible = rows.slice(0, limit);
    const items = visible.map((row) => commentSchema.parse(jsonColumn(row, "comment")));
    const last = items.at(-1);
    return commentPageSchema.parse({
      items,
      nextCursor: rows.length > limit && last !== undefined
        ? encodeCursor({
            // PostgreSQL JSON renders timestamptz values as RFC 3339, while
            // the Data API's top-level scalar JSON uses a space-separated,
            // offset-free value that our cursor contract intentionally rejects.
            timestamp: last.createdAt,
            id: last.id,
          })
        : null,
    });
  }

  public async recordView(subject: string, reelId: string): Promise<ViewResponse> {
    const viewerId = await this.viewerId(subject);
    return this.database.transaction(async (transaction) => {
      const reel = await this.publishedReelForUpdate(transaction, reelId);
      const inserted = await transaction.query<Row>(`
        INSERT INTO app.reel_views (reel_id, viewer_id)
        VALUES (CAST(:reelId AS uuid), CAST(:viewerId AS uuid))
        ON CONFLICT DO NOTHING
        RETURNING reel_id::text AS "reelId"
      `, { reelId, viewerId });
      let uniqueViewCount = reel.uniqueViewCount;
      if (inserted.length > 0) {
        const updated = await transaction.query<Row>(`
          UPDATE app.reels SET unique_view_count = unique_view_count + 1
          WHERE id = CAST(:reelId AS uuid)
          RETURNING unique_view_count AS "uniqueViewCount"
        `, { reelId });
        const updatedRow = updated[0];
        if (updatedRow === undefined) {
          throw new Error("Viewed reel disappeared during its transaction");
        }
        uniqueViewCount = requiredNumber(updatedRow, "uniqueViewCount");
      } else {
        await transaction.query(`
          UPDATE app.reel_views SET last_viewed_at = GREATEST(last_viewed_at, now())
          WHERE reel_id = CAST(:reelId AS uuid)
            AND viewer_id = CAST(:viewerId AS uuid)
        `, { reelId, viewerId });
      }
      return viewResponseSchema.parse({ reelId, uniqueViewCount });
    });
  }

  public async recordShare(
    subject: string,
    reelId: string,
    idempotencyKey: string,
  ): Promise<ShareResponse> {
    const sharerId = await this.viewerId(subject);
    return this.database.transaction(async (transaction) => {
      await transaction.query(`
        SELECT pg_advisory_xact_lock(hashtext(:lockKey)) AS "locked"
      `, { lockKey: `share:${sharerId}:${idempotencyKey}` });
      const existing = await transaction.query<Row>(`
        SELECT reel_id::text AS "reelId"
        FROM app.reel_shares
        WHERE sharer_id = CAST(:sharerId AS uuid)
          AND idempotency_key = :idempotencyKey
      `, { sharerId, idempotencyKey });
      const existingRow = existing[0];
      if (
        existingRow !== undefined
        && requiredString(existingRow, "reelId") !== reelId
      ) {
        throw new DomainError(
          409,
          "idempotency_conflict",
          "This Idempotency-Key was already used for a different share.",
        );
      }

      const reel = await this.publishedReelForUpdate(transaction, reelId);
      let shareCount = reel.shareCount;
      if (existingRow === undefined) {
        await transaction.query(`
          INSERT INTO app.reel_shares (
            id, reel_id, sharer_id, idempotency_key
          ) VALUES (
            CAST(:id AS uuid), CAST(:reelId AS uuid),
            CAST(:sharerId AS uuid), :idempotencyKey
          )
        `, { id: randomUUID(), reelId, sharerId, idempotencyKey });
        const updated = await transaction.query<Row>(`
          UPDATE app.reels SET share_count = share_count + 1
          WHERE id = CAST(:reelId AS uuid)
          RETURNING share_count AS "shareCount"
        `, { reelId });
        const updatedRow = updated[0];
        if (updatedRow === undefined) {
          throw new Error("Shared reel disappeared during its transaction");
        }
        shareCount = requiredNumber(updatedRow, "shareCount");
      }
      return shareResponseSchema.parse({ reelId, shareCount });
    });
  }

  public async playbackMedia(
    subject: string,
    reelId: string,
  ): Promise<{ mediaUrl: string }> {
    await this.viewerId(subject);
    const rows = await this.database.query<Row>(`
      SELECT :mediaBaseUrl || '/' || media.published_key AS "mediaUrl"
      FROM app.reels reel
      JOIN app.media_assets media ON media.id = reel.media_asset_id
      WHERE reel.id = CAST(:reelId AS uuid)
        AND reel.publication_state = 'published'
        AND reel.deleted_at IS NULL
      LIMIT 1
    `, {
      reelId,
      mediaBaseUrl: this.config.mediaBaseUrl.replace(/\/$/u, ""),
    }, { retryTransient: true });
    const row = rows[0];
    if (row === undefined) {
      throw new DomainError(404, "reel_not_found", "The reel does not exist.");
    }
    return { mediaUrl: requiredString(row, "mediaUrl") };
  }
}
