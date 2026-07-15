import assert from "node:assert/strict";
import test from "node:test";
import { FeedRepository } from "../src/db/feed-repository.js";
import { FiveQRepository } from "../src/db/repository.js";
import type {
  Database,
  DatabaseTransaction,
  QueryOptions,
  SqlParameters,
} from "../src/db/data-api.js";

type Row = Record<string, unknown>;

class ScriptedDatabase implements Database {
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
const itemIds = [
  "10000000-0000-4000-8000-000000000001",
  "10000000-0000-4000-8000-000000000002",
  "10000000-0000-4000-8000-000000000003",
] as const;
const postgresScalarTimestamp = "2026-07-15 06:02:51.028560";
const postgresJsonTimestamp = "2026-07-15T06:02:51.028560+00:00";
const repositoryConfig = {
  publishLeaseSeconds: 1_800,
  maxReelBytes: 500 * 1_024 * 1_024,
  maxUserPublishedBytes: 1_024 * 1_024 * 1_024,
  maxAccountPublishedBytes: 25 * 1_024 * 1_024 * 1_024,
  mediaBaseUrl: "https://media.example.com",
};

function profileLookup(): Row[] {
  return [{ id: viewerId, handle: "viewer", displayName: "Viewer" }];
}

function decodeCursor(cursor: string | null): Record<string, unknown> {
  if (cursor === null) {
    assert.fail("Expected the first page to contain a cursor");
  }
  return JSON.parse(Buffer.from(cursor, "base64url").toString("utf8")) as
    Record<string, unknown>;
}

function profileSummary(id: string): Record<string, unknown> {
  return {
    id,
    handle: `user_${id.at(-1)}`,
    displayName: `User ${id.at(-1)}`,
    avatarUrl: null,
  };
}

test("feed cursors use the RFC 3339 timestamp inside the parsed reel", async () => {
  const reel = (id: string): Record<string, unknown> => ({
    id,
    author: profileSummary(authorId),
    chapters: [{
      id: "44444444-4444-4444-8444-444444444444",
      position: 1,
      questionId: "55555555-5555-4555-8555-555555555555",
      questionText: "Question?",
      asker: profileSummary(viewerId),
      timelineStartMs: 0,
      titleDurationMs: 2_500,
      answerDurationMs: 5_000,
      transitionDurationMs: 0,
      totalDurationMs: 7_500,
      theme: "light",
      transition: "cut",
      musicTrackId: null,
      coverFrameMs: 1_000,
    }],
    media: {
      url: "https://media.example.com/published/video.mp4",
      durationMs: 7_500,
      coverFrameMs: 1_000,
    },
    likeCount: 0,
    commentCount: 0,
    uniqueViewCount: 0,
    shareCount: 0,
    viewerHasLiked: false,
    publishedAt: postgresJsonTimestamp,
  });
  const database = new ScriptedDatabase((sql, parameters) => {
    if (sql.includes("FROM app.profiles")) return [{ id: viewerId }];
    if (sql.includes("FROM app.reels reel")) {
      if (parameters["cursorTimestamp"] === null) {
        return itemIds.map((id) => ({
          reel: JSON.stringify(reel(id)),
          sortTimestamp: postgresScalarTimestamp,
          sortId: id,
        }));
      }
      assert.equal(parameters["cursorTimestamp"], postgresJsonTimestamp);
      assert.equal(parameters["cursorId"], itemIds[1]);
      return [{ reel: JSON.stringify(reel(itemIds[2])) }];
    }
    throw new Error(`Unexpected SQL in test: ${sql}`);
  });
  const repository = new FeedRepository(database, repositoryConfig);

  const firstPage = await repository.feed("subject", undefined, 2);
  assert.deepEqual(decodeCursor(firstPage.nextCursor), {
    timestamp: postgresJsonTimestamp,
    id: itemIds[1],
  });
  const secondPage = await repository.feed("subject", firstPage.nextCursor ?? undefined, 2);
  assert.deepEqual(secondPage.items.map(({ id }) => id), [itemIds[2]]);
});

test("question cursors use the RFC 3339 timestamp inside the parsed question", async () => {
  const question = (id: string): Record<string, unknown> => ({
    id,
    asker: profileSummary(authorId),
    recipient: profileSummary(viewerId),
    text: "Question?",
    state: "pending",
    sourceChapterId: null,
    reservedUntil: null,
    createdAt: postgresJsonTimestamp,
    updatedAt: postgresJsonTimestamp,
  });
  const database = new ScriptedDatabase((sql, parameters) => {
    if (sql.includes("FROM app.profiles") && sql.includes("cognito_sub")) {
      return profileLookup();
    }
    if (sql.includes("FROM app.questions q")) {
      if (parameters["cursorTimestamp"] === null) {
        return itemIds.map((id) => ({
          question: JSON.stringify(question(id)),
          sortTimestamp: postgresScalarTimestamp,
          sortId: id,
        }));
      }
      assert.equal(parameters["cursorTimestamp"], postgresJsonTimestamp);
      assert.equal(parameters["cursorId"], itemIds[1]);
      return [{ question: JSON.stringify(question(itemIds[2])) }];
    }
    throw new Error(`Unexpected SQL in test: ${sql}`);
  });
  const repository = new FiveQRepository(database, repositoryConfig);

  const firstPage = await repository.questionInbox("subject", "received", undefined, 2);
  assert.deepEqual(decodeCursor(firstPage.nextCursor), {
    timestamp: postgresJsonTimestamp,
    id: itemIds[1],
  });
  const secondPage = await repository.questionInbox(
    "subject",
    "received",
    firstPage.nextCursor ?? undefined,
    2,
  );
  assert.deepEqual(secondPage.items, [question(itemIds[2])]);
});

test("notification cursors use the RFC 3339 timestamp inside the parsed notification", async () => {
  const notification = (id: string): Record<string, unknown> => ({
    id,
    type: "like",
    actor: profileSummary(authorId),
    questionId: null,
    reelId,
    chapterId: null,
    createdAt: postgresJsonTimestamp,
    readAt: null,
  });
  const database = new ScriptedDatabase((sql, parameters) => {
    if (sql.includes("FROM app.profiles") && sql.includes("cognito_sub")) {
      return profileLookup();
    }
    if (sql.includes("FROM app.notifications n")) {
      if (parameters["cursorTimestamp"] === null) {
        return itemIds.map((id) => ({
          notification: JSON.stringify(notification(id)),
          sortTimestamp: postgresScalarTimestamp,
          sortId: id,
        }));
      }
      assert.equal(parameters["cursorTimestamp"], postgresJsonTimestamp);
      assert.equal(parameters["cursorId"], itemIds[1]);
      return [{ notification: JSON.stringify(notification(itemIds[2])) }];
    }
    throw new Error(`Unexpected SQL in test: ${sql}`);
  });
  const repository = new FiveQRepository(database, repositoryConfig);

  const firstPage = await repository.notifications("subject", undefined, 2);
  assert.deepEqual(decodeCursor(firstPage.nextCursor), {
    timestamp: postgresJsonTimestamp,
    id: itemIds[1],
  });
  const secondPage = await repository.notifications(
    "subject",
    firstPage.nextCursor ?? undefined,
    2,
  );
  assert.deepEqual(secondPage.items, [notification(itemIds[2])]);
});
