import assert from "node:assert/strict";
import test from "node:test";
import {
  commentPageSchema,
  createCommentRequestSchema,
  createAvatarUploadRequestSchema,
  createPublishAttemptRequestSchema,
  createQuestionRequestSchema,
  likeResponseSchema,
  manifestDurationMs,
  profileSearchQuerySchema,
  questionStateSchema,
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
    transitionAccentColor: { red: 43, green: 120, blue: 183 },
    coverFrameMs: 1_000,
    ...overrides,
  };
}

test("iOS identifiers are canonicalized before reservation and duplicate checks", () => {
  const id = "ad1ce717-c996-4cd7-bc05-5061f625da4c";
  const upper = id.toUpperCase();
  const question = createQuestionRequestSchema.parse({
    recipientId: upper, sourceChapterId: upper, text: "Where?",
  });
  assert.equal(question.recipientId, id);
  assert.equal(question.sourceChapterId, id);
  const manifest = createPublishAttemptRequestSchema.parse({
    chapters: [chapter({ questionId: upper, musicTrackId: upper })],
  });
  assert.equal(manifest.chapters[0]?.questionId, id);
  assert.equal(manifest.chapters[0]?.musicTrackId, id);
  assert.equal(createPublishAttemptRequestSchema.safeParse({
    chapters: [
      chapter({ questionId: upper }),
      chapter({ position: 2, questionId: id }),
    ],
  }).success, false);
});

test("question and profile limits count Unicode code points", () => {
  const letter = "𐐀";
  const profile = { handle: "member", displayName: letter.repeat(80), bio: letter.repeat(280) };
  assert.equal(upsertProfileRequestSchema.safeParse(profile).success, true);
  assert.equal(upsertProfileRequestSchema.safeParse({ ...profile, bio: letter.repeat(281) }).success, false);
  assert.equal(upsertProfileRequestSchema.safeParse({ ...profile, displayName: letter.repeat(81) }).success, false);
  const ask = (text: string) => createQuestionRequestSchema.safeParse({ recipientId: questionId, text });
  assert.equal(ask("   ").success, false);
  assert.equal(ask(letter.repeat(180)).success, true);
  assert.equal(ask(letter.repeat(181)).success, false);
});

test("publish manifests accept 100 ms transition steps through 2 seconds and instantaneous cuts", () => {
  const accepts = (transition: string, transitionDurationMs: number) =>
    createPublishAttemptRequestSchema.safeParse({
      chapters: [chapter({ transition, transitionDurationMs, totalDurationMs: 7_500 + transitionDurationMs })],
    }).success;
  assert.equal(accepts("cut", 0), true);
  assert.equal(accepts("cut", 100), false);
  for (const transition of ["crossfade", "colorDip"]) {
    for (let ms = 100; ms <= 2_000; ms += 100) {
      assert.equal(accepts(transition, ms), true, `${transition} at ${ms} ms`);
    }
    for (const ms of [-100, 0, 99, 250, 2_001, 2_100]) {
      assert.equal(accepts(transition, ms), false, `${transition} at ${ms} ms`);
    }
  }
});

test("one answer can use all the time remaining after its title, transition and ending", () => {
  const video = (extraMs: number) => ({
    chapters: [chapter({
      answerDurationMs: 593_500 + extraMs, transitionDurationMs: 2_000,
      totalDurationMs: 598_000 + extraMs, coverFrameMs: 593_499,
    })],
    endCardDurationMs: 2_000,
  });
  assert.equal(manifestDurationMs(createPublishAttemptRequestSchema.parse(video(0))), 600_000);
  assert.equal(createPublishAttemptRequestSchema.safeParse(video(1)).success, false);
});

test("publish manifests enforce exact chapter sums and valid covers", () => {
  assert.equal(createPublishAttemptRequestSchema.safeParse({
    chapters: [chapter({ totalDurationMs: 7_801 })],
  }).success, false);
  assert.equal(createPublishAttemptRequestSchema.safeParse({
    chapters: [chapter({ transition: "dipToBlack" })],
  }).success, false);
  assert.equal(createPublishAttemptRequestSchema.safeParse({
    chapters: [chapter({ answerDurationMs: 500, coverFrameMs: 501, totalDurationMs: 3_300 })],
  }).success, false);
});

test("five answers share ten minutes including the optional two-second end card", () => {
  const chapters = Array.from({ length: 5 }, (_, index) => chapter({
    position: index + 1,
    questionId: questionId.slice(0, -1) + index,
    answerDurationMs: 117_200,
    totalDurationMs: 120_000,
  }));
  const legacy = createPublishAttemptRequestSchema.parse({ chapters });
  assert.deepEqual(legacy, { chapters });
  assert.equal(manifestDurationMs(legacy), 600_000);
  assert.equal(createPublishAttemptRequestSchema.safeParse({
    chapters, endCardDurationMs: 2_000,
  }).success, false);

  const withCard = (extraMs: number) => ({
    chapters: [
      chapter({ ...chapters[0], answerDurationMs: 115_200 + extraMs, totalDurationMs: 118_000 + extraMs }),
      ...chapters.slice(1),
    ],
    endCardDurationMs: 2_000,
  });
  const branded = createPublishAttemptRequestSchema.parse(withCard(0));
  assert.equal(branded.chapters.length, 5);
  assert.equal(branded.endCardDurationMs, 2_000);
  assert.equal(manifestDurationMs(branded), 600_000);
  assert.equal(createPublishAttemptRequestSchema.safeParse(withCard(1)).success, false);
  for (const endCardDurationMs of [null, 0, 1_999, 2_001, "2000"]) {
    assert.equal(createPublishAttemptRequestSchema.safeParse({
      chapters: [chapter()], endCardDurationMs,
    }).success, false);
  }
});

test("publish manifests require integer RGB transition accent colors", () => {
  assert.equal(createPublishAttemptRequestSchema.safeParse({
    chapters: [chapter({ transitionAccentColor: { red: 0, green: 128, blue: 255 } })],
  }).success, true);
  assert.equal(createPublishAttemptRequestSchema.safeParse({
    chapters: [chapter({ transitionAccentColor: undefined })],
  }).success, false);
  assert.equal(createPublishAttemptRequestSchema.safeParse({
    chapters: [chapter({ transitionAccentColor: { red: -1, green: 0, blue: 0 } })],
  }).success, false);
  assert.equal(createPublishAttemptRequestSchema.safeParse({
    chapters: [chapter({ transitionAccentColor: { red: 0, green: 256, blue: 0 } })],
  }).success, false);
  assert.equal(createPublishAttemptRequestSchema.safeParse({
    chapters: [chapter({ transitionAccentColor: { red: 0, green: 0, blue: 1.5 } })],
  }).success, false);
});

test("question state contracts exclude the retired withdrawn state", () => {
  assert.equal(questionStateSchema.safeParse("pending").success, true);
  assert.equal(questionStateSchema.safeParse("answered").success, true);
  assert.equal(questionStateSchema.safeParse("declined").success, true);
  assert.equal(questionStateSchema.safeParse("withdrawn").success, false);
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
