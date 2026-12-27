import assert from "node:assert/strict";
import test from "node:test";
import type { APIGatewayProxyEventV2 } from "aws-lambda";
import {
  apiErrorSchema,
  commentSchema,
  createAvatarUploadResponseSchema,
  deviceInstallationResponseSchema,
  healthResponseSchema,
  likeResponseSchema,
  profileSchema,
  questionSchema,
  shareResponseSchema,
  viewResponseSchema,
  type UpsertProfileRequest,
} from "../src/contracts.js";
import {
  handleRequest,
  type HandlerDependencies,
} from "../src/handler.js";
import { DomainError } from "../src/errors.js";
import { contactLookupToken, contactNameHash } from "../src/security.js";

function event(routeKey: string): APIGatewayProxyEventV2 {
  return {
    routeKey,
    requestContext: { requestId: "request-123" },
  } as unknown as APIGatewayProxyEventV2;
}

function authenticatedEvent(
  routeKey: string,
  value: Record<string, unknown>,
): APIGatewayProxyEventV2 {
  return {
    routeKey,
    body: JSON.stringify(value),
    headers: {},
    isBase64Encoded: false,
    requestContext: {
      requestId: "request-123",
      authorizer: { jwt: { claims: { sub: "cognito-subject" } } },
    },
  } as unknown as APIGatewayProxyEventV2;
}

function engagementEvent(
  routeKey: string,
  reelId: string,
  value: Record<string, unknown> = {},
  key?: string,
): APIGatewayProxyEventV2 {
  const base = authenticatedEvent(routeKey, value);
  return {
    ...base,
    pathParameters: { id: reelId },
    headers: key === undefined ? {} : { "Idempotency-Key": key },
  };
}

test("health returns the versioned service contract", async () => {
  const response = await handleRequest(event("GET /v1/health"));
  assert.equal(response.statusCode, 200);
  assert.deepEqual(
    healthResponseSchema.parse(JSON.parse(response.body ?? "{}")),
    { status: "ok", service: "fiveq-api", version: "v1" },
  );
  assert.equal(response.headers?.["x-request-id"], "request-123");
});

test("a publish request over ten minutes explains the total budget before reserving questions", async () => {
  const request = authenticatedEvent("POST /v1/reel-publish-attempts", {
    chapters: [{
      questionId: "11111111-1111-4111-8111-111111111111", position: 1,
      titleCardDurationMs: 2_500, answerDurationMs: 595_501, transitionDurationMs: 0,
      totalDurationMs: 598_001, transition: "cut", theme: "light",
      transitionAccentColor: { red: 0, green: 0, blue: 0 }, coverFrameMs: 0,
    }],
    endCardDurationMs: 2_000,
  });
  request.headers["Idempotency-Key"] = "duration-test";
  const response = await handleRequest(request, { publication: {} } as HandlerDependencies);
  assert.equal(response.statusCode, 422);
  const { error } = apiErrorSchema.parse(JSON.parse(response.body ?? "{}"));
  assert.equal(error.code, "validation_failed");
  assert.match(error.message, /10 minutes.*5Q ending/u);
  assert.deepEqual(error.fieldErrors["chapters"], [error.message]);
});

test("part signing uses the authenticated attempt, never a supplied key", async () => {
  const id = "ad1ce717-c996-4cd7-bc05-5061f625da4c";
  const part = { index: 1, byteLength: 123, checksumSha256: "a".repeat(64) };
  const route = "POST /v1/reel-publish-attempts/{id}/parts";
  let authorized = false;
  const dependencies = {
    publication: {
      authorizePart: async (subject: string, attempt: string, input: unknown) => {
        assert.equal(subject, "cognito-subject");
        assert.equal(attempt, id);
        assert.deepEqual(input, part);
        authorized = true;
      },
    },
    uploadSigner: {
      sign: async (key: string) => {
        assert.ok(authorized);
        assert.equal(key, `incoming/${id}/parts/1-${part.checksumSha256}.part`);
        return { method: "PUT" };
      },
    },
  } as unknown as HandlerDependencies;
  const response = await handleRequest(engagementEvent(route, id.toUpperCase(), {
    ...part, key: "published/other.mp4",
  }), dependencies);
  assert.equal(response.statusCode, 200);
  assert.deepEqual(JSON.parse(response.body!), { upload: { method: "PUT" } });
});

test("only a complete, frozen render wakes validation, including after a lost response", async () => {
  const id = "ad1ce717-c996-4cd7-bc05-5061f625da4c";
  const route = "POST /v1/reel-publish-attempts/{id}/complete";
  const file = { byteLength: 123, checksumSha256: "a".repeat(64) };
  const request = { ...file, parts: [{ ...file, index: 0 }] };
  const attempt = { id, state: "waitingForUpload", expectedByteLength: 123, checksumSha256: file.checksumSha256 };
  let frozen = false;
  let written = 0;
  const dependencies = {
    publication: {
      freezeUpload: async (subject: string, attemptId: string, input: unknown) => {
        assert.equal(subject, "cognito-subject");
        assert.equal(attemptId, id);
        if (frozen) throw new DomainError(409, "publish_attempt_not_waiting", "Already validating");
        assert.deepEqual(input, request);
        frozen = true;
        return { attempt, incomingKey: "incoming/attempt/frozen.mp4" };
      },
      getAttempt: async () => ({ ...attempt, state: "validating" }),
    },
    uploadSigner: {
      complete: async (key: string, body: unknown) => {
        assert.ok(frozen);
        assert.equal(key, "incoming/attempt/frozen.mp4");
        assert.deepEqual(body, request);
        written += 1;
      },
    },
  } as unknown as HandlerDependencies;
  const call = (fields = {}) => handleRequest(engagementEvent(route, id, { ...request, ...fields }), dependencies);
  assert.equal((await call({ byteLength: 124 })).statusCode, 422);
  assert.equal(frozen, false);
  assert.deepEqual(JSON.parse((await call()).body!), { attempt });
  assert.equal(JSON.parse((await call()).body!).attempt.state, "validating");
  assert.equal((await call({ checksumSha256: "b".repeat(64) })).statusCode, 409);
  assert.equal(written, 1);
});

test("iOS reel IDs retain the published object's exact case through playback and retry", async () => {
  const id = "ad1ce717-c996-4cd7-bc05-5061f625da4c";
  const mediaUrl = `https://media.example.com/published/${id}/sample.mp4`;
  const captures: string[] = [];
  const dependencies = {
    feed: {
      playbackMedia: async (_subject: string, reelId: string) => {
        captures.push(reelId);
        return { mediaUrl };
      },
    },
    playbackSigner: {
      cookiesFor: async (reelId: string) => {
        captures.push(reelId);
        return { cookies: [{ path: `/published/${reelId}/` }] };
      },
    },
    publication: {
      retryAttempt: async (_subject: string, attemptId: string) => {
        captures.push(attemptId);
        return { id: attemptId };
      },
    },
  } as unknown as HandlerDependencies;
  const playback = await handleRequest(authenticatedEvent(
    "POST /v1/media/playback-session", { reelId: id.toUpperCase() },
  ), dependencies);
  const retry = await handleRequest(engagementEvent(
    "POST /v1/reel-publish-attempts/{id}/retry", id.toUpperCase(),
  ), dependencies);

  assert.equal(playback.statusCode, 200);
  assert.equal(retry.statusCode, 200);
  assert.deepEqual(captures, [id, id, id]);
  const response = JSON.parse(playback.body ?? "{}");
  assert.equal(new URL(response.mediaUrl).pathname.startsWith(response.cookies[0].path), true);
});

test("an unavailable push application does not erase the prior installation or report success", async () => {
  let endpoint: string | null = null;
  const changes: string[] = [];
  const dependencies = {
    repository: {
      existingDeviceInstallation: async () => ({ environment: "production", endpointArn: "old" }),
      upsertDeviceInstallation: async (
        _subject: string, _deviceId: string, _environment: string, _tokenHash: string, arn: string,
      ) => {
        changes.push(`save:${arn}`);
        return [];
      },
    },
    deviceRegistrar: {
      register: async (_token: string, _environment: string, existing: string | null) => {
        assert.equal(existing, null);
        return endpoint;
      },
      remove: async (arn: string) => { changes.push(`remove:${arn}`); },
    },
  } as unknown as HandlerDependencies;
  const event = authenticatedEvent("PUT /v1/device-installations", {
    deviceId: "test-device", deviceToken: "a".repeat(64), environment: "sandbox",
  });
  for (endpoint of [null, "new"]) {
    const response = await handleRequest(event, dependencies);
    assert.equal(response.statusCode, 200);
    assert.deepEqual(deviceInstallationResponseSchema.parse(JSON.parse(response.body ?? "{}")), {
      deviceId: "test-device", registered: endpoint !== null,
    });
    assert.deepEqual(changes, endpoint === null ? [] : ["save:new", "remove:old"]);
  }
});

test("unknown routes return the shared error envelope", async () => {
  const response = await handleRequest(event("GET /v1/unknown"));
  assert.equal(response.statusCode, 404);
  const body = apiErrorSchema.parse(JSON.parse(response.body ?? "{}"));
  assert.equal(body.error.code, "route_not_found");
  assert.equal(body.error.requestId, "request-123");
});

function savedProfile(request: UpsertProfileRequest, retiredAvatarUrl: string | null = null) {
  return {
    retiredAvatarUrl,
    profile: {
      id: "11111111-1111-4111-8111-111111111111",
      handle: request.handle,
      displayName: request.displayName,
      avatarUrl: request.avatarUrl ?? null,
      bio: null,
      contactNameDiscoverable: true,
      isFollowedByViewer: false,
      followerCount: 0,
      followingCount: 0,
      createdAt: "2026-07-14T00:00:00.000Z",
    },
  };
}

test("profile upserts always derive a contact token despite a false legacy flag", async () => {
  let captured: {
    subject: string;
    request: UpsertProfileRequest;
    lookupToken: string;
  } | undefined;
  const dependencies = {
    contactPepper: async () => "test-contact-pepper",
    repository: {
      upsertProfile: async (
        subject: string,
        request: UpsertProfileRequest,
        lookupToken: string,
      ) => {
        captured = { subject, request, lookupToken };
        return savedProfile(request);
      },
    },
  } as unknown as HandlerDependencies;

  const response = await handleRequest(authenticatedEvent("PUT /v1/me", {
    handle: "contact_friend",
    displayName: "Contact Friend",
    contactNameDiscoverable: false,
  }), dependencies);

  assert.equal(response.statusCode, 200);
  assert.deepEqual(
    profileSchema.parse(JSON.parse(response.body ?? "{}")),
    {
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
  );
  assert.equal(captured?.subject, "cognito-subject");
  assert.equal(captured?.request.contactNameDiscoverable, false);
  assert.equal(
    captured?.lookupToken,
    contactLookupToken(
      contactNameHash("Contact Friend"),
      "test-contact-pepper",
    ),
  );
});

test("profile upserts accept an omitted legacy discoverability flag", async () => {
  let capturedRequest: UpsertProfileRequest | undefined;
  const dependencies = {
    contactPepper: async () => "test-contact-pepper",
    repository: {
      upsertProfile: async (
        _subject: string,
        request: UpsertProfileRequest,
        _lookupToken: string,
      ) => {
        capturedRequest = request;
        return savedProfile(request);
      },
    },
  } as unknown as HandlerDependencies;

  const response = await handleRequest(authenticatedEvent("PUT /v1/me", {
    handle: "contact_friend",
    displayName: "Contact Friend",
  }), dependencies);

  assert.equal(response.statusCode, 200);
  assert.equal(capturedRequest?.contactNameDiscoverable, true);
});

test("profile-picture upload creation is authenticated and account-scoped", async () => {
  let capturedSubject: string | undefined;
  const checksumSha256 = "c".repeat(64);
  const dependencies = {
    repository: {
      avatarState: async (subject: string) => {
        assert.equal(subject, "cognito-subject");
        return { avatarUrl: null, revision: "new" };
      },
    },
    avatarStore: {
      sign: async (subject: string, _request: unknown, revision: string) => {
        assert.equal(revision, "new");
        capturedSubject = subject;
        return {
          avatarUrl: `https://media.example.com/avatars/account/profile.jpg?v=${checksumSha256}`,
          upload: {
            url: "https://fiveq-test-media.s3.us-east-1.amazonaws.com/avatar",
            method: "PUT",
            expiresAt: "2026-07-14T00:10:00.000Z",
            requiredHeaders: {
              "content-length": "512",
              "content-type": "image/jpeg",
              "x-amz-checksum-sha256": "test-checksum",
              "x-amz-server-side-encryption": "AES256",
            },
          },
        };
      },
    },
  } as unknown as HandlerDependencies;

  const response = await handleRequest(authenticatedEvent("POST /v1/me/avatar-upload", {
    byteLength: 512,
    checksumSha256,
  }), dependencies);

  assert.equal(response.statusCode, 200);
  createAvatarUploadResponseSchema.parse(JSON.parse(response.body ?? "{}"));
  assert.equal(capturedSubject, "cognito-subject");
});

test("profile updates reject profile-picture URLs not issued for the account", async () => {
  const dependencies = {
    avatarStore: { owns: () => false },
  } as unknown as HandlerDependencies;

  const response = await handleRequest(authenticatedEvent("PUT /v1/me", {
    handle: "contact_friend",
    displayName: "Contact Friend",
    avatarUrl: "https://untrusted.example/avatar.jpg",
  }), dependencies);

  assert.equal(response.statusCode, 422);
  const responseBody = apiErrorSchema.parse(JSON.parse(response.body ?? "{}"));
  assert.equal(responseBody.error.code, "invalid_avatar_url");
  assert.deepEqual(responseBody.error.fieldErrors["avatarUrl"], [
    "Request a new profile-picture upload before saving.",
  ]);
});

test("explicit profile-picture removal clears storage after saving the profile", async () => {
  const previous = "https://media.example.com/avatars/account/profile.jpg?v=" + "b".repeat(64);
  const removals: string[][] = [];
  const dependencies = {
    contactPepper: async () => "test-contact-pepper",
    avatarStore: {
      remove: async (subject: string, url: string) => {
        removals.push([subject, url]);
        throw new Error("Storage unavailable after commit");
      },
    },
    repository: {
      upsertProfile: async (
        _subject: string,
        request: UpsertProfileRequest,
      ) => savedProfile(request, previous),
    },
  } as unknown as HandlerDependencies;

  const response = await handleRequest(authenticatedEvent("PUT /v1/me", {
    handle: "contact_friend",
    displayName: "Contact Friend",
    removeAvatar: true,
  }), dependencies);

  assert.equal(response.statusCode, 200);
  assert.deepEqual(removals, [["cognito-subject", previous]]);
});

function pushFixture(recipientId: string, actorId: string) {
  const pushed: string[] = [];
  return {
    pushed,
    pushEndpointsForProfiles: async (ids: readonly string[], actor: string) => {
      assert.deepEqual(ids, [recipientId]);
      assert.equal(actor, actorId);
      return { endpointArns: ["endpoint"], actorDisplayName: "Jackson Moody" };
    },
    pushNotifier: {
      publish: async (endpoints: string[], type: string, link: string, name: string) => {
        assert.deepEqual(endpoints, ["endpoint"]);
        assert.equal(name, "Jackson Moody");
        pushed.push(`${type}:${link}`);
      },
    },
  };
}

test("new questions retain their targeted push while idempotent replays do not", async () => {
  const question = {
    id: "11111111-1111-4111-8111-111111111111",
    asker: {
      id: "22222222-2222-4222-8222-222222222222",
      handle: "asker",
      displayName: "Asker",
      avatarUrl: null,
    },
    recipient: {
      id: "33333333-3333-4333-8333-333333333333",
      handle: "recipient",
      displayName: "Recipient",
      avatarUrl: null,
    },
    text: "What should I answer?",
    state: "pending",
    sourceChapterId: null,
    reservedUntil: null,
    createdAt: "2026-07-15T12:00:00.000Z",
    updatedAt: "2026-07-15T12:00:00.000Z",
  } as const;
  let isReplay = false;
  const { pushed, pushNotifier, pushEndpointsForProfiles } =
    pushFixture(question.recipient.id, question.asker.id);
  const dependencies = {
    repository: {
      createQuestion: async () => ({ question, pushRequired: !isReplay }),
      pushEndpointsForProfiles,
    },
    pushNotifier,
  } as unknown as HandlerDependencies;
  const request = authenticatedEvent("POST /v1/questions", {
    recipientId: question.recipient.id,
    text: question.text,
  });
  request.headers = { "Idempotency-Key": "question-key-123" };

  const created = await handleRequest(request, dependencies);
  isReplay = true;
  const replayed = await handleRequest(request, dependencies);

  assert.deepEqual(questionSchema.parse(JSON.parse(created.body ?? "{}")), question);
  assert.deepEqual(questionSchema.parse(JSON.parse(replayed.body ?? "{}")), question);
  assert.deepEqual(pushed, [
    `questionReceived:fiveq://questions/${question.id}`,
  ]);
});

test("answerable questions replace the retired Inbox, Activity, and withdrawal routes", async () => {
  let captured: { cursor: string | undefined; limit: number } | undefined;
  const dependencies = {
    repository: {
      answerableQuestions: async (
        _subject: string,
        cursor: string | undefined,
        limit: number,
      ) => {
        captured = { cursor, limit };
        return { items: [], nextCursor: null };
      },
    },
  } as unknown as HandlerDependencies;
  const request = authenticatedEvent("GET /v1/questions/answerable", {});
  request.queryStringParameters = { cursor: "next-page", limit: "5" };

  const response = await handleRequest(request, dependencies);

  assert.equal(response.statusCode, 200);
  assert.deepEqual(captured, { cursor: "next-page", limit: 5 });
  for (const retiredRoute of [
    "GET /v1/questions/inbox",
    "POST /v1/questions/{id}/withdraw",
    "GET /v1/notifications",
  ]) {
    const retired = await handleRequest(event(retiredRoute));
    assert.equal(retired.statusCode, 404);
  }
});

test("a new follow pushes the follower profile while a replay does not", async () => {
  const followedId = "11111111-1111-4111-8111-111111111111";
  const followerId = "22222222-2222-4222-8222-222222222222";
  let isReplay = false;
  const { pushed, pushNotifier, pushEndpointsForProfiles } = pushFixture(followedId, followerId);
  const dependencies = {
    repository: {
      setFollowing: async () => ({
        profileId: followedId,
        following: true,
        pushActorId: isReplay ? null : followerId,
      }),
      pushEndpointsForProfiles,
    },
    pushNotifier,
  } as unknown as HandlerDependencies;
  const request = engagementEvent("PUT /v1/profiles/{id}/follow", followedId);

  const created = await handleRequest(request, dependencies);
  isReplay = true;
  const replayed = await handleRequest(request, dependencies);

  assert.deepEqual(JSON.parse(created.body ?? "{}"), {
    profileId: followedId,
    following: true,
  });
  assert.deepEqual(JSON.parse(replayed.body ?? "{}"), {
    profileId: followedId,
    following: true,
  });
  assert.deepEqual(pushed, [`follow:fiveq://profiles/${followerId}`]);
});

test("profile relationship routes are profile-scoped and paginated", async () => {
  const profileId = "11111111-1111-4111-8111-111111111111";
  const captured: Array<{
    relationship: "followers" | "following";
    subject: string;
    profileId: string;
    cursor: string | undefined;
    limit: number;
  }> = [];
  const dependencies = {
    repository: {
      followersForProfile: async (
        subject: string,
        id: string,
        cursor: string | undefined,
        limit: number,
      ) => {
        captured.push({ relationship: "followers", subject, profileId: id, cursor, limit });
        return { items: [], nextCursor: null };
      },
      followingForProfile: async (
        subject: string,
        id: string,
        cursor: string | undefined,
        limit: number,
      ) => {
        captured.push({ relationship: "following", subject, profileId: id, cursor, limit });
        return { items: [], nextCursor: null };
      },
    },
  } as unknown as HandlerDependencies;
  const followers = engagementEvent("GET /v1/profiles/{id}/followers", profileId);
  followers.queryStringParameters = { cursor: "followers-page", limit: "12" };
  const following = engagementEvent("GET /v1/profiles/{id}/following", profileId);
  following.queryStringParameters = { cursor: "following-page", limit: "8" };

  const followersResponse = await handleRequest(followers, dependencies);
  const followingResponse = await handleRequest(following, dependencies);

  assert.equal(followersResponse.statusCode, 200);
  assert.equal(followingResponse.statusCode, 200);
  assert.deepEqual(captured, [
    {
      relationship: "followers",
      subject: "cognito-subject",
      profileId,
      cursor: "followers-page",
      limit: 12,
    },
    {
      relationship: "following",
      subject: "cognito-subject",
      profileId,
      cursor: "following-page",
      limit: 8,
    },
  ]);
});

test("a newly created like pushes the reel author and keeps metadata private", async () => {
  const reelId = "11111111-1111-4111-8111-111111111111";
  const recipientId = "22222222-2222-4222-8222-222222222222";
  const actorId = "33333333-3333-4333-8333-333333333333";
  const { pushed, pushNotifier, pushEndpointsForProfiles } = pushFixture(recipientId, actorId);
  const dependencies = {
    repository: { pushEndpointsForProfiles },
    feed: {
      setLiked: async () => ({
        reelId,
        liked: true,
        likeCount: 4,
        pushRecipientId: recipientId,
        pushActorId: actorId,
      }),
    },
    pushNotifier,
  } as unknown as HandlerDependencies;

  const response = await handleRequest(
    engagementEvent("PUT /v1/reels/{id}/like", reelId),
    dependencies,
  );

  assert.equal(response.statusCode, 200);
  assert.deepEqual(JSON.parse(response.body ?? "{}"), likeResponseSchema.parse({
    reelId,
    liked: true,
    likeCount: 4,
  }));
  assert.deepEqual(pushed, [`like:fiveq://reels/${reelId}`]);
});

test("new comment creation forwards its idempotency key and pushes the reel author", async () => {
  const reelId = "11111111-1111-4111-8111-111111111111";
  const commentId = "22222222-2222-4222-8222-222222222222";
  const recipientId = "33333333-3333-4333-8333-333333333333";
  let capturedKey: string | undefined;
  let capturedText: string | undefined;
  const comment = {
    id: commentId,
    reelId,
    author: {
      id: "44444444-4444-4444-8444-444444444444",
      handle: "commenter",
      displayName: "Commenter",
      avatarUrl: null,
    },
    text: "A comment",
    createdAt: "2026-07-14T00:00:00.000Z",
  };
  const { pushed, pushNotifier, pushEndpointsForProfiles } =
    pushFixture(recipientId, comment.author.id);
  const dependencies = {
    repository: { pushEndpointsForProfiles },
    feed: {
      createComment: async (
        _subject: string,
        _reelId: string,
        request: { text: string },
        key: string,
      ) => {
        capturedText = request.text;
        capturedKey = key;
        return { comment, pushRecipientId: recipientId };
      },
    },
    pushNotifier,
  } as unknown as HandlerDependencies;

  const response = await handleRequest(
    engagementEvent(
      "POST /v1/reels/{id}/comments",
      reelId,
      { text: "  A comment  " },
      "comment-key-123",
    ),
    dependencies,
  );

  assert.equal(response.statusCode, 201);
  assert.deepEqual(commentSchema.parse(JSON.parse(response.body ?? "{}")), comment);
  assert.equal(capturedText, "A comment");
  assert.equal(capturedKey, "comment-key-123");
  assert.deepEqual(pushed, [`comment:fiveq://reels/${reelId}`]);
});

test("view and completed-share routes return count reconciliation contracts", async () => {
  const reelId = "11111111-1111-4111-8111-111111111111";
  let capturedShareKey: string | undefined;
  const dependencies = {
    feed: {
      recordView: async () => ({ reelId, uniqueViewCount: 8 }),
      recordShare: async (_subject: string, _reelId: string, key: string) => {
        capturedShareKey = key;
        return { reelId, shareCount: 3 };
      },
    },
  } as unknown as HandlerDependencies;

  const view = await handleRequest(
    engagementEvent("POST /v1/reels/{id}/views", reelId),
    dependencies,
  );
  const share = await handleRequest(
    engagementEvent(
      "POST /v1/reels/{id}/shares",
      reelId,
      {},
      "share-key-123",
    ),
    dependencies,
  );

  assert.deepEqual(viewResponseSchema.parse(JSON.parse(view.body ?? "{}")), {
    reelId,
    uniqueViewCount: 8,
  });
  assert.deepEqual(shareResponseSchema.parse(JSON.parse(share.body ?? "{}")), {
    reelId,
    shareCount: 3,
  });
  assert.equal(capturedShareKey, "share-key-123");
});

test("completed shares fail closed without an Idempotency-Key", async () => {
  const response = await handleRequest(
    engagementEvent(
      "POST /v1/reels/{id}/shares",
      "11111111-1111-4111-8111-111111111111",
    ),
    {
      feed: {
        recordShare: async () => {
          throw new Error("recordShare must not run without an idempotency key");
        },
      },
    } as unknown as HandlerDependencies,
  );

  assert.equal(response.statusCode, 400);
  assert.equal(
    apiErrorSchema.parse(JSON.parse(response.body ?? "{}")).error.code,
    "idempotency_key_required",
  );
});
