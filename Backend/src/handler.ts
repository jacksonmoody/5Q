import type {
  APIGatewayProxyEventV2,
  APIGatewayProxyHandlerV2,
  APIGatewayProxyStructuredResultV2,
} from "aws-lambda";
import { z, ZodError } from "zod";
import {
  completeUploadRequestSchema,
  contactMatchesRequestSchema,
  createAvatarUploadRequestSchema,
  createCommentRequestSchema,
  createPublishAttemptRequestSchema,
  createQuestionRequestSchema,
  createUploadRequestSchema,
  deviceInstallationRequestSchema,
  errorResponse,
  healthResponseSchema,
  idempotencyKeySchema,
  jsonResponse,
  pageQuerySchema,
  playbackSessionRequestSchema,
  profileSearchQuerySchema,
  uploadPartKey,
  uploadPartSchema,
  upsertProfileRequestSchema,
  uuidSchema,
} from "./contracts.js";
import {
  AvatarObjectStore,
  ChecksumBoundUploadSigner,
  CloudFrontPlaybackSigner,
  DeviceEndpointRegistrar,
  PushNotifier,
  type PushEventType,
} from "./aws-services.js";
import { DataApiDatabase } from "./db/data-api.js";
import { FeedRepository } from "./db/feed-repository.js";
import { PublicationRepository } from "./db/publication-repository.js";
import { FiveQRepository } from "./db/repository.js";
import { DomainError } from "./errors.js";
import { runtimeConfig } from "./runtime-config.js";
import {
  contactLookupToken,
  contactNameHash,
  deviceTokenHash,
  SsmSecureParameterProvider,
} from "./security.js";

export interface HandlerDependencies {
  readonly repository: FiveQRepository;
  readonly publication: PublicationRepository;
  readonly feed: FeedRepository;
  readonly avatarStore: AvatarObjectStore;
  readonly uploadSigner: ChecksumBoundUploadSigner;
  readonly playbackSigner: CloudFrontPlaybackSigner;
  readonly deviceRegistrar: DeviceEndpointRegistrar;
  readonly pushNotifier: PushNotifier;
  readonly contactPepper: () => Promise<string>;
}

let cachedDependencies: HandlerDependencies | undefined;

const knownRoutes = new Set([
  "GET /v1/health",
  "GET /v1/me",
  "PUT /v1/me",
  "POST /v1/me/avatar-upload",
  "GET /v1/profiles",
  "GET /v1/profiles/{id}",
  "GET /v1/profiles/{id}/followers",
  "GET /v1/profiles/{id}/following",
  "PUT /v1/profiles/{id}/follow",
  "DELETE /v1/profiles/{id}/follow",
  "POST /v1/contacts/matches",
  "PUT /v1/device-installations",
  "DELETE /v1/device-installations/{deviceId}",
  "POST /v1/questions",
  "GET /v1/questions/answerable",
  "POST /v1/questions/{id}/decline",
  "POST /v1/reel-publish-attempts",
  "GET /v1/reel-publish-attempts/{id}",
  "POST /v1/reel-publish-attempts/{id}/renew",
  "POST /v1/reel-publish-attempts/{id}/retry",
  "POST /v1/reel-publish-attempts/{id}/cancel",
  "POST /v1/reel-publish-attempts/{id}/upload",
  "POST /v1/reel-publish-attempts/{id}/parts",
  "POST /v1/reel-publish-attempts/{id}/complete",
  "GET /v1/reels/{id}",
  "PUT /v1/reels/{id}/like",
  "DELETE /v1/reels/{id}/like",
  "GET /v1/reels/{id}/comments",
  "POST /v1/reels/{id}/comments",
  "POST /v1/reels/{id}/views",
  "POST /v1/reels/{id}/shares",
  "GET /v1/feed",
  "GET /v1/profiles/{id}/reels",
  "POST /v1/media/playback-session",
]);

function defaultDependencies(): HandlerDependencies {
  if (cachedDependencies !== undefined) {
    return cachedDependencies;
  }
  const config = runtimeConfig();
  const database = new DataApiDatabase(config);
  const parameters = new SsmSecureParameterProvider();
  const applications: Partial<Record<"sandbox" | "production", string>> = {};
  if (config.snsSandboxPlatformApplicationArn !== undefined) {
    applications.sandbox = config.snsSandboxPlatformApplicationArn;
  }
  if (config.snsProductionPlatformApplicationArn !== undefined) {
    applications.production = config.snsProductionPlatformApplicationArn;
  }
  cachedDependencies = {
    repository: new FiveQRepository(database, config),
    publication: new PublicationRepository(database, config),
    feed: new FeedRepository(database, config),
    avatarStore: new AvatarObjectStore(config),
    uploadSigner: new ChecksumBoundUploadSigner(config),
    playbackSigner: new CloudFrontPlaybackSigner(config, parameters),
    deviceRegistrar: new DeviceEndpointRegistrar(applications),
    pushNotifier: new PushNotifier(applications),
    contactPepper: async () => parameters.get(config.contactPepperParameterName),
  };
  return cachedDependencies;
}

async function publishPushBestEffort(
  dependencies: HandlerDependencies,
  profileIds: readonly string[],
  actorId: string,
  eventType: PushEventType,
  deepLink: string,
): Promise<void> {
  try {
    const { endpointArns, actorDisplayName } =
      await dependencies.repository.pushEndpointsForProfiles(profileIds, actorId);
    await dependencies.pushNotifier.publish(endpointArns, eventType, deepLink, actorDisplayName);
  } catch {
    // Push is an optional wake-up and must never roll back or fail the
    // originating API mutation.
  }
}

async function removeAvatarBestEffort(
  avatarStore: AvatarObjectStore,
  authenticatedSubject: string,
  retiredAvatarUrl: string,
): Promise<void> {
  try {
    await avatarStore.remove(authenticatedSubject, retiredAvatarUrl);
  } catch {
    // The profile reference is authoritative. A failed object cleanup must not
    // turn a committed profile update into a client-visible failure.
  }
}

function body(event: APIGatewayProxyEventV2): unknown {
  if (event.body === undefined || event.body.length === 0) {
    throw new DomainError(400, "request_body_required", "A JSON request body is required.");
  }
  try {
    const value = event.isBase64Encoded
      ? Buffer.from(event.body, "base64").toString("utf8")
      : event.body;
    return JSON.parse(value);
  } catch {
    throw new DomainError(400, "invalid_json", "The request body is not valid JSON.");
  }
}

function header(event: APIGatewayProxyEventV2, name: string): string | undefined {
  const target = name.toLocaleLowerCase("en-US");
  for (const [key, value] of Object.entries(event.headers)) {
    if (key.toLocaleLowerCase("en-US") === target && value !== undefined) {
      return value;
    }
  }
  return undefined;
}

function idempotencyKey(event: APIGatewayProxyEventV2): string {
  const result = idempotencyKeySchema.safeParse(header(event, "Idempotency-Key"));
  if (!result.success) {
    throw new DomainError(
      400,
      "idempotency_key_required",
      "A valid Idempotency-Key header is required.",
      false,
      { idempotencyKey: ["Use 8 to 128 characters."] },
    );
  }
  return result.data;
}

function subject(event: APIGatewayProxyEventV2): string {
  const context = event.requestContext as typeof event.requestContext & {
    authorizer?: { jwt?: { claims: Record<string, unknown> } };
  };
  const claim = context.authorizer?.jwt?.claims["sub"];
  if (typeof claim !== "string" || claim.length === 0) {
    throw new DomainError(401, "authentication_required", "A valid bearer token is required.");
  }
  return claim;
}

function pathId(event: APIGatewayProxyEventV2, name: string): string {
  const result = uuidSchema.safeParse(event.pathParameters?.[name]);
  if (!result.success) {
    throw new DomainError(400, "invalid_path_parameter", `The ${name} path value is invalid.`);
  }
  return result.data;
}

function devicePathId(event: APIGatewayProxyEventV2): string {
  const result = z.string().trim().min(1).max(128).safeParse(
    event.pathParameters?.["deviceId"],
  );
  if (!result.success) {
    throw new DomainError(400, "invalid_path_parameter", "The deviceId path value is invalid.");
  }
  return result.data;
}

function validationFieldErrors(error: ZodError): Record<string, string[]> {
  const fieldErrors: Record<string, string[]> = {};
  for (const issue of error.issues) {
    const path = issue.path.length === 0 ? "request" : issue.path.join(".");
    (fieldErrors[path] ??= []).push(issue.message);
  }
  return fieldErrors;
}

function safeUnexpectedError(error: unknown): { errorMessage: string; errorName: string } {
  const errorName = error instanceof Error ? error.name : "UnknownError";
  const message = error instanceof Error ? error.message : "A non-Error value was thrown";
  const errorMessage = message
    .replace(/https?:\/\/\S+/giu, "[redacted-url]")
    .replace(/[\w.+-]+@[\w.-]+\.[A-Za-z]{2,}/gu, "[redacted-email]")
    .replace(/[A-Za-z0-9_-]{20,}\.[A-Za-z0-9_-]{20,}\.[A-Za-z0-9_-]{20,}/gu, "[redacted-token]")
    .replace(/[\r\n\t]+/gu, " ")
    .slice(0, 500);
  return { errorMessage, errorName };
}

async function dispatch(
  event: APIGatewayProxyEventV2,
  dependencies: HandlerDependencies,
): Promise<{ statusCode: number; value: unknown }> {
  const route = event.routeKey;
  if (route === "GET /v1/health") {
    return {
      statusCode: 200,
      value: healthResponseSchema.parse({ status: "ok", service: "fiveq-api", version: "v1" }),
    };
  }

  const authenticatedSubject = subject(event);
  if (route === "GET /v1/me") {
    return { statusCode: 200, value: await dependencies.repository.getMe(authenticatedSubject) };
  }
  if (route === "PUT /v1/me") {
    const request = upsertProfileRequestSchema.parse(body(event));
    if (
      request.avatarUrl !== undefined
      && request.avatarUrl !== null
      && !dependencies.avatarStore.owns(authenticatedSubject, request.avatarUrl)
    ) {
      throw new DomainError(
        422,
        "invalid_avatar_url",
        "The profile picture must use an upload created for this account.",
        false,
        { avatarUrl: ["Request a new profile-picture upload before saving."] },
      );
    }
    const token = contactLookupToken(
      contactNameHash(request.displayName),
      await dependencies.contactPepper(),
    );
    const { profile, retiredAvatarUrl } = await dependencies.repository.upsertProfile(
      authenticatedSubject,
      request,
      token,
    );
    if (retiredAvatarUrl !== null) {
      await removeAvatarBestEffort(dependencies.avatarStore, authenticatedSubject, retiredAvatarUrl);
    }
    return {
      statusCode: 200,
      value: profile,
    };
  }
  if (route === "POST /v1/me/avatar-upload") {
    const request = createAvatarUploadRequestSchema.parse(body(event));
    const { revision } = await dependencies.repository.avatarState(authenticatedSubject);
    return {
      statusCode: 200,
      value: await dependencies.avatarStore.sign(
        authenticatedSubject,
        request,
        revision,
      ),
    };
  }
  if (route === "GET /v1/profiles") {
    const query = profileSearchQuerySchema.parse(event.queryStringParameters ?? {});
    return {
      statusCode: 200,
      value: query.following === "true"
        ? await dependencies.repository.followingProfiles(
            authenticatedSubject,
            query.cursor,
            query.limit,
          )
        : await dependencies.repository.searchProfiles(
            authenticatedSubject,
            query.query!,
            query.cursor,
            query.limit,
          ),
    };
  }
  if (route === "GET /v1/profiles/{id}") {
    return {
      statusCode: 200,
      value: await dependencies.repository.getProfile(
        authenticatedSubject,
        pathId(event, "id"),
      ),
    };
  }
  if (route === "GET /v1/profiles/{id}/followers") {
    const query = pageQuerySchema.parse(event.queryStringParameters ?? {});
    return {
      statusCode: 200,
      value: await dependencies.repository.followersForProfile(
        authenticatedSubject,
        pathId(event, "id"),
        query.cursor,
        query.limit,
      ),
    };
  }
  if (route === "GET /v1/profiles/{id}/following") {
    const query = pageQuerySchema.parse(event.queryStringParameters ?? {});
    return {
      statusCode: 200,
      value: await dependencies.repository.followingForProfile(
        authenticatedSubject,
        pathId(event, "id"),
        query.cursor,
        query.limit,
      ),
    };
  }
  if (route === "PUT /v1/profiles/{id}/follow" || route === "DELETE /v1/profiles/{id}/follow") {
    const profileId = pathId(event, "id");
    const following = route.startsWith("PUT");
    const result = await dependencies.repository.setFollowing(
      authenticatedSubject,
      profileId,
      following,
    );
    if (result.pushActorId !== null) {
      await publishPushBestEffort(
        dependencies,
        [result.profileId],
        result.pushActorId,
        "follow",
        `fiveq://profiles/${result.pushActorId}`,
      );
    }
    return {
      statusCode: 200,
      value: { profileId: result.profileId, following: result.following },
    };
  }
  if (route === "POST /v1/contacts/matches") {
    const request = contactMatchesRequestSchema.parse(body(event));
    const pepper = await dependencies.contactPepper();
    const tokens = [...new Set(
      request.nameHashes.map((hash) => contactLookupToken(hash, pepper)),
    )];
    return {
      statusCode: 200,
      value: await dependencies.repository.contactMatches(authenticatedSubject, tokens),
    };
  }
  if (route === "PUT /v1/device-installations") {
    const request = deviceInstallationRequestSchema.parse(body(event));
    const existing = await dependencies.repository.existingDeviceInstallation(
      authenticatedSubject,
      request.deviceId,
    );
    let existingEndpoint = existing.endpointArn;
    let previousEnvironmentEndpoint: string | null = null;
    if (existing.environment !== null && existing.environment !== request.environment) {
      previousEnvironmentEndpoint = existing.endpointArn;
      existingEndpoint = null;
    }
    const endpointArn = await dependencies.deviceRegistrar.register(
      request.deviceToken,
      request.environment,
      existingEndpoint,
    );
    if (endpointArn === null) {
      // This environment has no push application. Do not replace a working
      // installation with a null endpoint or delete it on an environment switch.
      return { statusCode: 200, value: { deviceId: request.deviceId, registered: false } };
    }
    const displacedEndpoints = await dependencies.repository.upsertDeviceInstallation(
      authenticatedSubject,
      request.deviceId,
      request.environment,
      deviceTokenHash(request.deviceToken),
      endpointArn,
    );
    const staleEndpoints = [...new Set([
      ...displacedEndpoints,
      previousEnvironmentEndpoint,
    ].filter((value): value is string => value !== null && value !== endpointArn))];
    await Promise.allSettled(staleEndpoints.map(async (displacedEndpoint) => {
      await dependencies.deviceRegistrar.remove(displacedEndpoint);
    }));
    return { statusCode: 200, value: { deviceId: request.deviceId, registered: true } };
  }
  if (route === "DELETE /v1/device-installations/{deviceId}") {
    const deviceId = devicePathId(event);
    const endpointArn = await dependencies.repository.removeDeviceInstallation(
      authenticatedSubject,
      deviceId,
    );
    await dependencies.deviceRegistrar.remove(endpointArn);
    return { statusCode: 200, value: { deviceId, registered: false } };
  }
  if (route === "POST /v1/questions") {
    const result = await dependencies.repository.createQuestion(
      authenticatedSubject,
      createQuestionRequestSchema.parse(body(event)),
      idempotencyKey(event),
    );
    if (result.pushRequired) {
      await publishPushBestEffort(
        dependencies,
        [result.question.recipient.id],
        result.question.asker.id,
        "questionReceived",
        `fiveq://questions/${result.question.id}`,
      );
    }
    return {
      statusCode: 201,
      value: result.question,
    };
  }
  if (route === "GET /v1/questions/answerable") {
    const query = pageQuerySchema.parse(event.queryStringParameters ?? {});
    return {
      statusCode: 200,
      value: await dependencies.repository.answerableQuestions(
        authenticatedSubject,
        query.cursor,
        query.limit,
      ),
    };
  }
  if (route === "POST /v1/questions/{id}/decline") {
    return {
      statusCode: 200,
      value: await dependencies.repository.declineQuestion(
        authenticatedSubject,
        pathId(event, "id"),
      ),
    };
  }
  if (route === "POST /v1/reel-publish-attempts") {
    return {
      statusCode: 201,
      value: await dependencies.publication.createAttempt(
        authenticatedSubject,
        createPublishAttemptRequestSchema.parse(body(event)),
        idempotencyKey(event),
      ),
    };
  }
  if (route === "GET /v1/reel-publish-attempts/{id}") {
    return {
      statusCode: 200,
      value: await dependencies.publication.getAttempt(authenticatedSubject, pathId(event, "id")),
    };
  }
  if (route === "POST /v1/reel-publish-attempts/{id}/renew") {
    return {
      statusCode: 200,
      value: await dependencies.publication.renewAttempt(authenticatedSubject, pathId(event, "id")),
    };
  }
  if (route === "POST /v1/reel-publish-attempts/{id}/retry") {
    return {
      statusCode: 200,
      value: await dependencies.publication.retryAttempt(authenticatedSubject, pathId(event, "id")),
    };
  }
  if (route === "POST /v1/reel-publish-attempts/{id}/cancel") {
    return {
      statusCode: 200,
      value: await dependencies.publication.cancelAttempt(authenticatedSubject, pathId(event, "id")),
    };
  }
  if (route === "POST /v1/reel-publish-attempts/{id}/parts") {
    const id = pathId(event, "id");
    const part = uploadPartSchema.parse(body(event));
    await dependencies.publication.authorizePart(authenticatedSubject, id, part);
    const upload = await dependencies.uploadSigner.sign(uploadPartKey(id, part), part);
    return { statusCode: 200, value: { upload } };
  }
  if (route === "POST /v1/reel-publish-attempts/{id}/complete") {
    const id = pathId(event, "id");
    const request = completeUploadRequestSchema.parse(body(event));
    try {
      const frozen = await dependencies.publication.freezeUpload(authenticatedSubject, id, request);
      await dependencies.uploadSigner.complete(frozen.incomingKey, request);
      return { statusCode: 200, value: { attempt: frozen.attempt } };
    } catch (error) {
      // A repeated completion can arrive after validation has already started.
      if (error instanceof DomainError && error.code === "publish_attempt_not_waiting") {
        const attempt = await dependencies.publication.getAttempt(authenticatedSubject, id);
        if ((attempt.state === "validating" || attempt.state === "succeeded")
          && attempt.checksumSha256 === request.checksumSha256
          && attempt.expectedByteLength === request.byteLength) {
          return { statusCode: 200, value: { attempt } };
        }
      }
      throw error;
    }
  }
  if (route === "POST /v1/reel-publish-attempts/{id}/upload") {
    const request = createUploadRequestSchema.parse(body(event));
    const frozen = await dependencies.publication.freezeUpload(
      authenticatedSubject,
      pathId(event, "id"),
      request,
    );
    return {
      statusCode: 200,
      value: {
        attempt: frozen.attempt,
        upload: await dependencies.uploadSigner.sign(frozen.incomingKey, request),
      },
    };
  }
  if (route === "GET /v1/reels/{id}") {
    return {
      statusCode: 200,
      value: await dependencies.feed.reel(authenticatedSubject, pathId(event, "id")),
    };
  }
  if (route === "PUT /v1/reels/{id}/like" || route === "DELETE /v1/reels/{id}/like") {
    const reelId = pathId(event, "id");
    const result = await dependencies.feed.setLiked(
      authenticatedSubject,
      reelId,
      route.startsWith("PUT"),
    );
    if (result.pushRecipientId !== null) {
      await publishPushBestEffort(
        dependencies,
        [result.pushRecipientId],
        result.pushActorId,
        "like",
        `fiveq://reels/${reelId}`,
      );
    }
    return {
      statusCode: 200,
      value: {
        reelId: result.reelId,
        liked: result.liked,
        likeCount: result.likeCount,
      },
    };
  }
  if (route === "GET /v1/reels/{id}/comments") {
    const query = pageQuerySchema.parse(event.queryStringParameters ?? {});
    return {
      statusCode: 200,
      value: await dependencies.feed.comments(
        authenticatedSubject,
        pathId(event, "id"),
        query.cursor,
        query.limit,
      ),
    };
  }
  if (route === "POST /v1/reels/{id}/comments") {
    const reelId = pathId(event, "id");
    const result = await dependencies.feed.createComment(
      authenticatedSubject,
      reelId,
      createCommentRequestSchema.parse(body(event)),
      idempotencyKey(event),
    );
    if (result.pushRecipientId !== null) {
      await publishPushBestEffort(
        dependencies,
        [result.pushRecipientId],
        result.comment.author.id,
        "comment",
        `fiveq://reels/${reelId}`,
      );
    }
    return { statusCode: 201, value: result.comment };
  }
  if (route === "POST /v1/reels/{id}/views") {
    return {
      statusCode: 200,
      value: await dependencies.feed.recordView(
        authenticatedSubject,
        pathId(event, "id"),
      ),
    };
  }
  if (route === "POST /v1/reels/{id}/shares") {
    return {
      statusCode: 200,
      value: await dependencies.feed.recordShare(
        authenticatedSubject,
        pathId(event, "id"),
        idempotencyKey(event),
      ),
    };
  }
  if (route === "GET /v1/feed") {
    const query = pageQuerySchema.parse(event.queryStringParameters ?? {});
    return {
      statusCode: 200,
      value: await dependencies.feed.feed(authenticatedSubject, query.cursor, query.limit),
    };
  }
  if (route === "GET /v1/profiles/{id}/reels") {
    const query = pageQuerySchema.parse(event.queryStringParameters ?? {});
    return {
      statusCode: 200,
      value: await dependencies.feed.profileReels(
        authenticatedSubject,
        pathId(event, "id"),
        query.cursor,
        query.limit,
      ),
    };
  }
  if (route === "POST /v1/media/playback-session") {
    const request = playbackSessionRequestSchema.parse(body(event));
    const media = await dependencies.feed.playbackMedia(authenticatedSubject, request.reelId);
    const signed = await dependencies.playbackSigner.cookiesFor(request.reelId, media.mediaUrl);
    return {
      statusCode: 200,
      value: {
        reelId: request.reelId,
        mediaUrl: media.mediaUrl,
        expiresAt: signed.expiresAt,
        cookies: signed.cookies,
      },
    };
  }

  throw new DomainError(404, "route_not_found", "The requested API route does not exist.");
}

export async function handleRequest(
  event: APIGatewayProxyEventV2,
  dependencies?: HandlerDependencies,
): Promise<APIGatewayProxyStructuredResultV2> {
  const requestId = event.requestContext.requestId || "unknown-request";
  try {
    if (!knownRoutes.has(event.routeKey)) {
      throw new DomainError(404, "route_not_found", "The requested API route does not exist.");
    }
    if (event.routeKey === "GET /v1/health") {
      return jsonResponse(200, healthResponseSchema.parse({
        status: "ok",
        service: "fiveq-api",
        version: "v1",
      }), requestId);
    }
    const result = await dispatch(event, dependencies ?? defaultDependencies());
    return jsonResponse(result.statusCode, result.value, requestId);
  } catch (error) {
    if (error instanceof DomainError) {
      return errorResponse(
        error.statusCode,
        requestId,
        error.code,
        error.message,
        error.retryable,
        error.fieldErrors,
      );
    }
    if (error instanceof ZodError) {
      const manifestIssue = event.routeKey === "POST /v1/reel-publish-attempts"
        ? error.issues.find((issue) =>
          issue.code === "custom" && issue.path.length === 1 && issue.path[0] === "chapters")
        : undefined;
      return errorResponse(
        422,
        requestId,
        "validation_failed",
        manifestIssue?.message ?? "One or more request fields are invalid.",
        false,
        validationFieldErrors(error),
      );
    }
    console.error(JSON.stringify({
      event: "unhandled_request_error",
      requestId,
      routeKey: event.routeKey,
      ...safeUnexpectedError(error),
    }));
    return errorResponse(
      500,
      requestId,
      "internal_error",
      "The request could not be completed.",
      true,
    );
  }
}

export const handler: APIGatewayProxyHandlerV2 = async (event) => handleRequest(event);
