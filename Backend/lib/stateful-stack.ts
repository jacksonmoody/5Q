import {
  CfnOutput,
  Duration,
  RemovalPolicy,
  Stack,
  Validations,
  type StackProps,
} from "aws-cdk-lib";
import { CfnUserPool, CfnUserPoolClient } from "aws-cdk-lib/aws-cognito";
import {
  BlockPublicAccess,
  Bucket,
  BucketEncryption,
} from "aws-cdk-lib/aws-s3";
import type { Construct } from "constructs";

// Cognito uses the same code template for sign-up and password recovery.
const verificationEmailHtml = `
<!doctype html>
<html lang="en">
  <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <title>Your 5Q code</title>
  </head>
  <body style="margin:0;background:#f6fafc;color:#14212b;font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',sans-serif;">
    <div style="display:none;max-height:0;overflow:hidden;opacity:0;">Your verification code for 5Q is inside.</div>
    <table role="presentation" width="100%" cellspacing="0" cellpadding="0" style="background:#f6fafc;padding:32px 16px;">
      <tr>
        <td align="center">
          <table role="presentation" width="100%" cellspacing="0" cellpadding="0" style="max-width:520px;background:#ffffff;border:1px solid #d8e3e9;border-radius:20px;overflow:hidden;">
            <tr>
              <td style="padding:32px 32px 12px;text-align:center;">
                <div style="display:inline-block;background:#2b78b7;color:#ffffff;font-size:22px;font-weight:800;line-height:48px;width:48px;height:48px;border-radius:14px;">5Q</div>
              </td>
            </tr>
            <tr>
              <td style="padding:12px 32px 32px;text-align:center;">
                <h1 style="margin:0 0 12px;font-size:26px;line-height:1.25;">Your 5Q code</h1>
                <p style="margin:0;color:#607383;font-size:16px;line-height:1.6;">Enter this code in the 5Q app to continue.</p>
                <div style="margin:28px 0;padding:18px 8px;background:#eef6fb;border:1px solid #c7deed;border-radius:14px;color:#14212b;font-size:32px;font-weight:800;letter-spacing:5px;line-height:1.2;white-space:nowrap;">{####}</div>
                <p style="margin:0;color:#607383;font-size:14px;line-height:1.6;">Keep this code private. If you did not request it, you can ignore this email.</p>
              </td>
            </tr>
          </table>
          <p style="margin:18px 0 0;color:#607383;font-size:12px;line-height:1.5;">5Q &middot; <a href="https://www.5q.io/support/" style="color:#44657d;">Support</a></p>
        </td>
      </tr>
    </table>
  </body>
</html>
`.trim();

export interface StatefulStackProps extends StackProps {
  readonly mediaBucketName: string;
  readonly emailSendingAccount?: "COGNITO_DEFAULT" | "DEVELOPER";
}

export class StatefulStack extends Stack {
  public readonly userPoolId: string;
  public readonly userPoolClientId: string;
  public readonly mediaBucketName: string;

  public constructor(scope: Construct, id: string, props: StatefulStackProps) {
    super(scope, id, props);

    // Set -c emailSendingAccount=DEVELOPER once SES has production access.
    // The built-in sender already delivers our pool's verification template.
    const emailSendingAccount = props.emailSendingAccount ?? "COGNITO_DEFAULT";
    const useSes = emailSendingAccount === "DEVELOPER";
    const userPool = new CfnUserPool(this, "EmailUserPool", {
      userPoolName: "fiveq-production-email-users",
      userPoolTier: "ESSENTIALS",
      deletionProtection: "ACTIVE",
      usernameAttributes: ["email"],
      usernameConfiguration: {
        caseSensitive: false,
      },
      autoVerifiedAttributes: ["email"],
      userAttributeUpdateSettings: {
        attributesRequireVerificationBeforeUpdate: ["email"],
      },
      accountRecoverySetting: {
        recoveryMechanisms: [
          {
            name: "verified_email",
            priority: 1,
          },
        ],
      },
      emailConfiguration: {
        emailSendingAccount,
        ...(useSes ? { from: "5Q <noreply@5q.io>" } : {}),
        // The verified address has an SES sending-authorization policy scoped
        // to this account's production Cognito user pool.
        sourceArn: this.formatArn({
          service: "ses",
          resource: "identity",
          resourceName: "noreply@5q.io",
        }),
      },
      verificationMessageTemplate: {
        defaultEmailOption: "CONFIRM_WITH_CODE",
        emailSubject: "Your 5Q verification code",
        emailMessage: verificationEmailHtml,
      },
      mfaConfiguration: "OFF",
      adminCreateUserConfig: {
        allowAdminCreateUserOnly: false,
      },
      policies: {
        passwordPolicy: {
          minimumLength: 12,
          requireLowercase: true,
          requireNumbers: true,
          requireSymbols: true,
          requireUppercase: true,
        },
        signInPolicy: {
          allowedFirstAuthFactors: ["PASSWORD"],
        },
      },
      userPoolTags: {
        Project: "5Q",
        Environment: "production",
      },
    });
    userPool.applyRemovalPolicy(RemovalPolicy.RETAIN);
    Validations.of(userPool).acknowledge({
      id: "AwsSolutions-COG2",
      reason: "Public sign-up requires a verified email and strong password.",
    });
    Validations.of(userPool).acknowledge({
      id: "AwsSolutions-COG8",
      reason:
        "Cognito Essentials supports the production USER_AUTH flow within the Free Plan allowance.",
    });

    const appClient = new CfnUserPoolClient(this, "EmailIOSClient", {
      clientName: "fiveq-ios",
      userPoolId: userPool.ref,
      generateSecret: false,
      explicitAuthFlows: ["ALLOW_USER_AUTH"],
      preventUserExistenceErrors: "ENABLED",
      enableTokenRevocation: true,
      accessTokenValidity: 60,
      idTokenValidity: 60,
      refreshTokenValidity: 30,
      tokenValidityUnits: {
        accessToken: "minutes",
        idToken: "minutes",
        refreshToken: "days",
      },
      refreshTokenRotation: {
        feature: "ENABLED",
        retryGracePeriodSeconds: 10,
      },
    });

    this.userPoolId = userPool.ref;
    this.userPoolClientId = appClient.ref;

    const mediaBucket = new Bucket(this, "MediaBucket", {
      bucketName: props.mediaBucketName,
      blockPublicAccess: BlockPublicAccess.BLOCK_ALL,
      encryption: BucketEncryption.S3_MANAGED,
      versioned: true,
      removalPolicy: RemovalPolicy.RETAIN,
      autoDeleteObjects: false,
      lifecycleRules: [
        {
          id: "ExpireIncomingAfterOneDay",
          prefix: "incoming/",
          expiration: Duration.days(1),
        },
        {
          id: "ExpireNoncurrentVersionsAfterSevenDays",
          noncurrentVersionExpiration: Duration.days(7),
        },
      ],
    });
    Validations.of(mediaBucket).acknowledge({
      id: "AwsSolutions-S1",
      reason:
        "Server access logging is intentionally omitted for the controlled prototype.",
    });
    Validations.of(mediaBucket).acknowledge({
      id: "AwsSolutions-S10",
      reason:
        "The single bucket policy, including the TLS-only deny, is owned by the dependent stateless edge stack so CloudFront OAC can reference its distribution.",
    });

    this.mediaBucketName = mediaBucket.bucketName;

    new CfnOutput(this, "UserPoolId", { value: this.userPoolId });
    new CfnOutput(this, "UserPoolClientId", {
      value: this.userPoolClientId,
    });
    new CfnOutput(this, "MediaBucketName", { value: this.mediaBucketName });
  }
}
