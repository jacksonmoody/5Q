import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import test from "node:test";
import { runInNewContext } from "node:vm";
import { App } from "aws-cdk-lib";
import { Capture, Match, Template } from "aws-cdk-lib/assertions";
import { deploymentConfigFrom } from "../lib/deployment-config.js";
import { StatefulStack } from "../lib/stateful-stack.js";
import { StatelessStack } from "../lib/stateless-stack.js";
import {
  FIVEQ_SHARE_HOST,
  FIVEQ_WEB_HOST,
  WebStack,
} from "../lib/web-stack.js";

const environment = { account: "111111111111", region: "us-east-1" };

const testContext = {
  account: environment.account,
  region: environment.region,
  auroraClusterArn:
    "arn:aws:rds:us-east-1:111111111111:cluster:fiveq-production",
  databaseSecretArn:
    "arn:aws:secretsmanager:us-east-1:111111111111:secret:fiveq/production/data-api-app-ABCDEF",
  cloudFrontPublicKeyPath: resolve("config/cloudfront-public-key.pem"),
  apiDomainName: "api.5q.io",
  apiCertificateArn:
    "arn:aws:acm:us-east-1:111111111111:certificate/11111111-1111-1111-1111-111111111111",
  webCertificateArn:
    "arn:aws:acm:us-east-1:111111111111:certificate/22222222-2222-2222-2222-222222222222",
};

test("deployment configuration rejects a second AWS Region", () => {
  const app = new App({
    context: { ...testContext, region: "us-west-2" },
  });

  assert.throws(() => deploymentConfigFrom(app));
});

test("deployment configuration rejects cross-account resource ARNs", () => {
  const app = new App({
    context: {
      ...testContext,
      databaseSecretArn:
        "arn:aws:secretsmanager:us-east-1:222222222222:secret:fiveq/production/data-api-app-ABCDEF",
    },
  });

  assert.throws(() => deploymentConfigFrom(app));
});

test("deployment configuration rejects a cross-account API certificate", () => {
  const app = new App({
    context: {
      ...testContext,
      apiCertificateArn:
        "arn:aws:acm:us-east-1:222222222222:certificate/22222222-2222-2222-2222-222222222222",
    },
  });

  assert.throws(() => deploymentConfigFrom(app));
});

test("deployment configuration rejects a cross-account web certificate", () => {
  const app = new App({
    context: {
      ...testContext,
      webCertificateArn:
        "arn:aws:acm:us-east-1:222222222222:certificate/22222222-2222-2222-2222-222222222222",
    },
  });

  assert.throws(() => deploymentConfigFrom(app));
});

test("deployment configuration requires both custom-domain values", () => {
  const missingCertificate = new App({
    context: { ...testContext, apiCertificateArn: undefined },
  });
  const missingDomain = new App({
    context: { ...testContext, apiDomainName: undefined },
  });

  assert.throws(() => deploymentConfigFrom(missingCertificate));
  assert.throws(() => deploymentConfigFrom(missingDomain));
});

test("deployment configuration rejects swapped APNs environments", () => {
  const sandboxUsingProductionArn = new App({
    context: {
      ...testContext,
      snsSandboxPlatformApplicationArn:
        "arn:aws:sns:us-east-1:111111111111:app/APNS/fiveq-production",
    },
  });
  const productionUsingSandboxArn = new App({
    context: {
      ...testContext,
      snsProductionPlatformApplicationArn:
        "arn:aws:sns:us-east-1:111111111111:app/APNS_SANDBOX/fiveq-sandbox",
    },
  });

  assert.throws(() => deploymentConfigFrom(sandboxUsingProductionArn));
  assert.throws(() => deploymentConfigFrom(productionUsingSandboxArn));
});

test("stateful stack permits public email and password sign-up", () => {
  const app = new App({ context: testContext });
  const stack = new StatefulStack(app, "Stateful", {
    env: environment,
    mediaBucketName: "fiveq-production-media-111111111111",
    emailSendingAccount: deploymentConfigFrom(app).emailSendingAccount,
  });
  const template = Template.fromStack(stack);

  template.resourceCountIs("AWS::Cognito::UserPool", 1);
  assert.deepEqual(
    Object.keys(template.findResources("AWS::Cognito::UserPool")),
    ["EmailUserPool"],
  );
  template.hasResourceProperties("AWS::Cognito::UserPool", {
    UserPoolName: "fiveq-production-email-users",
    UserPoolTags: {
      Environment: "production",
      Project: "5Q",
    },
    AdminCreateUserConfig: {
      AllowAdminCreateUserOnly: false,
      InviteMessageTemplate: Match.absent(),
    },
    UserPoolTier: "ESSENTIALS",
    DeletionProtection: "ACTIVE",
    MfaConfiguration: "OFF",
    UsernameAttributes: ["email"],
    UsernameConfiguration: { CaseSensitive: false },
    AutoVerifiedAttributes: ["email"],
    EmailConfiguration: {
      EmailSendingAccount: "COGNITO_DEFAULT",
      From: Match.absent(),
      SourceArn: {
        "Fn::Join": [
          "",
          [
            "arn:",
            { Ref: "AWS::Partition" },
            ":ses:us-east-1:111111111111:identity/noreply@5q.io",
          ],
        ],
      },
    },
    AccountRecoverySetting: {
      RecoveryMechanisms: [{ Name: "verified_email", Priority: 1 }],
    },
    UserAttributeUpdateSettings: {
      AttributesRequireVerificationBeforeUpdate: ["email"],
    },
    VerificationMessageTemplate: {
      DefaultEmailOption: "CONFIRM_WITH_CODE",
      EmailMessage: Match.stringLikeRegexp("Your 5Q code[\\s\\S]*\\{####\\}"),
      EmailSubject: "Your 5Q verification code",
    },
    SmsConfiguration: Match.absent(),
    Policies: {
      PasswordPolicy: {
        MinimumLength: 12,
        RequireLowercase: true,
        RequireNumbers: true,
        RequireSymbols: true,
        RequireUppercase: true,
        TemporaryPasswordValidityDays: Match.absent(),
      },
      SignInPolicy: { AllowedFirstAuthFactors: ["PASSWORD"] },
    },
  });
  template.hasResource("AWS::Cognito::UserPool", {
    DeletionPolicy: "Retain",
    UpdateReplacePolicy: "Retain",
  });
  assert.deepEqual(
    Object.keys(template.findResources("AWS::Cognito::UserPoolClient")),
    ["EmailIOSClient"],
  );
  template.hasResourceProperties("AWS::Cognito::UserPoolClient", {
    AccessTokenValidity: 60,
    IdTokenValidity: 60,
    RefreshTokenValidity: 30,
    GenerateSecret: false,
    ExplicitAuthFlows: ["ALLOW_USER_AUTH"],
    PreventUserExistenceErrors: "ENABLED",
    RefreshTokenRotation: {
      Feature: "ENABLED",
      RetryGracePeriodSeconds: 10,
    },
  });
});

test("SES uses one branded code template for confirmation and recovery", () => {
  const app = new App({
    context: { ...testContext, emailSendingAccount: "DEVELOPER" },
  });
  const stack = new StatefulStack(app, "Stateful", {
    env: environment,
    mediaBucketName: "fiveq-production-media-111111111111",
    emailSendingAccount: deploymentConfigFrom(app).emailSendingAccount,
  });
  const template = Template.fromStack(stack);
  const message = new Capture();
  template.hasResourceProperties("AWS::Cognito::UserPool", {
    EmailConfiguration: {
      EmailSendingAccount: "DEVELOPER",
      From: "5Q <noreply@5q.io>",
      SourceArn: Match.anyValue(),
    },
    VerificationMessageTemplate: {
      DefaultEmailOption: "CONFIRM_WITH_CODE",
      EmailMessage: message,
      EmailSubject: "Your 5Q verification code",
    },
  });
  assert.match(message.asString(), /Your 5Q code[\s\S]*\{####\}/);
  assert.doesNotMatch(message.asString(), /creating your account|sign[- ]?up/i);
  assert.equal(message.asString().split("{####}").length, 2);
});

test("stateless stack uses a protected HTTP API and Node.js 24 arm64", () => {
  const app = new App();
  const stack = new StatelessStack(app, "Stateless", {
    env: environment,
    userPoolId: "us-east-1_test",
    userPoolClientId: "testclient",
    auroraClusterArn:
      "arn:aws:rds:us-east-1:111111111111:cluster:fiveq-production",
    databaseSecretArn:
      "arn:aws:secretsmanager:us-east-1:111111111111:secret:fiveq/production/data-api-app-ABCDEF",
    mediaBucketName: "fiveq-production-media-111111111111",
    cloudFrontPublicKeyPem: "-----BEGIN PUBLIC KEY-----\ntest\n-----END PUBLIC KEY-----",
    apiDomainName: "api.5q.io",
    apiCertificateArn:
      "arn:aws:acm:us-east-1:111111111111:certificate/11111111-1111-1111-1111-111111111111",
  });
  const template = Template.fromStack(stack);

  template.hasResourceProperties("AWS::Lambda::Function", {
    FunctionName: "fiveq-production-api",
    Runtime: "nodejs24.x",
    Architectures: ["arm64"],
    MemorySize: 512,
    Timeout: 27,
    EphemeralStorage: { Size: 512 },
    ReservedConcurrentExecutions: Match.absent(),
    VpcConfig: Match.absent(),
    Environment: {
      Variables: Match.objectLike({
        APP_ENV: "production",
        PUBLISH_LEASE_SECONDS: "1800",
        UPLOAD_LEASE_SECONDS: "7200",
        VALIDATION_CLAIM_LEASE_SECONDS: "90",
      }),
    },
  });
  template.hasResourceProperties("AWS::ApiGatewayV2::Api", {
    DisableExecuteApiEndpoint: true,
    Name: "fiveq-production-api",
  });
  template.hasResourceProperties("AWS::ApiGatewayV2::Integration", {
    IntegrationType: "AWS_PROXY",
    TimeoutInMillis: Match.absent(), // Keep the HTTP API's 30-second default.
  });
  template.hasResourceProperties("AWS::ApiGatewayV2::DomainName", {
    DomainName: "api.5q.io",
    DomainNameConfigurations: [{
      CertificateArn:
        "arn:aws:acm:us-east-1:111111111111:certificate/11111111-1111-1111-1111-111111111111",
      EndpointType: "REGIONAL",
      IpAddressType: "dualstack",
      SecurityPolicy: "TLS_1_2",
    }],
  });
  template.hasResourceProperties("AWS::ApiGatewayV2::ApiMapping", {
    ApiId: Match.anyValue(),
    DomainName: Match.anyValue(),
    Stage: Match.anyValue(),
    ApiMappingKey: Match.absent(),
  });
  template.hasResourceProperties("AWS::ApiGatewayV2::Route", {
    RouteKey: "GET /v1/health",
    AuthorizationType: "NONE",
  });
  template.hasResourceProperties("AWS::ApiGatewayV2::Route", {
    RouteKey: "POST /v1/me/avatar-upload",
    AuthorizationType: "JWT",
  });
  for (const routeKey of [
    "GET /v1/profiles/{id}/followers",
    "GET /v1/profiles/{id}/following",
    "GET /v1/questions/answerable",
    "POST /v1/questions/{id}/decline",
    "POST /v1/reel-publish-attempts/{id}/parts",
    "POST /v1/reel-publish-attempts/{id}/complete",
    "POST /v1/reel-publish-attempts/{id}/upload",
    "PUT /v1/reels/{id}/like",
    "DELETE /v1/reels/{id}/like",
    "GET /v1/reels/{id}/comments",
    "POST /v1/reels/{id}/comments",
    "POST /v1/reels/{id}/views",
    "POST /v1/reels/{id}/shares",
  ]) {
    template.hasResourceProperties("AWS::ApiGatewayV2::Route", {
      RouteKey: routeKey,
      AuthorizationType: "JWT",
    });
  }
  template.hasResourceProperties("AWS::ApiGatewayV2::Stage", {
    AutoDeploy: true,
    StageName: "$default",
    AccessLogSettings: Match.absent(),
    DefaultRouteSettings: {
      ThrottlingBurstLimit: 20,
      ThrottlingRateLimit: 10,
    },
    RouteSettings: {
      "POST /v1/contacts/matches": {
        ThrottlingBurstLimit: 2,
        ThrottlingRateLimit: 1,
      },
    },
  });
  const synthesized = template.toJSON() as {
    Resources: Record<string, {
      Type: string;
      DependsOn?: string | string[];
      Properties?: { RouteKey?: string };
    }>;
  };
  const routeKeys = Object.values(synthesized.Resources)
    .filter((resource) => resource.Type === "AWS::ApiGatewayV2::Route")
    .map((resource) => resource.Properties?.RouteKey);
  assert.ok(routeKeys.includes("GET /v1/questions/answerable"));
  assert.equal(routeKeys.includes("GET /v1/questions/inbox"), false);
  assert.equal(routeKeys.includes("POST /v1/questions/{id}/withdraw"), false);
  assert.equal(routeKeys.includes("GET /v1/notifications"), false);
  const contactRouteId = Object.entries(synthesized.Resources).find(
    ([, resource]) =>
      resource.Type === "AWS::ApiGatewayV2::Route"
      && resource.Properties?.RouteKey === "POST /v1/contacts/matches",
  )?.[0];
  assert.ok(contactRouteId !== undefined);
  const stage = synthesized.Resources["DefaultStage"];
  assert.ok(stage !== undefined);
  const dependencies = Array.isArray(stage.DependsOn)
    ? stage.DependsOn
    : [stage.DependsOn].filter((value): value is string => value !== undefined);
  assert.ok(dependencies.includes(contactRouteId));
  template.hasOutput("ApiBaseUrl", { Value: "https://api.5q.io" });
  assert.equal(
    (template.toJSON() as { Outputs?: Record<string, unknown> }).Outputs
      ?.["ApiExecuteUrl"],
    undefined,
  );
  template.hasResourceProperties("AWS::IAM::Role", {
    ManagedPolicyArns: Match.absent(),
  });
  template.hasResourceProperties("AWS::IAM::Policy", {
    PolicyDocument: {
      Statement: Match.arrayWith([
        {
          Action: [
            "rds-data:ExecuteStatement",
            "rds-data:BeginTransaction",
            "rds-data:CommitTransaction",
            "rds-data:RollbackTransaction",
          ],
          Effect: "Allow",
          Resource:
            "arn:aws:rds:us-east-1:111111111111:cluster:fiveq-production",
        },
        {
          Action: [
            "secretsmanager:GetSecretValue",
            "secretsmanager:DescribeSecret",
          ],
          Effect: "Allow",
          Resource:
            "arn:aws:secretsmanager:us-east-1:111111111111:secret:fiveq/production/data-api-app-ABCDEF",
        },
      ]),
    },
  });
  const renderedTemplate = JSON.stringify(template.toJSON());
  for (const suffix of [".mp4", ".mp4.parts"]) {
    assert.ok(renderedTemplate.includes(`"Value":"${suffix}"`));
  }
  assert.ok(!renderedTemplate.includes('"Value":".part"'));
  assert.match(renderedTemplate, /avatars\/\*/u);
  assert.match(renderedTemplate, /s3:PutObject/u);
  assert.match(renderedTemplate, /s3:DeleteObject/u);
  template.hasResourceProperties("AWS::CloudFront::CachePolicy", {
    CachePolicyConfig: {
      Name: "fiveq-production-immutable-avatars",
      ParametersInCacheKeyAndForwardedToOrigin: {
        QueryStringsConfig: {
          QueryStringBehavior: "whitelist",
          QueryStrings: ["v"],
        },
      },
    },
  });
  template.hasResourceProperties("AWS::CloudFront::Distribution", {
    DistributionConfig: {
      CacheBehaviors: Match.arrayWith([
        Match.objectLike({ PathPattern: "avatars/*" }),
      ]),
    },
  });
  assert.equal(
    Object.keys(template.findResources("AWS::RDS::DBCluster")).length,
    0,
  );
  template.resourceCountIs("AWS::Logs::LogGroup", 2);
  template.hasResourceProperties("AWS::Logs::LogGroup", {
    LogGroupName: "/aws/lambda/fiveq-production-api",
    RetentionInDays: 30,
  });
  template.hasResourceProperties("AWS::Logs::LogGroup", {
    LogGroupName: "/aws/lambda/fiveq-production-media-validator",
    RetentionInDays: 30,
  });
  assert.equal(
    Object.keys(template.findResources("AWS::CloudWatch::Alarm")).length,
    0,
  );
  assert.equal(
    Object.keys(template.findResources("AWS::Budgets::Budget")).length,
    0,
  );
});

test("APNs registration and both publishers cover the parent applications and their endpoints", () => {
  const app = new App();
  const stack = new StatelessStack(app, "StatelessWithPush", {
    env: environment,
    userPoolId: "us-east-1_test",
    userPoolClientId: "testclient",
    auroraClusterArn:
      "arn:aws:rds:us-east-1:111111111111:cluster:fiveq-production",
    databaseSecretArn:
      "arn:aws:secretsmanager:us-east-1:111111111111:secret:fiveq/production/data-api-app-ABCDEF",
    mediaBucketName: "fiveq-production-media-111111111111",
    cloudFrontPublicKeyPem: "-----BEGIN PUBLIC KEY-----\ntest\n-----END PUBLIC KEY-----",
    apiDomainName: "api.5q.io",
    apiCertificateArn:
      "arn:aws:acm:us-east-1:111111111111:certificate/11111111-1111-1111-1111-111111111111",
    snsSandboxPlatformApplicationArn:
      "arn:aws:sns:us-east-1:111111111111:app/APNS_SANDBOX/fiveq-sandbox",
    snsProductionPlatformApplicationArn:
      "arn:aws:sns:us-east-1:111111111111:app/APNS/fiveq-production",
  });
  const template = Template.fromStack(stack);
  const rendered = JSON.stringify(template.toJSON());
  const apps = [
    "arn:aws:sns:us-east-1:111111111111:app/APNS_SANDBOX/fiveq-sandbox",
    "arn:aws:sns:us-east-1:111111111111:app/APNS/fiveq-production",
  ];
  const targets = [...apps, ...apps.map(arn => arn.replace(":app/", ":endpoint/") + "/*")];
  const policies = Object.values(template.findResources("AWS::IAM::Policy"));
  for (const [action, count] of Object.entries({
    "sns:CreatePlatformEndpoint": 1,
    "sns:GetEndpointAttributes": 1,
    "sns:SetEndpointAttributes": 1,
    "sns:DeleteEndpoint": 1,
    "sns:Publish": 2,
  })) {
    const grants = policies.filter(policy =>
      policy["Properties"].PolicyDocument.Statement.some((statement: {
        Effect: string; Action: string | string[]; Resource: string | string[];
      }) => {
        if (statement.Effect !== "Allow" || ![statement.Action].flat().includes(action)) return false;
        const expected = action === "sns:CreatePlatformEndpoint" ? apps : targets;
        assert.deepEqual(new Set([statement.Resource].flat()), new Set(expected));
        return true;
      }),
    );
    assert.equal(grants.length, count, action);
  }

  assert.match(
    rendered,
    /arn:aws:sns:us-east-1:111111111111:endpoint\/APNS\/fiveq-production\/\*/u,
  );
  assert.match(
    rendered,
    /arn:aws:sns:us-east-1:111111111111:endpoint\/APNS_SANDBOX\/fiveq-sandbox\/\*/u,
  );
  assert.doesNotMatch(rendered, /endpoint\/APNS\/\*\/\*/u);
  assert.doesNotMatch(rendered, /endpoint\/APNS_SANDBOX\/\*\/\*/u);
});

test("web stack privately serves the landing site and AASA through CloudFront", () => {
  const app = new App();
  const stack = new WebStack(app, "Web", {
    env: environment,
    certificateArn:
      "arn:aws:acm:us-east-1:111111111111:certificate/22222222-2222-2222-2222-222222222222",
  });
  const template = Template.fromStack(stack);

  template.hasResourceProperties("AWS::S3::Bucket", {
    BucketName: "fiveq-production-web-111111111111",
    BucketEncryption: {
      ServerSideEncryptionConfiguration: [{
        ServerSideEncryptionByDefault: { SSEAlgorithm: "AES256" },
      }],
    },
    PublicAccessBlockConfiguration: {
      BlockPublicAcls: true,
      BlockPublicPolicy: true,
      IgnorePublicAcls: true,
      RestrictPublicBuckets: true,
    },
  });
  template.hasResourceProperties("AWS::CloudFront::Distribution", {
    DistributionConfig: Match.objectLike({
      Aliases: [FIVEQ_WEB_HOST, FIVEQ_SHARE_HOST],
      DefaultRootObject: "index.html",
      HttpVersion: "http2and3",
      IPV6Enabled: true,
      PriceClass: "PriceClass_100",
      ViewerCertificate: Match.objectLike({
        MinimumProtocolVersion: "TLSv1.2_2021",
        SslSupportMethod: "sni-only",
      }),
    }),
  });
  template.hasResourceProperties("AWS::CloudFront::Function", {
    Name: "fiveq-production-web-route-rewrite",
    FunctionConfig: { Comment: Match.anyValue(), Runtime: "cloudfront-js-2.0" },
  });
  template.hasResourceProperties("Custom::CDKBucketDeployment", {
    Prune: false,
    SystemMetadata: Match.objectLike({
      "content-type": "application/json; charset=utf-8",
    }),
  });
  template.hasOutput("LandingPageUrl", { Value: "https://www.5q.io" });
  template.hasOutput("UniversalLinkBaseUrl", { Value: "https://share.5q.io" });
});

test("shared profile links preserve followers and following through CloudFront and the landing page", () => {
  const template = Template.fromStack(new WebStack(new App(), "SharedLinks", {
    env: environment, certificateArn: testContext.webCertificateArn,
  }));
  const rewrite = new Capture();
  template.hasResourceProperties("AWS::CloudFront::Function", { FunctionCode: rewrite });
  const script = readFileSync(resolve("site/app.js"), "utf8");
  const id = "ad1ce717-c996-4cd7-bc05-5061f625da4c";
  class Anchor {
    public href = "#how-it-works";
    public querySelector() { return { textContent: "" }; }
  }
  const open = (pathname: string) => {
    const uri = runInNewContext(rewrite.asString() + "\nhandler({request:{uri: pathname}}).uri", { pathname });
    const anchor = new Anchor();
    runInNewContext(script, {
      window: { location: { hostname: FIVEQ_SHARE_HOST, pathname } },
      HTMLAnchorElement: Anchor,
      document: {
        querySelectorAll: () => [],
        querySelector: (selector: string) => selector === "#hero-action" ? anchor : null,
      },
    });
    return { uri, href: anchor.href };
  };
  for (const resource of ["profile", "profiles", "reel", "reels"]) {
    const suffixes = resource.startsWith("profile") ? ["", "/followers", "/following"] : [""];
    for (const suffix of suffixes) {
      const path = `/${resource}/${id}${suffix}`;
      const expected = { uri: "/index.html", href: `fiveq:/${path}` };
      assert.deepEqual(open(path), expected);
      assert.deepEqual(open(path + "/"), expected);
    }
  }
  for (const path of [`/reels/${id}/followers`, `/profiles/${id}/following/other`]) {
    assert.deepEqual(open(path), { uri: path, href: "#how-it-works" });
  }
});
