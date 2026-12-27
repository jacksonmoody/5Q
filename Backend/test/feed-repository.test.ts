import assert from "node:assert/strict";
import test from "node:test";
import { DomainError } from "../src/errors.js";
import { FeedRepository } from "../src/db/feed-repository.js";
import type {
  Database,
  DatabaseTransaction,
  QueryOptions,
  SqlParameters,
} from "../src/db/data-api.js";

type Row = Record<string, unknown>;

class ScriptedDatabase implements Database {
  public readonly calls: Array<{ sql: string; parameters: SqlParameters }> = [];

  public constructor(
    private readonly response: (
      sql: string,
      parameters: SqlParameters,
      options: QueryOptions,
    ) => Row[],
  ) {}

  public async query<T extends Row>(
    sql: string,
    parameters: SqlParameters = {},
    options: QueryOptions = {},
  ): Promise<T[]> {
    this.calls.push({ sql, parameters });
    return this.response(sql, parameters, options) as T[];
  }

  public async transaction<T>(
    work: (transaction: DatabaseTransaction) => Promise<T>,
  ): Promise<T> {
    return work(this);
  }
}

const viewerId = "11111111-1111-4111-8111-111111111111";
const authorId = "22222222-2222-4222-8222-222222222222";
const reelId = "33333333-3333-4333-8333-333333333333";
const otherReelId = "44444444-4444-4444-8444-444444444444";
const commentTimestamp = "2026-07-14T12:00:00.000Z";
const config = { mediaBaseUrl: "https://media.example.com" };

function profileRow(): Row[] {
  return [{ id: viewerId }];
}

function publishedReelRow(
  overrides: Partial<Record<
    "authorId" | "likeCount" | "commentCount" | "uniqueViewCount" | "shareCount",
    string | number
  >> = {},
): Row[] {
  return [{
    authorId,
    likeCount: 0,
    commentCount: 0,
    uniqueViewCount: 0,
    shareCount: 0,
    ...overrides,
  }];
}

function commentJson(id: string, text: string, reel = reelId): string {
  return JSON.stringify({
    id,
    reelId: reel,
    author: {
      id: viewerId,
      handle: "viewer",
      displayName: "Viewer",
      avatarUrl: null,
    },
    text,
    createdAt: commentTimestamp,
  });
}

test("like set semantics keep counters stable across replays and relikes", async () => {
  let liked = false;
  let likeCount = 0;
  const database = new ScriptedDatabase((sql) => {
    if (sql.includes("FROM app.profiles")) return profileRow();
    if (sql.includes("FROM app.reels") && sql.includes("FOR UPDATE")) {
      return publishedReelRow({ likeCount });
    }
    if (sql.includes("INSERT INTO app.reel_likes")) {
      if (liked) return [];
      liked = true;
      return [{ reelId }];
    }
    if (sql.includes("like_count = like_count + 1")) {
      likeCount += 1;
      return [{ likeCount }];
    }
    if (sql.includes("DELETE FROM app.reel_likes")) {
      if (!liked) return [];
      liked = false;
      return [{ reelId }];
    }
    if (sql.includes("like_count = GREATEST")) {
      likeCount = Math.max(likeCount - 1, 0);
      return [{ likeCount }];
    }
    throw new Error(`Unexpected SQL in test: ${sql}`);
  });
  const repository = new FeedRepository(database, config);

  const firstLike = await repository.setLiked("subject", reelId, true);
  const replayedLike = await repository.setLiked("subject", reelId, true);
  const firstUnlike = await repository.setLiked("subject", reelId, false);
  const replayedUnlike = await repository.setLiked("subject", reelId, false);
  const relike = await repository.setLiked("subject", reelId, true);

  assert.deepEqual(firstLike, {
    reelId,
    liked: true,
    likeCount: 1,
    pushRecipientId: authorId,
    pushActorId: viewerId,
  });
  assert.equal(replayedLike.likeCount, 1);
  assert.equal(replayedLike.pushRecipientId, null);
  assert.equal(firstUnlike.likeCount, 0);
  assert.equal(firstUnlike.pushRecipientId, null);
  assert.equal(replayedUnlike.likeCount, 0);
  assert.equal(replayedUnlike.pushRecipientId, null);
  assert.equal(relike.likeCount, 1);
  assert.equal(relike.pushRecipientId, authorId);
  assert.equal(likeCount, 1);
  assert.equal(
    database.calls.some(({ sql }) => sql.includes("app.notifications")),
    false,
  );
});

test("likes and comments never write durable Activity rows", async () => {
  const likeDatabase = new ScriptedDatabase((sql) => {
    if (sql.includes("FROM app.profiles")) return profileRow();
    if (sql.includes("FROM app.reels") && sql.includes("FOR UPDATE")) {
      return publishedReelRow({ authorId: viewerId });
    }
    if (sql.includes("INSERT INTO app.reel_likes")) return [{ reelId }];
    if (sql.includes("like_count = like_count + 1")) return [{ likeCount: 1 }];
    throw new Error(`Unexpected SQL in test: ${sql}`);
  });
  const selfLike = await new FeedRepository(likeDatabase, config).setLiked(
    "subject",
    reelId,
    true,
  );
  assert.equal(selfLike.pushRecipientId, null);

  let storedCommentId = "";
  const commentDatabase = new ScriptedDatabase((sql, parameters) => {
    if (sql.includes("FROM app.profiles")) return profileRow();
    if (sql.includes("pg_advisory_xact_lock")) return [{ locked: true }];
    if (sql.includes("FROM app.comments") && sql.includes("idempotency_key")) return [];
    if (sql.includes("FROM app.reels") && sql.includes("FOR UPDATE")) {
      return publishedReelRow({ authorId: viewerId });
    }
    if (sql.includes("INSERT INTO app.comments")) {
      storedCommentId = String(parameters["id"]);
      return [];
    }
    if (sql.includes("comment_count = comment_count + 1")) return [];
    if (sql.includes("AS \"comment\"") && sql.includes("comment.id")) {
      return [{ comment: commentJson(storedCommentId, "Self comment") }];
    }
    throw new Error(`Unexpected SQL in test: ${sql}`);
  });
  const selfComment = await new FeedRepository(
    commentDatabase,
    config,
  ).createComment(
    "subject",
    reelId,
    { text: "Self comment" },
    "self-comment-key",
  );
  assert.equal(selfComment.pushRecipientId, null);
  assert.equal(
    [...likeDatabase.calls, ...commentDatabase.calls]
      .some(({ sql }) => sql.includes("app.notifications")),
    false,
  );
});

test("comments replay exactly, conflict on changed content, and increment once", async () => {
  let stored: { id: string; reelId: string; text: string } | undefined;
  let commentCount = 0;
  const database = new ScriptedDatabase((sql, parameters) => {
    if (sql.includes("FROM app.profiles")) return profileRow();
    if (sql.includes("pg_advisory_xact_lock")) return [{ locked: true }];
    if (sql.includes("FROM app.comments") && sql.includes("idempotency_key")) {
      return stored === undefined ? [] : [{
        id: stored.id,
        reelId: stored.reelId,
        text: stored.text,
      }];
    }
    if (sql.includes("FROM app.reels") && sql.includes("FOR UPDATE")) {
      return publishedReelRow({ commentCount });
    }
    if (sql.includes("INSERT INTO app.comments")) {
      stored = {
        id: String(parameters["id"]),
        reelId: String(parameters["reelId"]),
        text: String(parameters["text"]),
      };
      return [];
    }
    if (sql.includes("comment_count = comment_count + 1")) {
      commentCount += 1;
      return [];
    }
    if (sql.includes("AS \"comment\"") && sql.includes("comment.id")) {
      assert.ok(stored !== undefined);
      return [{ comment: commentJson(stored.id, stored.text) }];
    }
    throw new Error(`Unexpected SQL in test: ${sql}`);
  });
  const repository = new FeedRepository(database, config);

  const first = await repository.createComment(
    "subject",
    reelId,
    { text: "First comment" },
    "comment-key-123",
  );
  const replay = await repository.createComment(
    "subject",
    reelId,
    { text: "First comment" },
    "comment-key-123",
  );

  assert.deepEqual(replay.comment, first.comment);
  assert.equal(first.pushRecipientId, authorId);
  assert.equal(replay.pushRecipientId, null);
  assert.equal(commentCount, 1);
  assert.equal(
    database.calls.some(({ sql }) => sql.includes("app.notifications")),
    false,
  );
  await assert.rejects(
    repository.createComment(
      "subject",
      reelId,
      { text: "Changed comment" },
      "comment-key-123",
    ),
    (error: unknown) => error instanceof DomainError
      && error.statusCode === 409
      && error.code === "idempotency_conflict",
  );
  assert.equal(commentCount, 1);
});

test("comment pagination is chronological and carries tied timestamps in its cursor", async () => {
  const ids = [
    "10000000-0000-4000-8000-000000000001",
    "10000000-0000-4000-8000-000000000002",
    "10000000-0000-4000-8000-000000000003",
  ];
  const database = new ScriptedDatabase((sql) => {
    if (sql.includes("FROM app.profiles")) return profileRow();
    if (sql.includes("SELECT 1 AS \"exists\"")) return [{ exists: 1 }];
    if (sql.includes("FROM app.comments comment")) {
      return ids.map((id, index) => ({
        comment: commentJson(id, `Comment ${index + 1}`),
        sortTimestamp: commentTimestamp,
        sortId: id,
      }));
    }
    throw new Error(`Unexpected SQL in test: ${sql}`);
  });
  const repository = new FeedRepository(database, config);

  const page = await repository.comments("subject", reelId, undefined, 2);

  assert.deepEqual(page.items.map(({ id }) => id), ids.slice(0, 2));
  assert.ok(page.nextCursor !== null);
  const cursor = JSON.parse(
    Buffer.from(page.nextCursor, "base64url").toString("utf8"),
  ) as Record<string, unknown>;
  assert.deepEqual(cursor, { timestamp: commentTimestamp, id: ids[1] });
  const listCall = database.calls.find(({ sql }) =>
    sql.includes("FROM app.comments comment")
  );
  assert.match(listCall?.sql ?? "", /\(comment\.created_at, comment\.id\) >/u);
  assert.match(listCall?.sql ?? "", /ORDER BY comment\.created_at, comment\.id/u);
});

test("comment cursors round-trip when the Data API uses PostgreSQL's scalar timestamp format", async () => {
  const ids = [
    "10000000-0000-4000-8000-000000000011",
    "10000000-0000-4000-8000-000000000012",
    "10000000-0000-4000-8000-000000000013",
  ] as const;
  const postgresScalarTimestamp = "2026-07-15 06:02:51.028560";
  const postgresJsonTimestamp = "2026-07-15T06:02:51.028560+00:00";
  const database = new ScriptedDatabase((sql, parameters) => {
    if (sql.includes("FROM app.profiles")) return profileRow();
    if (sql.includes("SELECT 1 AS \"exists\"")) return [{ exists: 1 }];
    if (sql.includes("FROM app.comments comment")) {
      if (parameters["cursorTimestamp"] === null) {
        return ids.map((id, index) => ({
          comment: JSON.stringify({
            ...JSON.parse(commentJson(id, `Comment ${index + 1}`)) as Record<string, unknown>,
            createdAt: postgresJsonTimestamp,
          }),
          // This is the exact top-level scalar format observed from the live
          // PostgreSQL Data API response. It must never enter the cursor.
          sortTimestamp: postgresScalarTimestamp,
          sortId: id,
        }));
      }
      assert.equal(parameters["cursorTimestamp"], postgresJsonTimestamp);
      assert.equal(parameters["cursorId"], ids[1]);
      return [{
        comment: JSON.stringify({
          ...JSON.parse(commentJson(ids[2], "Comment 3")) as Record<string, unknown>,
          createdAt: postgresJsonTimestamp,
        }),
      }];
    }
    throw new Error(`Unexpected SQL in test: ${sql}`);
  });
  const repository = new FeedRepository(database, config);

  const firstPage = await repository.comments("subject", reelId, undefined, 2);
  if (firstPage.nextCursor === null) {
    assert.fail("Expected a cursor for the first comment page");
  }
  const nextCursor = firstPage.nextCursor;
  const decoded = JSON.parse(
    Buffer.from(nextCursor, "base64url").toString("utf8"),
  ) as Record<string, unknown>;
  assert.deepEqual(decoded, { timestamp: postgresJsonTimestamp, id: ids[1] });

  const secondPage = await repository.comments(
    "subject",
    reelId,
    nextCursor,
    2,
  );
  assert.deepEqual(secondPage.items.map(({ id }) => id), [ids[2]]);
  assert.equal(secondPage.nextCursor, null);
});

test("unique views update their last-seen timestamp but increment once", async () => {
  let viewed = false;
  let uniqueViewCount = 0;
  let lastSeenUpdates = 0;
  const database = new ScriptedDatabase((sql) => {
    if (sql.includes("FROM app.profiles")) return profileRow();
    if (sql.includes("FROM app.reels") && sql.includes("FOR UPDATE")) {
      return publishedReelRow({ uniqueViewCount });
    }
    if (sql.includes("INSERT INTO app.reel_views")) {
      if (viewed) return [];
      viewed = true;
      return [{ reelId }];
    }
    if (sql.includes("unique_view_count = unique_view_count + 1")) {
      uniqueViewCount += 1;
      return [{ uniqueViewCount }];
    }
    if (sql.includes("UPDATE app.reel_views SET last_viewed_at")) {
      lastSeenUpdates += 1;
      return [];
    }
    throw new Error(`Unexpected SQL in test: ${sql}`);
  });
  const repository = new FeedRepository(database, config);

  assert.equal((await repository.recordView("subject", reelId)).uniqueViewCount, 1);
  assert.equal((await repository.recordView("subject", reelId)).uniqueViewCount, 1);
  assert.equal(uniqueViewCount, 1);
  assert.equal(lastSeenUpdates, 1);
});

test("completed shares replay once and reject cross-reel key reuse", async () => {
  let storedReelId: string | undefined;
  let shareCount = 0;
  const database = new ScriptedDatabase((sql, parameters) => {
    if (sql.includes("FROM app.profiles")) return profileRow();
    if (sql.includes("pg_advisory_xact_lock")) return [{ locked: true }];
    if (sql.includes("FROM app.reel_shares")) {
      return storedReelId === undefined ? [] : [{ reelId: storedReelId }];
    }
    if (sql.includes("FROM app.reels") && sql.includes("FOR UPDATE")) {
      return publishedReelRow({ shareCount });
    }
    if (sql.includes("INSERT INTO app.reel_shares")) {
      storedReelId = String(parameters["reelId"]);
      return [];
    }
    if (sql.includes("share_count = share_count + 1")) {
      shareCount += 1;
      return [{ shareCount }];
    }
    throw new Error(`Unexpected SQL in test: ${sql}`);
  });
  const repository = new FeedRepository(database, config);

  assert.equal(
    (await repository.recordShare("subject", reelId, "share-key-123")).shareCount,
    1,
  );
  assert.equal(
    (await repository.recordShare("subject", reelId, "share-key-123")).shareCount,
    1,
  );
  await assert.rejects(
    repository.recordShare("subject", otherReelId, "share-key-123"),
    (error: unknown) => error instanceof DomainError
      && error.statusCode === 409
      && error.code === "idempotency_conflict",
  );
  assert.equal(shareCount, 1);
});

test("reel projection preserves long answers and derives viewerHasLiked from the viewer", async () => {
  const projectedReel = {
    id: reelId,
    author: {
      id: authorId,
      handle: "author",
      displayName: "Author",
      avatarUrl: null,
    },
    chapters: [{
      id: "55555555-5555-4555-8555-555555555555",
      position: 1,
      questionId: "66666666-6666-4666-8666-666666666666",
      questionText: "Question?",
      asker: {
        id: viewerId,
        handle: "viewer",
        displayName: "Viewer",
        avatarUrl: null,
      },
      timelineStartMs: 0,
      titleDurationMs: 2_500,
      answerDurationMs: 595_500,
      transitionDurationMs: 0,
      totalDurationMs: 598_000,
      theme: "light",
      transition: "cut",
      transitionAccentColor: { red: 43, green: 120, blue: 183 },
      musicTrackId: null,
      coverFrameMs: 1_000,
    }],
    media: {
      url: "https://media.example.com/published/video.mp4",
      durationMs: 600_000,
      coverFrameMs: 1_000,
    },
    likeCount: 1,
    commentCount: 0,
    uniqueViewCount: 0,
    shareCount: 0,
    viewerHasLiked: true,
    publishedAt: commentTimestamp,
  };
  const database = new ScriptedDatabase((sql, parameters) => {
    if (sql.includes("FROM app.profiles")) return profileRow();
    if (sql.includes("AS \"reel\"")) {
      assert.equal(parameters["viewerId"], viewerId);
      assert.match(sql, /FROM app\.reel_likes viewer_like/u);
      assert.match(sql, /LEFT JOIN app\.profiles asker ON asker\.id = chapter\.asker_id/u);
      assert.match(sql, /'avatarUrl', asker\.avatar_url/u);
      assert.doesNotMatch(sql, /chapter\.asker_avatar_url/u);
      assert.match(sql, /chapter\.transition_accent_red/u);
      assert.match(sql, /chapter\.transition_accent_green/u);
      assert.match(sql, /chapter\.transition_accent_blue/u);
      return [{ reel: JSON.stringify(projectedReel) }];
    }
    throw new Error(`Unexpected SQL in test: ${sql}`);
  });
  const repository = new FeedRepository(database, config);

  const reel = await repository.reel("subject", reelId);
  assert.equal(reel.viewerHasLiked, true);
  assert.equal(reel.chapters[0]?.answerDurationMs, 595_500);
  assert.equal(reel.media.durationMs, 600_000);
});
