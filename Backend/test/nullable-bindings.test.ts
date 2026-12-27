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

class RecordingDatabase implements Database {
  public readonly calls: Array<{ sql: string; parameters: SqlParameters }> = [];

  public async query<T extends Row>(
    sql: string,
    parameters: SqlParameters = {},
    _options: QueryOptions = {},
  ): Promise<T[]> {
    this.calls.push({ sql, parameters });
    if (sql.includes("WHERE cognito_sub = :subject")) {
      return [{
        id: "11111111-1111-4111-8111-111111111111",
        handle: "viewer",
        displayName: "Viewer",
      }] as unknown as T[];
    }
    return [];
  }

  public async transaction<T>(
    work: (transaction: DatabaseTransaction) => Promise<T>,
  ): Promise<T> {
    return work(this);
  }
}

const repositoryConfig = {
  publishLeaseSeconds: 1_800,
  maxReelBytes: 500 * 1_024 * 1_024,
  maxUserPublishedBytes: 1_024 * 1_024 * 1_024,
  maxAccountPublishedBytes: 25 * 1_024 * 1_024 * 1_024,
  mediaBaseUrl: "https://media.example.com",
};

test("first-page profile search casts nullable Data API cursor parameters", async () => {
  const database = new RecordingDatabase();
  const repository = new FiveQRepository(database, repositoryConfig);

  await repository.searchProfiles("subject", "creator", undefined, 20);

  const call = database.calls.find(({ sql }) => sql.includes("starts_with(lower(p.handle)"));
  assert.ok(call);
  assert.match(call.sql, /CAST\(:cursorHandle AS text\) IS NULL/u);
  assert.match(
    call.sql,
    /CAST\(:cursorHandle AS text\), CAST\(:cursorId AS uuid\)/u,
  );
  assert.equal(call.parameters["cursorHandle"], null);
  assert.equal(call.parameters["cursorId"], null);
});

test("followed-profile listing is scoped to the viewer and supports pagination", async () => {
  const database = new RecordingDatabase();
  const repository = new FiveQRepository(database, repositoryConfig);

  await repository.followingProfiles("subject", undefined, 20);

  const call = database.calls.find(({ sql }) => sql.includes("FROM app.follows f"));
  assert.ok(call);
  assert.match(call.sql, /f\.follower_id = CAST\(:viewerId AS uuid\)/u);
  assert.match(call.sql, /CAST\(:cursorHandle AS text\) IS NULL/u);
  assert.equal(call.parameters["cursorHandle"], null);
  assert.equal(call.parameters["cursorId"], null);
});

test("profile relationship listings select both directions with nullable cursors", async () => {
  const database = new RecordingDatabase();
  const repository = new FiveQRepository(database, repositoryConfig);
  const profileId = "22222222-2222-4222-8222-222222222222";

  await repository.followersForProfile("subject", profileId, undefined, 20);
  await repository.followingForProfile("subject", profileId, undefined, 20);

  const relationshipCalls = database.calls.filter(({ sql }) =>
    sql.includes("FROM app.follows f") && sql.includes(":profileId")
  );
  assert.equal(relationshipCalls.length, 2);
  assert.match(relationshipCalls[0]!.sql, /p\.id = f\.follower_id/u);
  assert.match(relationshipCalls[0]!.sql, /f\.followed_id = CAST\(:profileId AS uuid\)/u);
  assert.match(relationshipCalls[1]!.sql, /p\.id = f\.followed_id/u);
  assert.match(relationshipCalls[1]!.sql, /f\.follower_id = CAST\(:profileId AS uuid\)/u);
  for (const call of relationshipCalls) {
    assert.equal(call.parameters["profileId"], profileId);
    assert.equal(call.parameters["cursorHandle"], null);
    assert.equal(call.parameters["cursorId"], null);
  }
});

test("follow push metadata is emitted only for a newly inserted follow", async () => {
  const viewerId = "11111111-1111-4111-8111-111111111111";
  const followedId = "22222222-2222-4222-8222-222222222222";
  let following = false;
  const database = new class implements Database {
    public readonly calls: Array<{ sql: string; parameters: SqlParameters }> = [];

    public async query<T extends Row>(
      sql: string,
      parameters: SqlParameters = {},
      _options: QueryOptions = {},
    ): Promise<T[]> {
      this.calls.push({ sql, parameters });
      if (sql.includes("WHERE cognito_sub = :subject")) {
        return [{
          id: viewerId,
          handle: "viewer",
          displayName: "Viewer",
        }] as unknown as T[];
      }
      if (sql.includes("WHERE id = CAST(:profileId AS uuid)")) {
        return [{ id: followedId }] as unknown as T[];
      }
      if (sql.includes("INSERT INTO app.follows")) {
        if (following) return [];
        following = true;
        return [{ followerId: viewerId }] as unknown as T[];
      }
      if (sql.includes("DELETE FROM app.follows")) {
        following = false;
        return [];
      }
      throw new Error(`Unexpected SQL in test: ${sql}`);
    }

    public async transaction<T>(
      work: (transaction: DatabaseTransaction) => Promise<T>,
    ): Promise<T> {
      return work(this);
    }
  }();
  const repository = new FiveQRepository(database, repositoryConfig);

  const first = await repository.setFollowing("subject", followedId, true);
  const replay = await repository.setFollowing("subject", followedId, true);
  const removed = await repository.setFollowing("subject", followedId, false);
  const followedAgain = await repository.setFollowing("subject", followedId, true);

  assert.equal(first.pushActorId, viewerId);
  assert.equal(replay.pushActorId, null);
  assert.equal(removed.pushActorId, null);
  assert.equal(followedAgain.pushActorId, viewerId);
  assert.equal(
    database.calls.some(({ sql }) => sql.includes("app.notifications")),
    false,
  );
});

test("the first answerable page casts nullable Data API cursor parameters", async () => {
  const database = new RecordingDatabase();
  const repository = new FiveQRepository(database, repositoryConfig);

  await repository.answerableQuestions("subject", undefined, 20);

  const timelineCalls = database.calls.filter(({ sql }) =>
    sql.includes("CAST(:cursorTimestamp AS timestamptz) IS NULL")
  );
  assert.equal(timelineCalls.length, 1);
  for (const call of timelineCalls) {
    assert.match(
      call.sql,
      /CAST\(:cursorTimestamp AS timestamptz\), CAST\(:cursorId AS uuid\)/u,
    );
    assert.equal(call.parameters["cursorTimestamp"], null);
    assert.equal(call.parameters["cursorId"], null);
  }
});

test("push lookup resolves the active actor separately from enabled recipient devices in one query", async () => {
  const actorId = "11111111-1111-4111-8111-111111111111";
  const recipientId = "22222222-2222-4222-8222-222222222222";
  const database = new class extends RecordingDatabase {
    public override async query<T extends Row>(sql: string, parameters: SqlParameters = {}) {
      this.calls.push({ sql, parameters });
      return ["one", "two"].map((endpointArn) => ({
        endpointArn, actorDisplayName: "Jackson Moody",
      })) as unknown as T[];
    }
  }();
  const repository = new FiveQRepository(database, repositoryConfig);

  assert.deepEqual(await repository.pushEndpointsForProfiles([], actorId), {
    endpointArns: [], actorDisplayName: null,
  });
  const targets = await repository.pushEndpointsForProfiles([recipientId, recipientId], actorId);
  assert.deepEqual(targets, {
    endpointArns: ["one", "two"], actorDisplayName: "Jackson Moody",
  });
  assert.equal(database.calls.length, 1);
  const { sql, parameters } = database.calls[0]!;
  assert.deepEqual(parameters, { actorId, profile0: recipientId });
  assert.match(sql, /id = CAST\(:actorId AS uuid\) AND account_state = 'active'/u);
  assert.match(sql, /profile_id IN \(CAST\(:profile0 AS uuid\)\)/u);
  assert.match(sql, /enabled = true AND platform_endpoint_arn IS NOT NULL/u);
});

test("device ownership reconciliation casts its nullable endpoint parameter", async () => {
  const database = new RecordingDatabase();
  const repository = new FiveQRepository(database, repositoryConfig);

  await repository.upsertDeviceInstallation(
    "subject",
    "device-1",
    "sandbox",
    "a".repeat(64),
    null,
  );

  const call = database.calls.find(({ sql }) =>
    sql.includes("DELETE FROM app.device_installations")
  );
  assert.ok(call);
  assert.match(call.sql, /CAST\(:endpointArn AS text\) IS NOT NULL/u);
  assert.match(call.sql, /platform_endpoint_arn = CAST\(:endpointArn AS text\)/u);
  assert.equal(call.parameters["endpointArn"], null);
});

test("first-page feed queries cast nullable Data API cursor parameters", async () => {
  const database = new RecordingDatabase();
  const repository = new FeedRepository(database, {
    mediaBaseUrl: repositoryConfig.mediaBaseUrl,
  });

  await repository.feed("subject", undefined, 20);

  const call = database.calls.find(({ sql }) =>
    sql.includes("FROM app.reels reel") && sql.includes("ORDER BY reel.published_at")
  );
  assert.ok(call);
  assert.match(call.sql, /CAST\(:cursorTimestamp AS timestamptz\) IS NULL/u);
  assert.match(
    call.sql,
    /CAST\(:cursorTimestamp AS timestamptz\), CAST\(:cursorId AS uuid\)/u,
  );
  assert.equal(call.parameters["cursorTimestamp"], null);
  assert.equal(call.parameters["cursorId"], null);
});
