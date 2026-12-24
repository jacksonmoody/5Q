import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import type { App } from "aws-cdk-lib";
import { z } from "zod";

const deploymentConfigSchema = z.object({
  account: z.string().regex(/^\d{12}$/),
  region: z.literal("us-east-1"),
  emailSendingAccount: z.enum(["COGNITO_DEFAULT", "DEVELOPER"]).default("COGNITO_DEFAULT"),
  auroraClusterArn: z.string().startsWith("arn:aws:rds:"),
  databaseSecretArn: z.string().startsWith("arn:aws:secretsmanager:"),
  cloudFrontPublicKeyPath: z.string().min(1),
  apiDomainName: z.literal("api.5q.io").optional(),
  apiCertificateArn: z.string().startsWith("arn:aws:acm:").optional(),
  webCertificateArn: z.string().startsWith("arn:aws:acm:").optional(),
  snsSandboxPlatformApplicationArn: z.string().startsWith("arn:aws:sns:").optional(),
  snsProductionPlatformApplicationArn: z.string().startsWith("arn:aws:sns:").optional(),
}).superRefine((value, context) => {
  const expectedPrefixes = [
    {
      key: "auroraClusterArn" as const,
      prefix: `arn:aws:rds:${value.region}:${value.account}:cluster:`,
    },
    {
      key: "databaseSecretArn" as const,
      prefix: `arn:aws:secretsmanager:${value.region}:${value.account}:secret:`,
    },
  ];

  for (const { key, prefix } of expectedPrefixes) {
    if (!value[key].startsWith(prefix)) {
      context.addIssue({
        code: "custom",
        message: `Must belong to account ${value.account} in the production environment`,
        path: [key],
      });
    }
  }
  if ((value.apiDomainName === undefined) !== (value.apiCertificateArn === undefined)) {
    context.addIssue({
      code: "custom",
      message: "apiDomainName and apiCertificateArn must be configured together",
      path: [value.apiDomainName === undefined ? "apiDomainName" : "apiCertificateArn"],
    });
  }
  if (
    value.apiCertificateArn !== undefined
    && !value.apiCertificateArn.startsWith(
      `arn:aws:acm:${value.region}:${value.account}:certificate/`,
    )
  ) {
    context.addIssue({
      code: "custom",
      message: `Must belong to account ${value.account} in the production environment`,
      path: ["apiCertificateArn"],
    });
  }
  if (
    value.webCertificateArn !== undefined
    && !value.webCertificateArn.startsWith(
      `arn:aws:acm:${value.region}:${value.account}:certificate/`,
    )
  ) {
    context.addIssue({
      code: "custom",
      message: `Must belong to account ${value.account} in the production environment`,
      path: ["webCertificateArn"],
    });
  }
  for (const [key, platform] of [
    ["snsSandboxPlatformApplicationArn", "APNS_SANDBOX"],
    ["snsProductionPlatformApplicationArn", "APNS"],
  ] as const) {
    const arn = value[key];
    const prefix = `arn:aws:sns:${value.region}:${value.account}:app/${platform}/`;
    const applicationName = arn?.slice(prefix.length);
    if (
      arn !== undefined
      && (
        !arn.startsWith(prefix)
        || applicationName === undefined
        || applicationName.length === 0
        || applicationName.includes("/")
      )
    ) {
      context.addIssue({
        code: "custom",
        message: `Must be an APNs platform application in account ${value.account}`,
        path: [key],
      });
    }
  }
});

export type DeploymentConfig = z.infer<typeof deploymentConfigSchema>;

export interface LoadedDeploymentConfig extends DeploymentConfig {
  readonly cloudFrontPublicKeyPem: string;
}

export function deploymentConfigFrom(app: App): LoadedDeploymentConfig {
  const config = deploymentConfigSchema.parse({
    account: app.node.tryGetContext("account"),
    region: app.node.tryGetContext("region") ?? "us-east-1",
    emailSendingAccount: app.node.tryGetContext("emailSendingAccount"),
    auroraClusterArn: app.node.tryGetContext("auroraClusterArn"),
    databaseSecretArn: app.node.tryGetContext("databaseSecretArn"),
    cloudFrontPublicKeyPath: app.node.tryGetContext("cloudFrontPublicKeyPath"),
    apiDomainName: app.node.tryGetContext("apiDomainName"),
    apiCertificateArn: app.node.tryGetContext("apiCertificateArn"),
    webCertificateArn: app.node.tryGetContext("webCertificateArn"),
    snsSandboxPlatformApplicationArn:
      app.node.tryGetContext("snsSandboxPlatformApplicationArn") || undefined,
    snsProductionPlatformApplicationArn:
      app.node.tryGetContext("snsProductionPlatformApplicationArn") || undefined,
  });
  const cloudFrontPublicKeyPem = readFileSync(
    resolve(config.cloudFrontPublicKeyPath),
    "utf8",
  ).trim();
  if (!cloudFrontPublicKeyPem.includes("BEGIN PUBLIC KEY")) {
    throw new Error("cloudFrontPublicKeyPath must contain a PEM public key");
  }
  return { ...config, cloudFrontPublicKeyPem };
}
