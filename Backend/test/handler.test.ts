import assert from "node:assert/strict";
import test from "node:test";
import type { APIGatewayProxyEventV2 } from "aws-lambda";
import {
  apiErrorSchema,
  commentSchema,
  createAvatarUploadResponseSchema,
  healthResponseSchema,
  likeResponseSchema,
  profileSchema,
  shareResponseSchema,
  viewResponseSchema,
  type UpsertProfileRequest,
} from "../src/contracts.js";
import {
  handleRequest,
  type HandlerDependencies,
} from "../src/handler.js";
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

test("unknown routes return the shared error envelope", async () => {
  const response = await handleRequest(event("GET /v1/unknown"));
  assert.equal(response.statusCode, 404);
  const body = apiErrorSchema.parse(JSON.parse(response.body ?? "{}"));
  assert.equal(body.error.code, "route_not_found");
  assert.equal(body.error.requestId, "request-123");
});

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
        return {
          id: "11111111-1111-4111-8111-111111111111",
          handle: request.handle,
          displayName: request.displayName,
          avatarUrl: null,
          bio: null,
          contactNameDiscoverable: true,
          isFollowedByViewer: false,
          followerCount: 0,
          followingCount: 0,
          createdAt: "2026-07-14T00:00:00.000Z",
        };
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
        return {
          id: "11111111-1111-4111-8111-111111111111",
          handle: request.handle,
          displayName: request.displayName,
          avatarUrl: null,
          bio: null,
          contactNameDiscoverable: true,
          isFollowedByViewer: false,
          followerCount: 0,
          followingCount: 0,
          createdAt: "2026-07-14T00:00:00.000Z",
        };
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
    avatarStore: {
      sign: async (subject: string) => {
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
  let removedSubject: string | undefined;
  const dependencies = {
    contactPepper: async () => "test-contact-pepper",
    avatarStore: {
      owns: () => true,
      remove: async (subject: string) => { removedSubject = subject; },
    },
    repository: {
      upsertProfile: async (
        _subject: string,
        request: UpsertProfileRequest,
      ) => ({
        id: "11111111-1111-4111-8111-111111111111",
        handle: request.handle,
        displayName: request.displayName,
        avatarUrl: null,
        bio: null,
        contactNameDiscoverable: true,
        isFollowedByViewer: false,
        followerCount: 0,
        followingCount: 0,
        createdAt: "2026-07-14T00:00:00.000Z",
      }),
    },
  } as unknown as HandlerDependencies;

  const response = await handleRequest(authenticatedEvent("PUT /v1/me", {
    handle: "contact_friend",
    displayName: "Contact Friend",
    removeAvatar: true,
  }), dependencies);

  assert.equal(response.statusCode, 200);
  assert.equal(removedSubject, "cognito-subject");
});

test("like routes return only the public count contract and push new notifications", async () => {
  const reelId = "11111111-1111-4111-8111-111111111111";
  const recipientId = "22222222-2222-4222-8222-222222222222";
  let pushed: { eventType: string; deepLink: string } | undefined;
  const dependencies = {
    feed: {
      setLiked: async () => ({
        reelId,
        liked: true,
        likeCount: 4,
        notificationCreated: true,
        notificationRecipientId: recipientId,
      }),
    },
    repository: {
      pushEndpointsForProfiles: async (profileIds: readonly string[]) => {
        assert.deepEqual(profileIds, [recipientId]);
        return ["endpoint"];
      },
    },
    pushNotifier: {
      publish: async (
        _endpoints: readonly string[],
        eventType: string,
        deepLink: string,
      ) => { pushed = { eventType, deepLink }; },
    },
  } as unknown as HandlerDependencies;

  const response = await handleRequest(
    engagementEvent("PUT /v1/reels/{id}/like", reelId),
    dependencies,
  );

  assert.equal(response.statusCode, 200);
  assert.deepEqual(likeResponseSchema.parse(JSON.parse(response.body ?? "{}")), {
    reelId,
    liked: true,
    likeCount: 4,
  });
  assert.deepEqual(pushed, { eventType: "like", deepLink: `fiveq://reels/${reelId}` });
});

test("comment creation forwards its idempotency key and pushes only repository-approved events", async () => {
  const reelId = "11111111-1111-4111-8111-111111111111";
  const commentId = "22222222-2222-4222-8222-222222222222";
  const recipientId = "33333333-3333-4333-8333-333333333333";
  let capturedKey: string | undefined;
  let capturedText: string | undefined;
  let pushType: string | undefined;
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
  const dependencies = {
    feed: {
      createComment: async (
        _subject: string,
        _reelId: string,
        request: { text: string },
        key: string,
      ) => {
        capturedText = request.text;
        capturedKey = key;
        return {
          comment,
          notificationCreated: true,
          notificationRecipientId: recipientId,
        };
      },
    },
    repository: { pushEndpointsForProfiles: async () => ["endpoint"] },
    pushNotifier: {
      publish: async (_endpoints: readonly string[], eventType: string) => {
        pushType = eventType;
      },
    },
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
  assert.equal(pushType, "comment");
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
