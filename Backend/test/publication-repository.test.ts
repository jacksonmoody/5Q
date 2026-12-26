import assert from "node:assert/strict";
import test from "node:test";
import type { ChapterManifest } from "../src/contracts.js";
import { PublicationRepository } from "../src/db/publication-repository.js";
import { deterministicReelId } from "../src/ids.js";
import type {
  Database,
  DatabaseTransaction,
  QueryOptions,
  SqlParameters,
} from "../src/db/data-api.js";
import { DomainError, ValidationClaimBusyError } from "../src/errors.js";
import { stableRequestHash } from "../src/security.js";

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

const creatorId = "11111111-1111-4111-8111-111111111111";
const attemptId = "22222222-2222-4222-8222-222222222222";
const questionId = "33333333-3333-4333-8333-333333333333";
const eventId = "44444444-4444-4444-8444-444444444444";
const future = "2099-01-01T00:00:00.000Z";
const chapter: ChapterManifest = {
  position: 1,
  questionId,
  titleCardDurationMs: 2_500,
  answerDurationMs: 5_000,
  transitionDurationMs: 0,
  totalDurationMs: 7_500,
  theme: "light",
  transition: "cut",
  transitionAccentColor: { red: 43, green: 120, blue: 183 },
  coverFrameMs: 1_000,
};
const waitingAttempt = {
  id: attemptId,
  state: "waitingForUpload",
  chapters: [chapter],
  leaseExpiresAt: future,
  expectedByteLength: null,
  checksumSha256: null,
  reelId: null,
  errorCode: null,
  createdAt: "2026-01-01T00:00:00.000Z",
  updatedAt: "2026-01-01T00:00:00.000Z",
};
const config = {
  publishLeaseSeconds: 1_800,
  uploadLeaseSeconds: 7_200,
  validationClaimLeaseSeconds: 90,
  maxReelBytes: 500 * 1_024 * 1_024,
  maxUserPublishedBytes: 1_024 * 1_024 * 1_024,
  maxAccountPublishedBytes: 25 * 1_024 * 1_024 * 1_024,
};

test("a pre-update iOS manifest replays after normalization but other edits still conflict", async () => {
  const id = "ad1ce717-c996-4cd7-bc05-5061f625da4c";
  const original = { chapters: [{ ...chapter, questionId: id.toUpperCase() }] };
  const database = new ScriptedDatabase((sql) => {
    if (sql.includes("FROM app.profiles")) return [{ id: creatorId }];
    if (sql.includes("pg_advisory_xact_lock")) return [];
    if (sql.includes("request_hash")) {
      return [{ id: attemptId, requestHash: stableRequestHash(original), manifest: original }];
    }
    if (sql.includes('AS "attempt"')) return [{ attempt: { ...waitingAttempt, ...original } }];
    throw new Error(`Unexpected SQL in test: ${sql}`);
  });
  const repository = new PublicationRepository(database, config);
  const normalized = { ...chapter, questionId: id };
  const result = await repository.createAttempt("subject", { chapters: [normalized] }, "attempt-key");
  assert.equal(result.id, attemptId);
  assert.equal(result.chapters[0]?.questionId, id);
  assert.equal("endCardDurationMs" in result, false);
  await assert.rejects(
    repository.createAttempt("subject", {
      chapters: [normalized], endCardDurationMs: 2_000,
    }, "attempt-key"),
    (error) => error instanceof DomainError && error.code === "idempotency_conflict",
  );
  await assert.rejects(
    repository.createAttempt("subject", {
      chapters: [{ ...normalized, coverFrameMs: 2_000 }],
    }, "attempt-key"),
    (error) => error instanceof DomainError && error.code === "idempotency_conflict",
  );
});

test("part signing requires an active owner and a live waiting attempt within budget", async () => {
  const database = new ScriptedDatabase((sql, parameters) => {
    assert.match(sql, /p\.id = a\.creator_id/u);
    assert.match(sql, /p\.cognito_sub = :subject AND p\.account_state = 'active'/u);
    assert.match(sql, /a\.state = 'waitingForUpload' AND a\.lease_expires_at > now\(\)/u);
    assert.equal(parameters["attemptId"], attemptId);
    assert.equal(parameters["partEnd"], 1_048_576 + 123);
    return parameters["subject"] === "owner" ? [{ id: attemptId }] : [];
  });
  const repository = new PublicationRepository(database, config);
  const part = { index: 1, byteLength: 123, checksumSha256: "a".repeat(64) };
  await repository.authorizePart("owner", attemptId, part);
  await assert.rejects(repository.authorizePart("other", attemptId, part), {
    code: "publish_attempt_not_waiting",
  });
  await assert.rejects(repository.authorizePart("owner", attemptId, { ...part, index: 126 }), {
    code: "reel_too_large",
  });
});

test("a completed part manifest and a fallback full upload cannot compete for validation", async () => {
  const key = `incoming/${attemptId}/upload.mp4`;
  const database = new ScriptedDatabase((sql, parameters) => {
    if (sql.includes("INSERT INTO app.media_event_dedup")) {
      assert.equal(parameters["objectKey"], key + ".parts");
      return [{ id: eventId }];
    }
    if (sql.includes("FROM app.publish_attempts")) {
      assert.equal(parameters["objectKey"], key);
      return [{ state: "validating", incomingObjectVersion: "legacy-version" }];
    }
    assert.match(sql, /other_source_claimed/u);
    return [];
  });
  const repository = new PublicationRepository(database, config);
  assert.equal(await repository.claimValidationEvent({
    bucketName: "fiveq-test-media",
    objectKey: key + ".parts",
    objectVersion: "manifest-version",
    sequencer: "001",
  }), null);
});

test("an unexpired validation claim is exclusive and asks Lambda to retry", async () => {
  const database = new ScriptedDatabase((sql) => {
    if (sql.includes("INSERT INTO app.media_event_dedup")) return [];
    if (sql.includes("SELECT id::text AS \"id\", outcome")) {
      return [{ id: eventId, outcome: "processing" }];
    }
    if (sql.includes("claim_count = claim_count + 1")) return [];
    throw new Error(`Unexpected SQL in test: ${sql}`);
  });
  const repository = new PublicationRepository(database, config);

  await assert.rejects(
    repository.claimValidationEvent({
      bucketName: "fiveq-test-media",
      objectKey: `incoming/${attemptId}/upload.mp4`,
      objectVersion: "version-1",
      sequencer: "001",
    }),
    ValidationClaimBusyError,
  );
});

test("an expired validation claim is atomically reacquired with a new token", async () => {
  const database = new ScriptedDatabase((sql, parameters) => {
    if (sql.includes("INSERT INTO app.media_event_dedup")) return [];
    if (sql.includes("SELECT id::text AS \"id\", outcome")) {
      return [{ id: eventId, outcome: "processing" }];
    }
    if (sql.includes("claim_count = claim_count + 1")) return [{ id: eventId }];
    if (sql.includes("FROM app.publish_attempts") && sql.includes("incoming_key")) {
      return [{
        id: attemptId,
        creatorId,
        manifest: JSON.stringify({ chapters: [chapter], endCardDurationMs: 2_000 }),
        expectedByteLength: 123,
        checksumSha256: "a".repeat(64),
        incomingKey: `incoming/${attemptId}/upload.mp4`,
        leaseExpiresAt: future,
        state: "waitingForUpload",
      }];
    }
    if (sql.includes("RETURNING lease_expires_at")) {
      return [{ leaseExpiresAt: future }];
    }
    if (sql.includes("UPDATE app.media_event_dedup SET publish_attempt_id")) {
      assert.equal(typeof parameters["claimToken"], "string");
    }
    return [];
  });
  const repository = new PublicationRepository(database, config);

  const claimed = await repository.claimValidationEvent({
    bucketName: "fiveq-test-media",
    objectKey: `incoming/${attemptId}/upload.mp4`,
    objectVersion: "version-1",
    sequencer: "001",
  });

  assert.ok(claimed);
  assert.equal(claimed.manifest.endCardDurationMs, 2_000);
  assert.match(claimed.claimToken, /^[0-9a-f-]{36}$/u);
  const reclaim = database.calls.find(({ sql }) =>
    sql.includes("claim_count = claim_count + 1")
  );
  assert.equal(reclaim?.parameters["claimLeaseSeconds"], 90);
});

test("retry is replay-safe when the active attempt still owns every reservation", async () => {
  const database = new ScriptedDatabase((sql) => {
    if (sql.includes("FROM app.profiles")) return [{ id: creatorId }];
    if (sql.includes("AS \"attempt\"")) {
      return [{ attempt: JSON.stringify(waitingAttempt) }];
    }
    if (sql.includes("FROM app.questions")) {
      return [{
        id: questionId,
        state: "pending",
        reservedByAttemptId: attemptId,
        reservedUntil: future,
      }];
    }
    throw new Error(`Unexpected SQL in test: ${sql}`);
  });
  const repository = new PublicationRepository(database, config);

  const result = await repository.retryAttempt("cognito-subject", attemptId);

  assert.equal(result.state, "waitingForUpload");
  assert.equal(database.calls.some(({ sql }) => sql.includes("UPDATE app.publish_attempts SET")), false);
});

test("the first failed-attempt retry rotates to a fresh first-write-only incoming key", async () => {
  const failedAttempt = {
    ...waitingAttempt,
    state: "failed",
    expectedByteLength: 123,
    checksumSha256: "a".repeat(64),
    errorCode: "transient_validator_failure",
  };
  const recoveredAttempt = {
    ...failedAttempt,
    state: "waitingForUpload",
    errorCode: null,
  };
  const database = new ScriptedDatabase((sql) => {
    if (sql.includes("FROM app.profiles")) return [{ id: creatorId }];
    if (sql.includes("AS \"attempt\"")) {
      const readCount = database.calls.filter(({ sql: call }) =>
        call.includes("AS \"attempt\"")
      ).length;
      return [{ attempt: JSON.stringify(readCount > 1 ? recoveredAttempt : failedAttempt) }];
    }
    if (sql.includes("FROM app.questions")) {
      return [{
        id: questionId,
        state: "pending",
        reservedByAttemptId: null,
        reservedUntil: null,
      }];
    }
    if (sql.includes("COALESCE(sum(byte_length)")) {
      return [{ userBytes: 0, accountBytes: 0 }];
    }
    return [];
  });
  const repository = new PublicationRepository(database, config);

  await repository.retryAttempt("cognito-subject", attemptId);

  const rotation = database.calls.find(({ sql }) =>
    sql.includes("incoming_key = NULLIF(:retryIncomingKey, '')")
  );
  assert.ok(rotation);
  assert.match(
    String(rotation.parameters["retryIncomingKey"]),
    new RegExp(`^incoming/${attemptId}/[0-9a-f-]{36}\\.mp4$`, "u"),
  );
});

test("freezing an upload atomically switches the attempt and questions to the upload lease", async () => {
  const frozenAttempt = {
    ...waitingAttempt,
    expectedByteLength: 123,
    checksumSha256: "a".repeat(64),
  };
  const database = new ScriptedDatabase((sql) => {
    if (sql.includes("FROM app.profiles")) return [{ id: creatorId }];
    if (sql.includes("AS \"attempt\"")) {
      const finalRead = database.calls.filter(({ sql: call }) => call.includes("AS \"attempt\"")).length > 1;
      return [{ attempt: JSON.stringify(finalRead ? frozenAttempt : waitingAttempt) }];
    }
    if (sql.includes("fiveq-media-quota")) return [{ locked: true }];
    if (sql.includes("COALESCE(sum(byte_length)")) {
      return [{ userBytes: 0, accountBytes: 0 }];
    }
    if (sql.includes("RETURNING id::text AS \"id\"")) return [{ id: questionId }];
    return [];
  });
  const repository = new PublicationRepository(database, config);

  await repository.freezeUpload("cognito-subject", attemptId, {
    byteLength: 123,
    checksumSha256: "a".repeat(64),
  });

  const leaseWrites = database.calls.filter(({ sql }) =>
    sql.includes("lease_expires_at = now()") || sql.includes("reserved_until = now()")
  );
  assert.equal(leaseWrites.length, 2);
  assert.ok(leaseWrites.every(({ parameters }) => parameters["leaseSeconds"] === 7_200));
});

test("renewing a frozen upload uses the upload lease and never shortens it", async () => {
  const frozenAttempt = {
    ...waitingAttempt,
    expectedByteLength: 123,
    checksumSha256: "a".repeat(64),
  };
  const database = new ScriptedDatabase((sql) => {
    if (sql.includes("FROM app.profiles")) return [{ id: creatorId }];
    if (sql.includes("AS \"attempt\"")) {
      return [{ attempt: JSON.stringify(frozenAttempt) }];
    }
    if (sql.includes("RETURNING id::text AS \"id\"")) return [{ id: questionId }];
    return [];
  });
  const repository = new PublicationRepository(database, config);

  await repository.renewAttempt("cognito-subject", attemptId);

  const leaseWrites = database.calls.filter(({ sql }) => sql.includes("GREATEST("));
  assert.equal(leaseWrites.length, 2);
  assert.ok(leaseWrites.every(({ parameters }) => parameters["leaseSeconds"] === 7_200));
});

test("publication includes the end card in reel duration and preserves question timing and push recipients", async () => {
  const askerId = "55555555-5555-4555-8555-555555555555";
  const claimToken = "66666666-6666-4666-8666-666666666666";
  const database = new ScriptedDatabase((sql) => {
    if (sql.includes("app.notifications")) {
      throw new Error("publication must not write durable Activity rows");
    }
    if (sql.includes("FROM app.media_event_dedup") && sql.includes("claim_token")) {
      return [{ id: eventId }];
    }
    if (sql.includes("FROM app.publish_attempts") && sql.includes("FOR UPDATE")) {
      return [{ state: "validating", leaseExpiresAt: future, reelId: null }];
    }
    if (sql.includes("FROM app.questions q") && sql.includes("asker.handle")) {
      return [{
        id: questionId,
        text: "Question?",
        askerId,
        askerHandle: "asker",
        askerDisplayName: "Asker",
        askerAvatarUrl: null,
        state: "pending",
        reservedByAttemptId: attemptId,
      }];
    }
    if (sql.includes("state = 'answered'") && sql.includes("RETURNING id::text")) {
      return [{ id: questionId }];
    }
    return [];
  });
  const repository = new PublicationRepository(database, config);

  const published = await repository.publishValidatedMedia(eventId, {
    eventId,
    claimToken,
    id: attemptId,
    creatorId,
    manifest: { chapters: [chapter], endCardDurationMs: 2_000 },
    expectedByteLength: 123,
    checksumSha256: "a".repeat(64),
    incomingKey: `incoming/${attemptId}/upload.mp4`,
    leaseExpiresAt: future,
  }, {
    objectVersion: "incoming-version",
    publishedObjectVersion: "published-version",
    publishedKey: `published/${attemptId}/media.mp4`,
    byteLength: 123,
    checksumSha256: "a".repeat(64),
    width: 1_080,
    height: 1_920,
    durationMs: 9_533,
    coverFrameMs: 3_500,
  });

  assert.deepEqual(published, {
    reelId: deterministicReelId(attemptId),
    pushRecipientIds: [askerId],
  });
  assert.equal(
    database.calls.some(({ sql }) => sql.includes("app.notifications")),
    false,
  );
  const asset = database.calls.find(({ sql }) => sql.includes("INSERT INTO app.media_assets"));
  const reel = database.calls.find(({ sql }) => sql.includes("INSERT INTO app.reels"));
  assert.equal(asset?.parameters["durationMs"], 9_533);
  assert.equal(reel?.parameters["durationMs"], 9_500);
  assert.equal(reel?.parameters["coverFrameMs"], 3_500);
  const chapterInserts = database.calls.filter(({ sql }) =>
    sql.includes("INSERT INTO app.reel_chapters")
  );
  assert.equal(chapterInserts.length, 1);
  const [chapterInsert] = chapterInserts;
  assert.ok(chapterInsert);
  assert.equal(chapterInsert.parameters["timelineStartMs"], 0);
  assert.equal(chapterInsert.parameters["totalDurationMs"], 7_500);
  assert.equal(chapterInsert.parameters["coverFrameMs"], 1_000);
  assert.match(chapterInsert.sql, /transition_accent_red/u);
  assert.match(chapterInsert.sql, /transition_accent_green/u);
  assert.match(chapterInsert.sql, /transition_accent_blue/u);
  assert.equal(chapterInsert.parameters["transitionAccentRed"], 43);
  assert.equal(chapterInsert.parameters["transitionAccentGreen"], 120);
  assert.equal(chapterInsert.parameters["transitionAccentBlue"], 183);
});
