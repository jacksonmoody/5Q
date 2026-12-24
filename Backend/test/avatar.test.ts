import assert from "node:assert/strict";
import test from "node:test";
import type { APIGatewayProxyEventV2 } from "aws-lambda";
import { avatarUploadTarget, ownedAvatarKey } from "../src/avatar.js";
import type { Database, DatabaseTransaction, SqlParameters } from "../src/db/data-api.js";
import { FiveQRepository } from "../src/db/repository.js";
import { handleRequest, type HandlerDependencies } from "../src/handler.js";
import { sha256Hex } from "../src/security.js";

const subject = "avatar-owner";
const base = "https://media.example.com";
const id = "11111111-1111-4111-8111-111111111111";
const legacy = `${base}/avatars/${sha256Hex(subject)}/profile.jpg?v=${sha256Hex("old")}`;
type Row = Record<string, unknown>;

// Gate transaction progress on the actual lock statement to exercise two
// concurrent saves, including two first-time saves with no profile row.
class AvatarDatabase implements Database {
  private tail = Promise.resolve();
  private revision = 0;

  public constructor(public current: string | null | undefined) {}

  public async query<T extends Row>(sql: string): Promise<T[]> {
    assert.match(sql, /AS "revision"/u);
    return this.current === undefined ? [] : [{
      avatarUrl: this.current, revision: String(this.revision),
    }] as unknown as T[];
  }

  public async transaction<T>(work: (tx: DatabaseTransaction) => Promise<T>): Promise<T> {
    const gate = Promise.withResolvers<void>();
    let locked = false;
    let pending: string | null | undefined;
    try {
      const result = await work({
        query: async <R extends Row>(sql: string, params: SqlParameters = {}): Promise<R[]> => {
          if (sql.includes("pg_advisory_xact_lock")) {
            assert.equal(params["lockKey"], `profile:${subject}`);
            const prior = this.tail;
            this.tail = gate.promise;
            await prior;
            locked = true;
            return [];
          }
          assert.ok(locked);
          if (sql.includes('AS "revision"')) {
            assert.match(sql, /FOR UPDATE/u);
            return this.query<R>(sql);
          }
          if (sql.includes("INSERT INTO app.profiles")) {
            if (params["handle"] === "taken") {
              throw new Error("duplicate key value violates unique constraint");
            }
            pending = params["avatarUrl"] as string | null;
            return [{ id }] as unknown as R[];
          }
          if (sql.includes("app.contact_name_tokens")) return [];
          assert.match(sql, /AS "profile"/u);
          return [{ profile: {
            id, handle: "owner", displayName: "Owner", avatarUrl: pending, bio: null,
            contactNameDiscoverable: true, isFollowedByViewer: false,
            followerCount: 0, followingCount: 0, createdAt: "2026-07-14T00:00:00.000Z",
          } }] as unknown as R[];
        },
      });
      assert.notEqual(pending, undefined);
      this.current = pending;
      this.revision++;
      return result;
    } finally {
      gate.resolve();
    }
  }
}

function fixture(initial?: string) {
  const database = new AvatarDatabase(initial);
  const repository = new FiveQRepository(database, {
    mediaBaseUrl: base, maxReelBytes: 1, publishLeaseSeconds: 1,
    maxUserPublishedBytes: 1, maxAccountPublishedBytes: 1,
  });
  const objects = new Map<string, string>();
  const retired: string[] = [];
  const key = (url: string) => ownedAvatarKey(base, subject, url)!;
  if (initial) objects.set(key(initial), "old");
  const dependencies = {
    repository,
    contactPepper: async () => "test",
    avatarStore: {
      owns: (_owner: string, url: string) => key(url) !== undefined,
      remove: async (_owner: string, url: string) => { retired.push(url); },
    },
  } as unknown as HandlerDependencies;
  async function upload(bytes: string) {
    const { revision } = await repository.avatarState(subject);
    const target = avatarUploadTarget(base, subject, revision, sha256Hex(bytes));
    objects.set(target.key, bytes);
    return target.avatarUrl;
  }
  async function save(changes: Row) {
    const result = await handleRequest({
      routeKey: "PUT /v1/me",
      body: JSON.stringify({ handle: "owner", displayName: "Owner", ...changes }),
      requestContext: { requestId: "avatar", authorizer: { jwt: { claims: { sub: subject } } } },
    } as unknown as APIGatewayProxyEventV2, dependencies);
    const body = JSON.parse(result.body ?? "{}");
    return result.statusCode === 200 ? body.avatarUrl : body.error.code;
  }
  function finishCleanup() {
    for (const url of retired) objects.delete(key(url));
    return database.current && objects.get(key(database.current));
  }
  return { database, retired, upload, save, finishCleanup };
}

test("a failed handle change leaves the legacy picture intact until replacement commits", async () => {
  const app = fixture(legacy);
  assert.equal(await app.save({ avatarUrl: legacy }), legacy);
  const avatarUrl = await app.upload("new");
  assert.equal(await app.save({ handle: "taken", avatarUrl }), "handle_unavailable");
  assert.equal(app.database.current, legacy);
  assert.equal(app.finishCleanup(), "old");
  assert.deepEqual(app.retired, []);
  assert.equal(await app.upload("new"), avatarUrl);
  assert.equal(await app.save({ avatarUrl }), avatarUrl);
  assert.equal(await app.save({ avatarUrl }), avatarUrl);
  assert.equal(await app.save({ avatarUrl: legacy }), "stale_avatar_upload");
  const rejected = await app.upload("rejected");
  assert.equal(await app.save({ handle: "taken", avatarUrl: rejected }), "handle_unavailable");
  assert.equal(app.database.current, avatarUrl);
  assert.deepEqual(app.retired, [legacy]);
  assert.equal(app.finishCleanup(), "new");
});

test("concurrent first saves pick one picture and reject stale uploads after replacement", async () => {
  const app = fixture();
  const first = await app.upload("blue");
  const second = await app.upload("green");
  assert.deepEqual(await Promise.all([
    app.save({ avatarUrl: first }), app.save({ avatarUrl: second }),
  ]), [first, "stale_avatar_upload"]);
  assert.equal(await app.save({ bio: "Bio only" }), first);
  const next = await app.upload("green");
  assert.equal(await app.save({ avatarUrl: next }), next);
  assert.equal(await app.save({ avatarUrl: first }), "stale_avatar_upload");
  assert.deepEqual(app.retired, [first]);
  assert.equal(app.finishCleanup(), "green");
});

test("delayed replacement and removal cleanup cannot delete a re-upload of the same photo", async () => {
  const app = fixture();
  const old = await app.upload("blue");
  assert.equal(await app.save({ avatarUrl: old }), old);
  const next = await app.upload("green");
  assert.equal(await app.save({ avatarUrl: next }), next);
  assert.equal(await app.save({ removeAvatar: true }), null);
  assert.equal(await app.save({ removeAvatar: true }), null);
  assert.equal(await app.save({ avatarUrl: old }), "stale_avatar_upload");
  const fresh = await app.upload("blue");
  assert.notEqual(fresh, old);
  assert.equal(await app.save({ avatarUrl: fresh }), fresh);
  assert.deepEqual(app.retired, [old, next]);
  assert.equal(app.finishCleanup(), "blue");
});
