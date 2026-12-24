import assert from "node:assert/strict";
import test from "node:test";
import type { UpsertProfileRequest } from "../src/contracts.js";
import type {
  Database,
  DatabaseTransaction,
  QueryOptions,
  SqlParameters,
} from "../src/db/data-api.js";
import { FiveQRepository } from "../src/db/repository.js";

type Row = Record<string, unknown>;

class ContactDatabase implements Database {
  public readonly calls: Array<{ sql: string; parameters: SqlParameters }> = [];

  public async query<T extends Row>(
    sql: string,
    parameters: SqlParameters = {},
    _options: QueryOptions = {},
  ): Promise<T[]> {
    this.calls.push({ sql, parameters });
    if (sql.includes("INSERT INTO app.profiles")) {
      return [{ id: "11111111-1111-4111-8111-111111111111" }] as unknown as T[];
    }
    if (sql.includes("'contactNameDiscoverable', true") && sql.includes("p.cognito_sub")) {
      return [{
        profile: {
          id: "11111111-1111-4111-8111-111111111111",
          handle: "contact_friend",
          displayName: "Contact Friend",
          avatarUrl: null,
          bio: null,
          contactNameDiscoverable: true,
          isFollowedByViewer: false,
          followerCount: 0,
          followingCount: 0,
          createdAt: "2026-07-14T00:00:00.000Z",
        },
      }] as unknown as T[];
    }
    if (sql.includes("WHERE cognito_sub = :subject")) {
      return [{
        id: "22222222-2222-4222-8222-222222222222",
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

test("profile upsert persists discoverability and its name token unconditionally", async () => {
  const database = new ContactDatabase();
  const repository = new FiveQRepository(database, repositoryConfig);
  const request: UpsertProfileRequest = {
    handle: "contact_friend",
    displayName: "Contact Friend",
    avatarUrl: null,
    removeAvatar: false,
    bio: null,
    contactNameDiscoverable: false,
  };

  const { profile } = await repository.upsertProfile(
    "cognito-subject",
    request,
    "a".repeat(64),
  );

  const profileWrite = database.calls.find(({ sql }) =>
    sql.includes("INSERT INTO app.profiles")
  );
  assert.ok(profileWrite);
  assert.equal(profileWrite.parameters["discoverable"], true);
  const tokenWrite = database.calls.find(({ sql }) =>
    sql.includes("INSERT INTO app.contact_name_tokens")
  );
  assert.ok(tokenWrite);
  assert.equal(tokenWrite.parameters["lookupToken"], "a".repeat(64));
  assert.equal(profile.contactNameDiscoverable, true);
});

test("contact matching is independent of the retained discoverability column", async () => {
  const database = new ContactDatabase();
  const repository = new FiveQRepository(database, repositoryConfig);

  await repository.contactMatches("cognito-subject", ["a".repeat(64)]);

  const matchQuery = database.calls.find(({ sql }) =>
    sql.includes("FROM app.contact_name_tokens token")
  );
  assert.ok(matchQuery);
  assert.doesNotMatch(matchQuery.sql, /contact_discoverable/u);
});

test("profile responses report the always-on contact-matching contract", async () => {
  const database = new ContactDatabase();
  const repository = new FiveQRepository(database, repositoryConfig);

  await repository.getMe("cognito-subject");

  const profileRead = database.calls.find(({ sql }) =>
    sql.includes("'contactNameDiscoverable', true") && sql.includes("p.cognito_sub")
  );
  assert.ok(profileRead);
  assert.match(profileRead.sql, /'contactNameDiscoverable', true/u);
});
