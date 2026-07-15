import { z } from "zod";

const runtimeConfigSchema = z.object({
  databaseName: z.string().min(1),
  databaseSchema: z.literal("app"),
  auroraClusterArn: z.string().startsWith("arn:aws:rds:"),
  databaseSecretArn: z.string().startsWith("arn:aws:secretsmanager:"),
  mediaBucketName: z.string().min(3),
  mediaBaseUrl: z.string().url(),
  cloudFrontDomainName: z.string().min(1),
  cloudFrontKeyPairId: z.string().min(1),
  cloudFrontPrivateKeyParameterName: z.string().min(1),
  contactPepperParameterName: z.string().min(1),
  snsSandboxPlatformApplicationArn: z.string().startsWith("arn:aws:sns:").optional(),
  snsProductionPlatformApplicationArn: z.string().startsWith("arn:aws:sns:").optional(),
  uploadUrlTtlSeconds: z.coerce.number().int().min(60).max(900).default(600),
  playbackCookieTtlSeconds: z.coerce.number().int().min(60).max(900).default(900),
  publishLeaseSeconds: z.coerce.number().int().min(300).max(7_200).default(1_800),
  uploadLeaseSeconds: z.coerce.number().int().min(1_800).max(14_400).default(7_200),
  validationClaimLeaseSeconds: z.coerce.number().int().min(30).max(300).default(90),
  maxReelBytes: z.coerce.number().int().positive().default(500 * 1_024 * 1_024),
  maxUserPublishedBytes: z.coerce.number().int().positive().default(1_024 * 1_024 * 1_024),
  maxAccountPublishedBytes: z.coerce.number().int().positive().default(25 * 1_024 * 1_024 * 1_024),
});

export type RuntimeConfig = z.infer<typeof runtimeConfigSchema>;

let cachedConfig: RuntimeConfig | undefined;

export function runtimeConfig(): RuntimeConfig {
  cachedConfig ??= runtimeConfigSchema.parse({
    databaseName: process.env["DATABASE_NAME"],
    databaseSchema: process.env["DATABASE_SCHEMA"],
    auroraClusterArn: process.env["AURORA_CLUSTER_ARN"],
    databaseSecretArn: process.env["DATABASE_SECRET_ARN"],
    mediaBucketName: process.env["MEDIA_BUCKET_NAME"],
    mediaBaseUrl: process.env["MEDIA_BASE_URL"],
    cloudFrontDomainName: process.env["CLOUDFRONT_DOMAIN_NAME"],
    cloudFrontKeyPairId: process.env["CLOUDFRONT_KEY_PAIR_ID"],
    cloudFrontPrivateKeyParameterName:
      process.env["CLOUDFRONT_PRIVATE_KEY_PARAMETER_NAME"],
    contactPepperParameterName: process.env["CONTACT_PEPPER_PARAMETER_NAME"],
    snsSandboxPlatformApplicationArn:
      process.env["SNS_SANDBOX_PLATFORM_APPLICATION_ARN"] || undefined,
    snsProductionPlatformApplicationArn:
      process.env["SNS_PRODUCTION_PLATFORM_APPLICATION_ARN"] || undefined,
    uploadUrlTtlSeconds: process.env["UPLOAD_URL_TTL_SECONDS"],
    playbackCookieTtlSeconds: process.env["PLAYBACK_COOKIE_TTL_SECONDS"],
    publishLeaseSeconds: process.env["PUBLISH_LEASE_SECONDS"],
    uploadLeaseSeconds: process.env["UPLOAD_LEASE_SECONDS"],
    validationClaimLeaseSeconds: process.env["VALIDATION_CLAIM_LEASE_SECONDS"],
    maxReelBytes: process.env["MAX_REEL_BYTES"],
    maxUserPublishedBytes: process.env["MAX_USER_PUBLISHED_BYTES"],
    maxAccountPublishedBytes: process.env["MAX_ACCOUNT_PUBLISHED_BYTES"],
  });
  return cachedConfig;
}

export function resetRuntimeConfigForTests(): void {
  cachedConfig = undefined;
}
