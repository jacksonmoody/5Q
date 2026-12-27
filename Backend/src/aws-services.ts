import { createHash } from "node:crypto";
import { getSignedCookies } from "@aws-sdk/cloudfront-signer";
import {
  CreatePlatformEndpointCommand,
  DeleteEndpointCommand,
  GetEndpointAttributesCommand,
  PublishCommand,
  SetEndpointAttributesCommand,
  SNSClient,
} from "@aws-sdk/client-sns";
import {
  DeleteObjectCommand,
  PutObjectCommand,
  S3Client,
  S3ServiceException,
} from "@aws-sdk/client-s3";
import { getSignedUrl } from "@aws-sdk/s3-request-presigner";
import { avatarUploadTarget, ownedAvatarKey } from "./avatar.js";
import type {
  CompleteUploadRequest,
  CreateAvatarUploadRequest,
  CreateUploadRequest,
} from "./contracts.js";
import type { RuntimeConfig } from "./runtime-config.js";
import type { SecureParameterProvider } from "./security.js";

export interface UploadDescriptor {
  readonly url: string;
  readonly method: "PUT";
  readonly expiresAt: string;
  readonly requiredHeaders: Record<string, string>;
}

export class ChecksumBoundUploadSigner {
  public constructor(
    private readonly config: Pick<
      RuntimeConfig,
      "mediaBucketName" | "uploadUrlTtlSeconds"
    >,
    private readonly client = new S3Client({}),
  ) {}

  // Only the API can write this sidecar, and only after freezeUpload has
  // reserved the final byte count. Its creation wakes the existing validator.
  public async complete(incomingKey: string, request: CompleteUploadRequest): Promise<void> {
    const body = Buffer.from(JSON.stringify(request));
    try {
      await this.client.send(new PutObjectCommand({
        Bucket: this.config.mediaBucketName,
        Key: `${incomingKey}.parts`,
        Body: body,
        ContentType: "application/json",
        ChecksumSHA256: createHash("sha256").update(body).digest("base64"),
        IfNoneMatch: "*",
        ServerSideEncryption: "AES256",
      }));
    } catch (error) {
      // The first completion may have succeeded even if its response was lost.
      if (!(error instanceof S3ServiceException && error.$metadata.httpStatusCode === 412)) {
        throw error;
      }
    }
  }

  public async sign(
    key: string,
    request: CreateUploadRequest,
  ): Promise<UploadDescriptor> {
    const checksumBase64 = Buffer.from(request.checksumSha256, "hex").toString("base64");
    const requiredHeaders: Record<string, string> = {
      "content-length": String(request.byteLength),
      "content-type": "video/mp4",
      "if-none-match": "*",
      "x-amz-checksum-sha256": checksumBase64,
      "x-amz-server-side-encryption": "AES256",
    };
    const command = new PutObjectCommand({
      Bucket: this.config.mediaBucketName,
      Key: key,
      ContentLength: request.byteLength,
      ContentType: requiredHeaders["content-type"],
      IfNoneMatch: requiredHeaders["if-none-match"],
      ChecksumSHA256: requiredHeaders["x-amz-checksum-sha256"],
      ServerSideEncryption: "AES256",
    });
    const url = await getSignedUrl(this.client, command, {
      expiresIn: this.config.uploadUrlTtlSeconds,
      signableHeaders: new Set(["content-length", "content-type", "if-none-match"]),
      unhoistableHeaders: new Set([
        "x-amz-checksum-sha256",
        "x-amz-server-side-encryption",
      ]),
    });
    return {
      url,
      method: "PUT",
      expiresAt: new Date(
        Date.now() + this.config.uploadUrlTtlSeconds * 1_000,
      ).toISOString(),
      requiredHeaders,
    };
  }
}

export interface AvatarUploadDescriptor {
  readonly avatarUrl: string;
  readonly upload: UploadDescriptor;
}

export class AvatarObjectStore {
  public constructor(
    private readonly config: Pick<
      RuntimeConfig,
      "mediaBucketName" | "mediaBaseUrl" | "uploadUrlTtlSeconds"
    >,
    private readonly client = new S3Client({}),
  ) {}

  public async sign(
    subject: string,
    request: CreateAvatarUploadRequest,
    revision: string,
  ): Promise<AvatarUploadDescriptor> {
    const { key, avatarUrl } = avatarUploadTarget(
      this.config.mediaBaseUrl, subject, revision, request.checksumSha256,
    );
    const checksumBase64 = Buffer.from(request.checksumSha256, "hex").toString("base64");
    const requiredHeaders: Record<string, string> = {
      "content-length": String(request.byteLength),
      "content-type": "image/jpeg",
      "x-amz-checksum-sha256": checksumBase64,
      "x-amz-server-side-encryption": "AES256",
    };
    const command = new PutObjectCommand({
      Bucket: this.config.mediaBucketName,
      Key: key,
      ContentLength: request.byteLength,
      ContentType: requiredHeaders["content-type"],
      ChecksumSHA256: requiredHeaders["x-amz-checksum-sha256"],
      ServerSideEncryption: "AES256",
    });
    const url = await getSignedUrl(this.client, command, {
      expiresIn: this.config.uploadUrlTtlSeconds,
      signableHeaders: new Set(["content-length", "content-type"]),
      unhoistableHeaders: new Set([
        "x-amz-checksum-sha256",
        "x-amz-server-side-encryption",
      ]),
    });
    const expiresAt = new Date(
      Date.now() + this.config.uploadUrlTtlSeconds * 1_000,
    ).toISOString();
    return {
      avatarUrl,
      upload: {
        url,
        method: "PUT",
        expiresAt,
        requiredHeaders,
      },
    };
  }

  public owns(subject: string, avatarUrl: string): boolean {
    return ownedAvatarKey(this.config.mediaBaseUrl, subject, avatarUrl) !== undefined;
  }

  public async remove(subject: string, avatarUrl: string): Promise<void> {
    const key = ownedAvatarKey(this.config.mediaBaseUrl, subject, avatarUrl);
    if (key === undefined) return;
    await this.client.send(new DeleteObjectCommand({
      Bucket: this.config.mediaBucketName,
      Key: key,
    }));
  }
}

export interface PlaybackCookie {
  readonly name:
    | "CloudFront-Policy"
    | "CloudFront-Signature"
    | "CloudFront-Key-Pair-Id";
  readonly value: string;
  readonly domain: string;
  readonly path: string;
  readonly expiresAt: string;
  readonly secure: true;
  readonly httpOnly: true;
}

export class CloudFrontPlaybackSigner {
  public constructor(
    private readonly config: Pick<
      RuntimeConfig,
      | "cloudFrontDomainName"
      | "cloudFrontKeyPairId"
      | "cloudFrontPrivateKeyParameterName"
      | "playbackCookieTtlSeconds"
    >,
    private readonly parameters: SecureParameterProvider,
  ) {}

  public async cookiesFor(
    reelId: string,
    mediaUrl: string,
  ): Promise<{ expiresAt: string; cookies: PlaybackCookie[] }> {
    const expiresAt = new Date(
      Date.now() + this.config.playbackCookieTtlSeconds * 1_000,
    );
    const policy = JSON.stringify({
      Statement: [
        {
          Resource: mediaUrl,
          Condition: {
            DateLessThan: {
              "AWS:EpochTime": Math.floor(expiresAt.getTime() / 1_000),
            },
          },
        },
      ],
    });
    const privateKey = await this.parameters.get(
      this.config.cloudFrontPrivateKeyParameterName,
    );
    const signed = getSignedCookies({
      keyPairId: this.config.cloudFrontKeyPairId,
      privateKey,
      policy,
    });
    const policyCookie = signed["CloudFront-Policy"];
    const signatureCookie = signed["CloudFront-Signature"];
    const keyPairCookie = signed["CloudFront-Key-Pair-Id"];
    if (
      policyCookie === undefined
      || signatureCookie === undefined
      || keyPairCookie === undefined
    ) {
      throw new Error("CloudFront signer did not return the complete cookie set");
    }
    const path = `/published/${reelId}/`;
    const common = {
      domain: this.config.cloudFrontDomainName,
      path,
      expiresAt: expiresAt.toISOString(),
      secure: true as const,
      httpOnly: true as const,
    };
    return {
      expiresAt: expiresAt.toISOString(),
      cookies: [
        {
          name: "CloudFront-Policy",
          value: policyCookie,
          ...common,
        },
        {
          name: "CloudFront-Signature",
          value: signatureCookie,
          ...common,
        },
        {
          name: "CloudFront-Key-Pair-Id",
          value: keyPairCookie,
          ...common,
        },
      ],
    };
  }
}

export type PushEnvironment = "sandbox" | "production";
export type PushEventType =
  | "follow"
  | "questionReceived"
  | "reelPublished"
  | "like"
  | "comment";

export class DeviceEndpointRegistrar {
  public constructor(
    private readonly applications: Readonly<Partial<Record<PushEnvironment, string>>>,
    private readonly client = new SNSClient({}),
  ) {}

  public async register(
    token: string,
    environment: PushEnvironment,
    existingEndpointArn: string | null,
  ): Promise<string | null> {
    const applicationArn = this.applications[environment];
    if (applicationArn === undefined) {
      return null;
    }
    if (existingEndpointArn !== null) {
      try {
        await this.reconcile(existingEndpointArn, token);
        return existingEndpointArn;
      } catch (error) {
        if (!(error instanceof Error) || error.name !== "NotFoundException") {
          throw error;
        }
      }
    }
    const result = await this.client.send(new CreatePlatformEndpointCommand({
      PlatformApplicationArn: applicationArn,
      Token: token,
    }));
    if (result.EndpointArn === undefined) {
      throw new Error("SNS did not return a platform endpoint ARN");
    }
    await this.reconcile(result.EndpointArn, token);
    return result.EndpointArn;
  }

  private async reconcile(endpointArn: string, token: string): Promise<void> {
    const current = await this.client.send(new GetEndpointAttributesCommand({
      EndpointArn: endpointArn,
    }));
    if (
      current.Attributes?.["Enabled"] !== "true"
      || current.Attributes?.["Token"] !== token
    ) {
      await this.client.send(new SetEndpointAttributesCommand({
        EndpointArn: endpointArn,
        Attributes: { Enabled: "true", Token: token },
      }));
    }
  }

  public async remove(endpointArn: string | null): Promise<void> {
    if (endpointArn === null) {
      return;
    }
    await this.client.send(new DeleteEndpointCommand({ EndpointArn: endpointArn }));
  }
}

// Only the first part of a public display name belongs on the lock screen.
// Skip contact details, control characters and excessively long unbroken names.
function pushActorName(displayName: string | null): string {
  const first = displayName?.trim().split(/[\s\u200B]+/u, 1)[0];
  if (!first || !/\p{L}/u.test(first) || /[\p{Cc}\p{Bidi_Control}@:/]|\.\p{L}/u.test(first)
    || Array.from(first).length > 40) {
    return "Someone";
  }
  return first;
}

export class PushNotifier {
  private readonly allowedEndpointPrefixes: readonly string[];

  public constructor(
    applications: Readonly<Partial<Record<PushEnvironment, string>>>,
    private readonly client = new SNSClient({}),
  ) {
    this.allowedEndpointPrefixes = Object.values(applications).map((arn) =>
      `${arn.replace(":app/", ":endpoint/")}/`
    );
  }

  public async publish(
    endpointArns: readonly string[],
    eventType: PushEventType,
    deepLink: string,
    actorDisplayName: string | null = null,
  ): Promise<void> {
    if (this.allowedEndpointPrefixes.length === 0) {
      return;
    }
    const actor = pushActorName(actorDisplayName);
    const bodyByType: Record<PushEventType, string> = {
      follow: `${actor} started following you!`,
      questionReceived: `${actor} asked you a new question!`,
      reelPublished: `${actor} answered your question!`,
      like: `${actor} liked your video!`,
      comment: `${actor} commented on your video!`,
    };
    const body = bodyByType[eventType];
    if (!/^fiveq:\/\/(?:profiles\/[0-9a-f-]+|questions\/[0-9a-f-]+|reels\/[0-9a-f-]+)$/iu.test(deepLink)) {
      throw new Error("Push deep link is not an allowed 5Q destination");
    }
    const apnsPayload = JSON.stringify({
      aps: { alert: { title: "5Q", body }, sound: "default" },
      fiveq: { type: eventType },
      deepLink,
    });
    const message = JSON.stringify({
      default: body,
      APNS: apnsPayload,
      APNS_SANDBOX: apnsPayload,
    });
    const targets = [...new Set(endpointArns)].filter((arn) =>
      this.allowedEndpointPrefixes.some((prefix) => arn.startsWith(prefix))
    );
    await Promise.allSettled(targets.map(async (targetArn) => {
      await this.client.send(new PublishCommand({
        TargetArn: targetArn,
        MessageStructure: "json",
        Message: message,
      }));
    }));
  }
}
