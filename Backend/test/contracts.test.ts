import assert from "node:assert/strict";
import test from "node:test";
import {
  commentPageSchema,
  createCommentRequestSchema,
  createAvatarUploadRequestSchema,
  createPublishAttemptRequestSchema,
  likeResponseSchema,
  notificationSchema,
  profileSearchQuerySchema,
  shareResponseSchema,
  upsertProfileRequestSchema,
  viewResponseSchema,
} from "../src/contracts.js";

test("profile discovery accepts either handle search or the followed list", () => {
  assert.deepEqual(profileSearchQuerySchema.parse({ query: "creator" }), {
    query: "creator",
    limit: 20,
  });
  assert.deepEqual(profileSearchQuerySchema.parse({ following: "true" }), {
    following: "true",
    limit: 20,
  });
  assert.equal(profileSearchQuerySchema.safeParse({}).success, false);
});

const questionId = "11111111-1111-4111-8111-111111111111";

function chapter(overrides: Record<string, unknown> = {}): Record<string, unknown> {
  return {
    position: 1,
    questionId,
    titleCardDurationMs: 2_500,
    answerDurationMs: 5_000,
    transitionDurationMs: 300,
    totalDurationMs: 7_800,
    theme: "light",
    transition: "crossfade",
    coverFrameMs: 1_000,
    ...overrides,
  };
}

test("publish manifests enforce canonical transitions and exact chapter sums", () => {
  assert.equal(createPublishAttemptRequestSchema.safeParse({
    chapters: [chapter()],
  }).success, true);
  assert.equal(createPublishAttemptRequestSchema.safeParse({
    chapters: [chapter({ transitionDurationMs: 250, totalDurationMs: 7_750 })],
  }).success, false);
  assert.equal(createPublishAttemptRequestSchema.safeParse({
    chapters: [chapter({ totalDurationMs: 7_801 })],
  }).success, false);
  assert.equal(createPublishAttemptRequestSchema.safeParse({
    chapters: [chapter({ transition: "cut", transitionDurationMs: 0, totalDurationMs: 7_500 })],
  }).success, true);
  assert.equal(createPublishAttemptRequestSchema.safeParse({
    chapters: [chapter({ answerDurationMs: 500, coverFrameMs: 501, totalDurationMs: 3_300 })],
  }).success, false);
});

test("notification contracts use only the canonical wire values", () => {
  const base = {
    id: "22222222-2222-4222-8222-222222222222",
    actor: null,
    questionId: null,
    reelId: null,
    chapterId: null,
    createdAt: "2026-07-14T00:00:00.000Z",
    readAt: null,
  };
  assert.equal(notificationSchema.safeParse({ ...base, type: "reelPublished" }).success, true);
  assert.equal(notificationSchema.safeParse({ ...base, type: "answered" }).success, false);
});

test("profile upserts accept legacy discoverability values but default to enabled", () => {
  const base = {
    handle: "contact_friend",
    displayName: "Contact Friend",
  };
  assert.equal(
    upsertProfileRequestSchema.parse(base).contactNameDiscoverable,
    true,
  );
  assert.equal(
    upsertProfileRequestSchema.parse({
      ...base,
      contactNameDiscoverable: false,
    }).contactNameDiscoverable,
    false,
  );
});

test("profile-picture contracts enforce a small checksum-bound JPEG upload", () => {
  const checksumSha256 = "a".repeat(64);
  assert.equal(createAvatarUploadRequestSchema.safeParse({
    byteLength: 1_024 * 1_024,
    checksumSha256,
  }).success, true);
  assert.equal(createAvatarUploadRequestSchema.safeParse({
    byteLength: (1_024 * 1_024) + 1,
    checksumSha256,
  }).success, false);
  assert.equal(upsertProfileRequestSchema.safeParse({
    handle: "contact_friend",
    displayName: "Contact Friend",
    avatarUrl: "https://example.com/avatar.jpg",
    removeAvatar: true,
  }).success, false);
});

test("engagement contracts bound comment content and expose reconciled counters", () => {
  assert.deepEqual(createCommentRequestSchema.parse({ text: "  Hello  " }), {
    text: "Hello",
  });
  assert.equal(createCommentRequestSchema.safeParse({ text: "   " }).success, false);
  assert.equal(createCommentRequestSchema.safeParse({ text: "a".repeat(501) }).success, false);
  assert.equal(createCommentRequestSchema.safeParse({ text: "😀".repeat(500) }).success, true);
  assert.equal(createCommentRequestSchema.safeParse({ text: "😀".repeat(501) }).success, false);
  likeResponseSchema.parse({
    reelId: questionId,
    liked: true,
    likeCount: 1,
  });
  viewResponseSchema.parse({ reelId: questionId, uniqueViewCount: 1 });
  shareResponseSchema.parse({ reelId: questionId, shareCount: 1 });
  commentPageSchema.parse({
    items: [{
      id: "22222222-2222-4222-8222-222222222222",
      reelId: questionId,
      author: {
        id: "33333333-3333-4333-8333-333333333333",
        handle: "commenter",
        displayName: "Commenter",
        avatarUrl: null,
      },
      text: "Hello",
      createdAt: "2026-07-14T00:00:00.000Z",
    }],
    nextCursor: null,
  });
});
