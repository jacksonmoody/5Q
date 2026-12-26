import type { APIGatewayProxyStructuredResultV2 } from "aws-lambda";
import { z } from "zod";

// Foundation encodes UUIDs in uppercase. PostgreSQL's uuid::text and published
// object keys use lowercase. Normalize before comparing or signing any path.
export const uuidSchema = z.string().uuid().toLowerCase();
export const timestampSchema = z.string().datetime({ offset: true });
export const cursorSchema = z.string().min(1).max(512);
export const checksumSha256Schema = z.string().regex(/^[0-9a-f]{64}$/);
export const idempotencyKeySchema = z.string().trim().min(8).max(128);
export const handleSchema = z
  .string()
  .trim()
  .min(3)
  .max(30)
  .regex(/^[A-Za-z0-9_]+$/);

// Match PostgreSQL char_length and Swift unicodeScalars, including non-BMP text.
function boundedText(maximum: number) {
  return z.string().trim().refine(
    (value) => Array.from(value).length <= maximum,
    { message: `Must contain at most ${maximum} Unicode characters` },
  );
}

const questionTextSchema = boundedText(180).min(1);

export const healthResponseSchema = z.object({
  status: z.literal("ok"),
  service: z.literal("fiveq-api"),
  version: z.literal("v1"),
});

export const apiErrorSchema = z.object({
  error: z.object({
    code: z.string().min(1),
    message: z.string().min(1),
    retryable: z.boolean(),
    fieldErrors: z.record(z.string(), z.array(z.string())),
    requestId: z.string().min(1),
  }),
});

export const profileSummarySchema = z.object({
  id: uuidSchema,
  handle: z.string().min(1),
  displayName: z.string().min(1),
  avatarUrl: z.string().url().nullable(),
});

export const profileSchema = profileSummarySchema.extend({
  bio: z.string().nullable(),
  contactNameDiscoverable: z.boolean(),
  isFollowedByViewer: z.boolean(),
  followerCount: z.number().int().nonnegative(),
  followingCount: z.number().int().nonnegative(),
  createdAt: timestampSchema,
});

export const upsertProfileRequestSchema = z.object({
  handle: handleSchema,
  displayName: boundedText(80).min(1),
  avatarUrl: z.string().url().max(2_048).nullable().optional(),
  removeAvatar: z.boolean().optional().default(false),
  bio: boundedText(280).nullable().optional(),
  // Retained as an optional compatibility field for already-installed clients.
  // Contact-name matching is always enabled, so false is accepted but ignored.
  contactNameDiscoverable: z.boolean().optional().default(true),
}).superRefine((request, context) => {
  if (request.removeAvatar && request.avatarUrl != null) {
    context.addIssue({
      code: "custom",
      message: "Cannot supply avatarUrl when removeAvatar is true",
      path: ["avatarUrl"],
    });
  }
});

export const profileSearchQuerySchema = z.object({
  query: z.string().trim().min(1).max(30).optional(),
  following: z.enum(["true"]).optional(),
  cursor: cursorSchema.optional(),
  limit: z.coerce.number().int().min(1).max(50).default(20),
}).superRefine((request, context) => {
  if (request.query === undefined && request.following !== "true") {
    context.addIssue({
      code: "custom",
      message: "Provide a query or request followed profiles",
      path: ["query"],
    });
  }
});

export const followResponseSchema = z.object({
  profileId: uuidSchema,
  following: z.boolean(),
});

export const contactMatchesRequestSchema = z.object({
  nameHashes: z.array(checksumSha256Schema).min(1).max(200),
});

export const profilePageSchema = z.object({
  items: z.array(profileSummarySchema),
  nextCursor: z.string().nullable(),
});

export const questionStateSchema = z.enum([
  "pending",
  "answered",
  "declined",
]);

export const questionSchema = z.object({
  id: uuidSchema,
  asker: profileSummarySchema,
  recipient: profileSummarySchema,
  text: questionTextSchema,
  state: questionStateSchema,
  sourceChapterId: uuidSchema.nullable(),
  reservedUntil: timestampSchema.nullable(),
  createdAt: timestampSchema,
  updatedAt: timestampSchema,
});

export const createQuestionRequestSchema = z.object({
  recipientId: uuidSchema,
  text: questionTextSchema,
  sourceChapterId: uuidSchema.nullable().optional(),
});

export const questionPageSchema = z.object({
  items: z.array(questionSchema),
  nextCursor: z.string().nullable(),
});

export const pageQuerySchema = z.object({
  cursor: cursorSchema.optional(),
  limit: z.coerce.number().int().min(1).max(50).default(20),
});

export const deviceInstallationRequestSchema = z.object({
  deviceId: z.string().trim().min(1).max(128),
  deviceToken: z.string().trim().min(32).max(512),
  environment: z.enum(["sandbox", "production"]),
});

export const deviceInstallationResponseSchema = z.object({
  deviceId: z.string().min(1),
  registered: z.boolean(),
});

export const transitionAccentColorSchema = z.object({
  red: z.number().int().min(0).max(255),
  green: z.number().int().min(0).max(255),
  blue: z.number().int().min(0).max(255),
});

export const chapterManifestSchema = z
  .object({
    position: z.number().int().min(1).max(5),
    questionId: uuidSchema,
    titleCardDurationMs: z.number().int().min(2_500).max(5_000),
    answerDurationMs: z.number().int().positive(),
    transitionDurationMs: z.number().int().min(0).max(2_000).multipleOf(100),
    totalDurationMs: z.number().int().positive(),
    theme: z.enum(["light", "dark", "accent"]),
    transition: z.enum(["cut", "crossfade", "colorDip"]),
    transitionAccentColor: transitionAccentColorSchema,
    musicTrackId: uuidSchema.nullable().optional(),
    coverFrameMs: z.number().int().nonnegative(),
  })
  .superRefine((chapter, context) => {
    const isCut = chapter.transition === "cut";
    if (isCut ? chapter.transitionDurationMs !== 0 : chapter.transitionDurationMs === 0) {
      context.addIssue({
        code: "custom",
        message: isCut ? "A cut requires 0 ms" : "A transition requires at least 100 ms",
        path: ["transitionDurationMs"],
      });
    }
    const calculated =
      chapter.titleCardDurationMs
      + chapter.answerDurationMs
      + chapter.transitionDurationMs;
    if (calculated !== chapter.totalDurationMs) {
      context.addIssue({
        code: "custom",
        message: "Must equal the title, answer, and transition durations",
        path: ["totalDurationMs"],
      });
    }
    if (chapter.coverFrameMs >= chapter.answerDurationMs) {
      context.addIssue({
        code: "custom",
        message: "Must fall within the answer clip",
        path: ["coverFrameMs"],
      });
    }
  });

// Answers share a single time budget with the title cards, transitions and ending.
export const maximumReelDurationMs = 600_000;
export const reelDurationLimitMessage =
  "Keep the video to 10 minutes or less, including title cards, transitions and the 5Q ending.";
// Leave the field absent on legacy attempts so their idempotency hashes are stable.
const endCardDurationSchema = z.literal(2_000).optional();

export function manifestDurationMs(manifest: CreatePublishAttemptRequest): number {
  return manifest.chapters.reduce(
    (total, chapter) => total + chapter.totalDurationMs,
    manifest.endCardDurationMs ?? 0,
  );
}

export const createPublishAttemptRequestSchema = z
  .object({
    chapters: z.array(chapterManifestSchema).min(1).max(5),
    endCardDurationMs: endCardDurationSchema,
  })
  .superRefine((request, context) => {
    if (manifestDurationMs(request) > maximumReelDurationMs) {
      context.addIssue({
        code: "custom",
        message: reelDurationLimitMessage,
        path: ["chapters"],
      });
    }
    const positions = new Set(request.chapters.map((chapter) => chapter.position));
    const questions = new Set(request.chapters.map((chapter) => chapter.questionId));
    if (positions.size !== request.chapters.length) {
      context.addIssue({
        code: "custom",
        message: "Chapter positions must be distinct",
        path: ["chapters"],
      });
    }
    if (questions.size !== request.chapters.length) {
      context.addIssue({
        code: "custom",
        message: "Question IDs must be distinct",
        path: ["chapters"],
      });
    }
    const expectedPositions = request.chapters.map((_, index) => index + 1);
    const actualPositions = request.chapters
      .map((chapter) => chapter.position)
      .toSorted((left, right) => left - right);
    if (actualPositions.some((position, index) => position !== expectedPositions[index])) {
      context.addIssue({
        code: "custom",
        message: "Chapter positions must be contiguous starting at one",
        path: ["chapters"],
      });
    }
  });

export const publishAttemptStateSchema = z.enum([
  "waitingForUpload",
  "validating",
  "succeeded",
  "failed",
  "canceled",
  "expired",
]);

export const publishAttemptSchema = createPublishAttemptRequestSchema.safeExtend({
  id: uuidSchema,
  state: publishAttemptStateSchema,
  leaseExpiresAt: timestampSchema,
  expectedByteLength: z.number().int().positive().nullable(),
  checksumSha256: checksumSha256Schema.nullable(),
  reelId: uuidSchema.nullable(),
  errorCode: z.string().nullable(),
  createdAt: timestampSchema,
  updatedAt: timestampSchema,
});

const maximumReelBytes = 500 * 1_024 * 1_024;
export const createUploadRequestSchema = z.object({
  byteLength: z.number().int().positive().max(maximumReelBytes),
  checksumSha256: checksumSha256Schema,
});

// Start the transfer early. Larger subsequent chunks keep request overhead low.
const firstPartBytes = 1_024 * 1_024;
const subsequentPartBytes = 4 * firstPartBytes;
const maximumPartCount = 1 + Math.ceil((maximumReelBytes - firstPartBytes) / subsequentPartBytes);

export function uploadPartOffset(index: number): number {
  return index === 0 ? 0 : firstPartBytes + (index - 1) * subsequentPartBytes;
}

export const uploadPartSchema = createUploadRequestSchema.extend({
  index: z.number().int().min(0).max(maximumPartCount - 1),
}).refine(({ index, byteLength }) =>
  byteLength <= (index === 0 ? firstPartBytes : subsequentPartBytes)
    && uploadPartOffset(index) + byteLength <= maximumReelBytes,
{ message: "Invalid part size", path: ["byteLength"] });

export const completeUploadRequestSchema = createUploadRequestSchema.extend({
  parts: z.array(uploadPartSchema).min(1).max(maximumPartCount),
}).refine(({ parts, byteLength }) =>
  parts.every((part, index) => part.index === index
    && uploadPartOffset(index) + part.byteLength === (
      index === parts.length - 1 ? byteLength : uploadPartOffset(index + 1)
    )),
{ message: "Parts must cover the entire video in order with no gaps", path: ["parts"] });

export type UploadPart = z.infer<typeof uploadPartSchema>;
export type CompleteUploadRequest = z.infer<typeof completeUploadRequestSchema>;

export function uploadPartKey(attemptId: string, part: UploadPart): string {
  return `incoming/${attemptId}/parts/${part.index}-${part.checksumSha256}.part`;
}

export const createAvatarUploadRequestSchema = z.object({
  byteLength: z.number().int().positive().max(1 * 1_024 * 1_024),
  checksumSha256: checksumSha256Schema,
});

export const uploadDescriptorSchema = z.object({
  url: z.string().url(),
  method: z.literal("PUT"),
  expiresAt: timestampSchema,
  requiredHeaders: z.record(z.string(), z.string()),
});

export const createUploadResponseSchema = z.object({
  attempt: publishAttemptSchema,
  upload: uploadDescriptorSchema,
});

export const createAvatarUploadResponseSchema = z.object({
  avatarUrl: z.string().url(),
  upload: uploadDescriptorSchema,
});

export const profileReelsQuerySchema = pageQuerySchema;

export const reelChapterSchema = z.object({
  id: uuidSchema,
  position: z.number().int().min(1).max(5),
  questionId: uuidSchema,
  questionText: questionTextSchema,
  asker: profileSummarySchema,
  timelineStartMs: z.number().int().nonnegative(),
  titleDurationMs: z.number().int().min(2_500).max(5_000),
  answerDurationMs: z.number().int().nonnegative(),
  transitionDurationMs: z.number().int().nonnegative(),
  totalDurationMs: z.number().int().positive(),
  theme: z.enum(["light", "dark", "accent"]),
  transition: z.enum(["cut", "crossfade", "colorDip"]),
  transitionAccentColor: transitionAccentColorSchema,
  musicTrackId: uuidSchema.nullable(),
  coverFrameMs: z.number().int().nonnegative().nullable(),
});

export const reelSchema = z.object({
  id: uuidSchema,
  author: profileSummarySchema,
  chapters: z.array(reelChapterSchema).min(1).max(5),
  media: z.object({
    url: z.string().url(),
    durationMs: z.number().int().positive(),
    coverFrameMs: z.number().int().nonnegative(),
  }),
  likeCount: z.number().int().nonnegative(),
  commentCount: z.number().int().nonnegative(),
  uniqueViewCount: z.number().int().nonnegative(),
  shareCount: z.number().int().nonnegative(),
  viewerHasLiked: z.boolean(),
  publishedAt: timestampSchema,
});

export const reelPageSchema = z.object({
  items: z.array(reelSchema),
  nextCursor: z.string().nullable(),
});

export const likeResponseSchema = z.object({
  reelId: uuidSchema,
  liked: z.boolean(),
  likeCount: z.number().int().nonnegative(),
});

const commentTextSchema = boundedText(500).min(1);

export const createCommentRequestSchema = z.object({
  text: commentTextSchema,
});

export const commentSchema = z.object({
  id: uuidSchema,
  reelId: uuidSchema,
  author: profileSummarySchema,
  text: commentTextSchema,
  createdAt: timestampSchema,
});

export const commentPageSchema = z.object({
  items: z.array(commentSchema),
  nextCursor: z.string().nullable(),
});

export const viewResponseSchema = z.object({
  reelId: uuidSchema,
  uniqueViewCount: z.number().int().nonnegative(),
});

export const shareResponseSchema = z.object({
  reelId: uuidSchema,
  shareCount: z.number().int().nonnegative(),
});

export const playbackSessionRequestSchema = z.object({
  reelId: uuidSchema,
});

export const playbackCookieSchema = z.object({
  name: z.enum([
    "CloudFront-Policy",
    "CloudFront-Signature",
    "CloudFront-Key-Pair-Id",
  ]),
  value: z.string().min(1),
  domain: z.string().min(1),
  path: z.string().min(1),
  expiresAt: timestampSchema,
  secure: z.literal(true),
  httpOnly: z.literal(true),
});

export const playbackSessionResponseSchema = z.object({
  reelId: uuidSchema,
  mediaUrl: z.string().url(),
  expiresAt: timestampSchema,
  cookies: z.array(playbackCookieSchema).length(3),
});

export type HealthResponse = z.infer<typeof healthResponseSchema>;
export type APIError = z.infer<typeof apiErrorSchema>;
export type Profile = z.infer<typeof profileSchema>;
export type ProfileSummary = z.infer<typeof profileSummarySchema>;
export type UpsertProfileRequest = z.infer<typeof upsertProfileRequestSchema>;
export type Question = z.infer<typeof questionSchema>;
export type CreateQuestionRequest = z.infer<typeof createQuestionRequestSchema>;
export type ChapterManifest = z.infer<typeof chapterManifestSchema>;
export type CreatePublishAttemptRequest = z.infer<typeof createPublishAttemptRequestSchema>;
export type PublishAttempt = z.infer<typeof publishAttemptSchema>;
export type CreateUploadRequest = z.infer<typeof createUploadRequestSchema>;
export type CreateAvatarUploadRequest = z.infer<typeof createAvatarUploadRequestSchema>;
export type Reel = z.infer<typeof reelSchema>;
export type LikeResponse = z.infer<typeof likeResponseSchema>;
export type CreateCommentRequest = z.infer<typeof createCommentRequestSchema>;
export type Comment = z.infer<typeof commentSchema>;
export type ViewResponse = z.infer<typeof viewResponseSchema>;
export type ShareResponse = z.infer<typeof shareResponseSchema>;

export function jsonResponse(
  statusCode: number,
  body: unknown,
  requestId: string,
): APIGatewayProxyStructuredResultV2 {
  return {
    statusCode,
    headers: {
      "content-type": "application/json; charset=utf-8",
      "x-request-id": requestId,
    },
    body: JSON.stringify(body),
  };
}

export function errorResponse(
  statusCode: number,
  requestId: string,
  code: string,
  message: string,
  retryable = false,
  fieldErrors: Record<string, string[]> = {},
): APIGatewayProxyStructuredResultV2 {
  const body = apiErrorSchema.parse({
    error: {
      code,
      message,
      retryable,
      fieldErrors,
      requestId,
    },
  });

  return jsonResponse(statusCode, body, requestId);
}
