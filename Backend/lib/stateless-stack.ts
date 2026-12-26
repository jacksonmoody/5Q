import { resolve } from "node:path";
import {
  Aws,
  CfnOutput,
  Duration,
  RemovalPolicy,
  Size,
  Stack,
  Validations,
  type StackProps,
} from "aws-cdk-lib";
import {
  CfnApiMapping,
  CfnStage,
  DomainName,
  EndpointType,
  HttpApi,
  HttpMethod,
  IpAddressType,
  SecurityPolicy,
} from "aws-cdk-lib/aws-apigatewayv2";
import { HttpJwtAuthorizer } from "aws-cdk-lib/aws-apigatewayv2-authorizers";
import { HttpLambdaIntegration } from "aws-cdk-lib/aws-apigatewayv2-integrations";
import { Certificate } from "aws-cdk-lib/aws-certificatemanager";
import {
  CachePolicy,
  CfnCachePolicy,
  CfnDistribution,
  CfnKeyGroup,
  CfnOriginAccessControl,
  CfnPublicKey,
} from "aws-cdk-lib/aws-cloudfront";
import { Platform } from "aws-cdk-lib/aws-ecr-assets";
import {
  AnyPrincipal,
  Effect,
  PolicyStatement,
  Role,
  ServicePrincipal,
} from "aws-cdk-lib/aws-iam";
import {
  Architecture,
  DockerImageCode,
  DockerImageFunction,
  Runtime,
} from "aws-cdk-lib/aws-lambda";
import { NodejsFunction } from "aws-cdk-lib/aws-lambda-nodejs";
import { LogGroup, RetentionDays } from "aws-cdk-lib/aws-logs";
import { LambdaDestination } from "aws-cdk-lib/aws-s3-notifications";
import { Bucket, BucketPolicy, EventType } from "aws-cdk-lib/aws-s3";
import { Secret } from "aws-cdk-lib/aws-secretsmanager";
import { StringParameter } from "aws-cdk-lib/aws-ssm";
import type { Construct } from "constructs";

export const CONTACT_PEPPER_PARAMETER_NAME = "/fiveq/production/contact-pepper";
export const CLOUDFRONT_PRIVATE_KEY_PARAMETER_NAME =
  "/fiveq/production/cloudfront-private-key";

export interface StatelessStackProps extends StackProps {
  readonly userPoolId: string;
  readonly userPoolClientId: string;
  readonly auroraClusterArn: string;
  readonly databaseSecretArn: string;
  readonly mediaBucketName: string;
  readonly cloudFrontPublicKeyPem: string;
  readonly apiDomainName?: string;
  readonly apiCertificateArn?: string;
  readonly snsSandboxPlatformApplicationArn?: string;
  readonly snsProductionPlatformApplicationArn?: string;
}

const dataApiActions = [
  "rds-data:ExecuteStatement",
  "rds-data:BeginTransaction",
  "rds-data:CommitTransaction",
  "rds-data:RollbackTransaction",
];

function flattenCfnReference(reference: unknown): string {
  if (typeof reference === "string") {
    return reference.replaceAll("${", "<").replaceAll("}", ">");
  }
  if (reference === null || typeof reference !== "object") {
    return JSON.stringify(reference);
  }
  const value = reference as Record<string, unknown>;
  if (Array.isArray(value["Fn::Join"])) {
    const [delimiter, items] = value["Fn::Join"] as [string, unknown[]];
    return items.map(flattenCfnReference).join(delimiter);
  }
  if (value["Fn::Sub"] !== undefined) {
    return flattenCfnReference(value["Fn::Sub"]);
  }
  if (Array.isArray(value["Fn::GetAtt"])) {
    const [resource, attribute] = value["Fn::GetAtt"] as unknown[];
    return `<${flattenCfnReference(resource)}.${flattenCfnReference(attribute)}>`;
  }
  if (value["Fn::ImportValue"] !== undefined) {
    return flattenCfnReference(value["Fn::ImportValue"]);
  }
  if (value["Ref"] !== undefined) {
    return `<${flattenCfnReference(value["Ref"])}>`;
  }
  return JSON.stringify(reference);
}

// CDK's validation ID parser currently treats the CloudFormation `::` inside
// granular cdk-nag finding IDs as a namespace delimiter. Recording the same
// audited metadata directly preserves cdk-nag's exact finding-level evidence.
function acknowledgeGranular(
  scope: Construct,
  id: string,
  reason: string,
): void {
  scope.node.addMetadata(Validations.ACKNOWLEDGED_RULES_METADATA_KEY, {
    [`annotation::${id}`]: reason,
  });
}

export class StatelessStack extends Stack {
  public constructor(
    scope: Construct,
    id: string,
    props: StatelessStackProps,
  ) {
    super(scope, id, props);

    const mediaBucket = Bucket.fromBucketName(
      this,
      "MediaBucket",
      props.mediaBucketName,
    );
    const databaseSecret = Secret.fromSecretCompleteArn(
      this,
      "DatabaseSecret",
      props.databaseSecretArn,
    );
    const contactPepper = StringParameter.fromSecureStringParameterAttributes(
      this,
      "ContactPepperParameter",
      { parameterName: CONTACT_PEPPER_PARAMETER_NAME },
    );
    const cloudFrontPrivateKey =
      StringParameter.fromSecureStringParameterAttributes(
        this,
        "CloudFrontPrivateKeyParameter",
        { parameterName: CLOUDFRONT_PRIVATE_KEY_PARAMETER_NAME },
      );

    const publicKey = new CfnPublicKey(this, "MediaSigningPublicKey", {
      publicKeyConfig: {
        callerReference: `fiveq-${this.account}-production-media`,
        comment: "5Q production signed-cookie public key",
        encodedKey: props.cloudFrontPublicKeyPem,
        name: "fiveq-production-media",
      },
    });
    const keyGroup = new CfnKeyGroup(this, "MediaTrustedKeyGroup", {
      keyGroupConfig: {
        comment: "Trusted key group for 5Q progressive MP4 playback",
        items: [publicKey.attrId],
        name: "fiveq-production-media",
      },
    });
    const originAccessControl = new CfnOriginAccessControl(
      this,
      "MediaOriginAccessControl",
      {
        originAccessControlConfig: {
          name: "fiveq-production-media",
          originAccessControlOriginType: "s3",
          signingBehavior: "always",
          signingProtocol: "sigv4",
          description: "SigV4 access from CloudFront to private 5Q media",
        },
      },
    );
    const immutableMediaCache = new CfnCachePolicy(
      this,
      "ImmutableMediaCachePolicy",
      {
        cachePolicyConfig: {
          name: "fiveq-production-immutable-media",
          comment: "One-year cache for checksum-addressed progressive MP4 objects",
          defaultTtl: 31_536_000,
          maxTtl: 31_536_000,
          minTtl: 31_536_000,
          parametersInCacheKeyAndForwardedToOrigin: {
            enableAcceptEncodingBrotli: false,
            enableAcceptEncodingGzip: false,
            cookiesConfig: { cookieBehavior: "none" },
            headersConfig: { headerBehavior: "none" },
            queryStringsConfig: { queryStringBehavior: "none" },
          },
        },
      },
    );
    const immutableAvatarCache = new CfnCachePolicy(
      this,
      "ImmutableAvatarCachePolicy",
      {
        cachePolicyConfig: {
          name: "fiveq-production-immutable-avatars",
          comment: "One-year cache for checksum-versioned profile pictures",
          defaultTtl: 31_536_000,
          maxTtl: 31_536_000,
          minTtl: 0,
          parametersInCacheKeyAndForwardedToOrigin: {
            enableAcceptEncodingBrotli: false,
            enableAcceptEncodingGzip: false,
            cookiesConfig: { cookieBehavior: "none" },
            headersConfig: { headerBehavior: "none" },
            queryStringsConfig: {
              queryStringBehavior: "whitelist",
              queryStrings: ["v"],
            },
          },
        },
      },
    );
    const originId = "PrivateMediaOrigin";
    const distribution = new CfnDistribution(this, "MediaDistribution", {
      distributionConfig: {
        enabled: true,
        comment: "5Q production progressive MP4 delivery",
        httpVersion: "http2and3",
        ipv6Enabled: true,
        priceClass: "PriceClass_100",
        origins: [{
          id: originId,
          domainName: mediaBucket.bucketRegionalDomainName,
          originAccessControlId: originAccessControl.attrId,
          s3OriginConfig: { originAccessIdentity: "" },
        }],
        defaultCacheBehavior: {
          targetOriginId: originId,
          viewerProtocolPolicy: "redirect-to-https",
          allowedMethods: ["GET", "HEAD", "OPTIONS"],
          cachedMethods: ["GET", "HEAD"],
          cachePolicyId: CachePolicy.CACHING_DISABLED.cachePolicyId,
          compress: false,
        },
        cacheBehaviors: [
          {
            pathPattern: "published/*",
            targetOriginId: originId,
            viewerProtocolPolicy: "redirect-to-https",
            allowedMethods: ["GET", "HEAD", "OPTIONS"],
            cachedMethods: ["GET", "HEAD", "OPTIONS"],
            cachePolicyId: immutableMediaCache.ref,
            compress: false,
            trustedKeyGroups: [keyGroup.attrId],
          },
          {
            pathPattern: "avatars/*",
            targetOriginId: originId,
            viewerProtocolPolicy: "redirect-to-https",
            allowedMethods: ["GET", "HEAD", "OPTIONS"],
            cachedMethods: ["GET", "HEAD", "OPTIONS"],
            cachePolicyId: immutableAvatarCache.ref,
            compress: false,
          },
        ],
        viewerCertificate: {
          cloudFrontDefaultCertificate: true,
        },
      },
    });
    for (const acknowledgement of [
      {
        id: "AwsSolutions-CFR1",
        reason: "The initial US cohort does not require a geographic allow or deny list.",
      },
      {
        id: "AwsSolutions-CFR2",
        reason: "The immutable signed-cookie media origin has no dynamic request surface requiring WAF.",
      },
      {
        id: "AwsSolutions-CFR3",
        reason: "CloudFront access logging is intentionally omitted for the controlled prototype.",
      },
      {
        id: "AwsSolutions-CFR4",
        reason: "The CloudFront default certificate is required until a custom playback domain is selected; HTTPS is enforced.",
      },
    ]) {
      Validations.of(distribution).acknowledge(acknowledgement);
    }
    const mediaBucketPolicy = new BucketPolicy(this, "MediaBucketPolicy", {
      bucket: mediaBucket,
    });
    // S3 has one policy document per bucket. Retaining this resource preserves
    // the TLS-only deny if the stateless stack is ever deleted; the stale OAC
    // allow remains scoped to an immutable distribution ID and published/*.
    mediaBucketPolicy.applyRemovalPolicy(RemovalPolicy.RETAIN);
    mediaBucketPolicy.document.addStatements(new PolicyStatement({
      effect: Effect.DENY,
      actions: ["s3:*"],
      resources: [mediaBucket.bucketArn, mediaBucket.arnForObjects("*")],
      principals: [new AnyPrincipal()],
      conditions: { Bool: { "aws:SecureTransport": "false" } },
    }));
    mediaBucketPolicy.document.addStatements(new PolicyStatement({
      actions: ["s3:GetObject"],
      resources: [mediaBucket.arnForObjects("published/*")],
      principals: [new ServicePrincipal("cloudfront.amazonaws.com")],
      conditions: {
        StringEquals: { "AWS:SourceAccount": this.account },
        ArnEquals: {
          "AWS:SourceArn": `arn:${Aws.PARTITION}:cloudfront::${this.account}:distribution/${distribution.attrId}`,
        },
      },
    }));
    mediaBucketPolicy.document.addStatements(new PolicyStatement({
      actions: ["s3:GetObject"],
      resources: [mediaBucket.arnForObjects("avatars/*")],
      principals: [new ServicePrincipal("cloudfront.amazonaws.com")],
      conditions: {
        StringEquals: { "AWS:SourceAccount": this.account },
        ArnEquals: {
          "AWS:SourceArn": `arn:${Aws.PARTITION}:cloudfront::${this.account}:distribution/${distribution.attrId}`,
        },
      },
    }));

    const executionRole = new Role(this, "ApiExecutionRole", {
      assumedBy: new ServicePrincipal("lambda.amazonaws.com"),
      description: "Least-privilege execution role for the 5Q production API",
    });
    const apiLogGroup = new LogGroup(this, "ApiLogGroup", {
      logGroupName: "/aws/lambda/fiveq-production-api",
      retention: RetentionDays.ONE_MONTH,
      removalPolicy: RemovalPolicy.DESTROY,
    });
    executionRole.addToPolicy(new PolicyStatement({
      actions: ["logs:CreateLogStream", "logs:PutLogEvents"],
      resources: [`${apiLogGroup.logGroupArn}:*`],
    }));
    acknowledgeGranular(
      executionRole,
      `AwsSolutions-IAM5[Resource::${flattenCfnReference(this.resolve(`${apiLogGroup.logGroupArn}:*`))}]`,
      "Lambda creates date- and instance-specific streams only inside its pre-created retained log group.",
    );

    const optionalApiEnvironment: Record<string, string> = {};
    if (props.snsSandboxPlatformApplicationArn !== undefined) {
      optionalApiEnvironment["SNS_SANDBOX_PLATFORM_APPLICATION_ARN"] =
        props.snsSandboxPlatformApplicationArn;
    }
    if (props.snsProductionPlatformApplicationArn !== undefined) {
      optionalApiEnvironment["SNS_PRODUCTION_PLATFORM_APPLICATION_ARN"] =
        props.snsProductionPlatformApplicationArn;
    }
    const commonEnvironment: Record<string, string> = {
      APP_ENV: "production",
      DATABASE_NAME: "fiveq",
      DATABASE_SCHEMA: "app",
      AURORA_CLUSTER_ARN: props.auroraClusterArn,
      DATABASE_SECRET_ARN: props.databaseSecretArn,
      MEDIA_BUCKET_NAME: props.mediaBucketName,
      MEDIA_BASE_URL: `https://${distribution.attrDomainName}`,
      CLOUDFRONT_DOMAIN_NAME: distribution.attrDomainName,
      CLOUDFRONT_KEY_PAIR_ID: publicKey.attrId,
      CLOUDFRONT_PRIVATE_KEY_PARAMETER_NAME,
      CONTACT_PEPPER_PARAMETER_NAME,
      COGNITO_USER_POOL_ID: props.userPoolId,
      COGNITO_APP_CLIENT_ID: props.userPoolClientId,
      COGNITO_ISSUER: `https://cognito-idp.${this.region}.amazonaws.com/${props.userPoolId}`,
      UPLOAD_URL_TTL_SECONDS: "600",
      PLAYBACK_COOKIE_TTL_SECONDS: "900",
      PUBLISH_LEASE_SECONDS: "1800",
      UPLOAD_LEASE_SECONDS: "7200",
      VALIDATION_CLAIM_LEASE_SECONDS: "90",
      MAX_REEL_BYTES: String(500 * 1_024 * 1_024),
      MAX_USER_PUBLISHED_BYTES: String(1_024 * 1_024 * 1_024),
      MAX_ACCOUNT_PUBLISHED_BYTES: String(25 * 1_024 * 1_024 * 1_024),
    };

    const apiFunction = new NodejsFunction(this, "ApiFunction", {
      functionName: "fiveq-production-api",
      entry: new URL("../src/handler.ts", import.meta.url).pathname,
      handler: "handler",
      runtime: Runtime.NODEJS_24_X,
      architecture: Architecture.ARM_64,
      role: executionRole,
      memorySize: 512,
      // Allow Aurora to resume while leaving time for the HTTP API to send the response.
      timeout: Duration.seconds(27),
      ephemeralStorageSize: Size.mebibytes(512),
      environment: { ...commonEnvironment, ...optionalApiEnvironment },
      bundling: {
        minify: false,
        sourceMap: true,
        target: "node24",
        bundleAwsSDK: true,
      },
    });

    apiFunction.addToRolePolicy(new PolicyStatement({
      actions: dataApiActions,
      resources: [props.auroraClusterArn],
    }));
    databaseSecret.grantRead(apiFunction);
    contactPepper.grantRead(apiFunction);
    cloudFrontPrivateKey.grantRead(apiFunction);
    apiFunction.addToRolePolicy(new PolicyStatement({
      actions: ["s3:PutObject"],
      resources: [mediaBucket.arnForObjects("incoming/*")],
      conditions: {
        StringEquals: { "s3:x-amz-server-side-encryption": "AES256" },
      },
    }));
    acknowledgeGranular(
      executionRole,
      `AwsSolutions-IAM5[Resource::${flattenCfnReference(this.resolve(mediaBucket.arnForObjects("incoming/*")))}]`,
      "Presigned uploads are restricted to unguessable keys under the incoming prefix.",
    );
    apiFunction.addToRolePolicy(new PolicyStatement({
      actions: ["s3:PutObject"],
      resources: [mediaBucket.arnForObjects("avatars/*")],
      conditions: {
        StringEquals: { "s3:x-amz-server-side-encryption": "AES256" },
      },
    }));
    apiFunction.addToRolePolicy(new PolicyStatement({
      actions: ["s3:DeleteObject"],
      resources: [mediaBucket.arnForObjects("avatars/*")],
    }));
    acknowledgeGranular(
      executionRole,
      `AwsSolutions-IAM5[Resource::${flattenCfnReference(this.resolve(mediaBucket.arnForObjects("avatars/*")))}]`,
      "Profile-picture writes and cleanup are restricted to hashed account keys under the avatars prefix.",
    );

    const platformApplications = [
      props.snsSandboxPlatformApplicationArn,
      props.snsProductionPlatformApplicationArn,
    ].filter((arn): arn is string => arn !== undefined);
    const endpointResources = platformApplications.map(
      (applicationArn) => `${applicationArn.replace(":app/", ":endpoint/")}/*`,
    );
    // SNS also authorizes mobile endpoint requests against their parent app.
    // An endpoint-only grant lets creation succeed but blocks the subsequent read.
    const pushResources = [...platformApplications, ...endpointResources];
    if (platformApplications.length > 0) {
      apiFunction.addToRolePolicy(new PolicyStatement({
        actions: ["sns:CreatePlatformEndpoint"],
        resources: platformApplications,
      }));
      apiFunction.addToRolePolicy(new PolicyStatement({
        actions: [
          "sns:GetEndpointAttributes",
          "sns:SetEndpointAttributes",
          "sns:DeleteEndpoint",
          "sns:Publish",
        ],
        resources: pushResources,
      }));
      for (const resource of endpointResources) {
        acknowledgeGranular(
          executionRole,
          `AwsSolutions-IAM5[Resource::${resource}]`,
          "Endpoint operations are restricted to one configured APNs application; only the service-generated device-token segment is wildcarded.",
        );
      }
    }

    const validatorRole = new Role(this, "ValidatorExecutionRole", {
      assumedBy: new ServicePrincipal("lambda.amazonaws.com"),
      description: "Least-privilege execution role for the 5Q MP4 validator",
    });
    const validatorLogGroup = new LogGroup(this, "ValidatorLogGroup", {
      logGroupName: "/aws/lambda/fiveq-production-media-validator",
      retention: RetentionDays.ONE_MONTH,
      removalPolicy: RemovalPolicy.DESTROY,
    });
    validatorRole.addToPolicy(new PolicyStatement({
      actions: ["logs:CreateLogStream", "logs:PutLogEvents"],
      resources: [`${validatorLogGroup.logGroupArn}:*`],
    }));
    acknowledgeGranular(
      validatorRole,
      `AwsSolutions-IAM5[Resource::${flattenCfnReference(this.resolve(`${validatorLogGroup.logGroupArn}:*`))}]`,
      "Lambda creates date- and instance-specific streams only inside its pre-created retained log group.",
    );
    const validatorFunction = new DockerImageFunction(this, "ValidatorFunction", {
      functionName: "fiveq-production-media-validator",
      code: DockerImageCode.fromImageAsset(resolve(import.meta.dirname, ".."), {
        file: "validator-image/Dockerfile",
        platform: Platform.LINUX_ARM64,
      }),
      architecture: Architecture.ARM_64,
      role: validatorRole,
      memorySize: 2_048,
      timeout: Duration.minutes(15),
      ephemeralStorageSize: Size.mebibytes(1_024),
      environment: { ...commonEnvironment, ...optionalApiEnvironment },
    });
    validatorFunction.configureAsyncInvoke({
      retryAttempts: 2,
      maxEventAge: Duration.hours(1),
    });
    validatorFunction.addToRolePolicy(new PolicyStatement({
      actions: dataApiActions,
      resources: [props.auroraClusterArn],
    }));
    if (platformApplications.length > 0) {
      validatorFunction.addToRolePolicy(new PolicyStatement({
        actions: ["sns:Publish"],
        resources: pushResources,
      }));
      for (const resource of endpointResources) {
        acknowledgeGranular(
          validatorRole,
          `AwsSolutions-IAM5[Resource::${resource}]`,
          "Publication wake-ups are restricted to APNs endpoints in this account; application-name and device-token segments are service generated.",
        );
      }
    }
    databaseSecret.grantRead(validatorFunction);
    validatorFunction.addToRolePolicy(new PolicyStatement({
      actions: ["s3:GetObject", "s3:GetObjectVersion"],
      resources: [mediaBucket.arnForObjects("incoming/*")],
    }));
    for (const prefix of ["incoming/*", "published/*"]) {
      acknowledgeGranular(
        validatorRole,
        `AwsSolutions-IAM5[Resource::${flattenCfnReference(this.resolve(mediaBucket.arnForObjects(prefix)))}]`,
        `The validator is restricted to the ${prefix.split("/")[0]} prefix in the fixed media bucket.`,
      );
    }
    validatorFunction.addToRolePolicy(new PolicyStatement({
      actions: ["s3:PutObject"],
      resources: [mediaBucket.arnForObjects("published/*")],
      conditions: {
        StringEquals: { "s3:x-amz-server-side-encryption": "AES256" },
      },
    }));
    validatorFunction.addToRolePolicy(new PolicyStatement({
      actions: ["s3:DeleteObjectVersion"],
      resources: [mediaBucket.arnForObjects("published/*")],
    }));
    for (const suffix of [".mp4", ".mp4.parts"]) {
      mediaBucket.addEventNotification(
        EventType.OBJECT_CREATED,
        new LambdaDestination(validatorFunction),
        { prefix: "incoming/", suffix },
      );
    }
    acknowledgeGranular(
      this,
      "AwsSolutions-IAM4[Policy::arn:<AWS::Partition>:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole]",
      "The CDK-owned S3 notification custom-resource Lambda uses its generated basic execution role.",
    );

    const api = new HttpApi(this, "HttpApi", {
      apiName: "fiveq-production-api",
      createDefaultStage: false,
      disableExecuteApiEndpoint: true,
    });
    const integration = new HttpLambdaIntegration(
      "ApiIntegration",
      apiFunction,
    );
    const authorizer = new HttpJwtAuthorizer(
      "CognitoAuthorizer",
      `https://cognito-idp.${this.region}.amazonaws.com/${props.userPoolId}`,
      {
        jwtAudience: [props.userPoolClientId],
        identitySource: ["$request.header.Authorization"],
      },
    );
    const addRoute = (path: string, methods: HttpMethod[]) =>
      api.addRoutes({ path, methods, integration, authorizer });
    const [healthRoute] = api.addRoutes({
      path: "/v1/health",
      methods: [HttpMethod.GET],
      integration,
    });
    if (healthRoute === undefined) {
      throw new Error("CDK did not create the health route");
    }
    Validations.of(healthRoute).acknowledge({
      id: "AwsSolutions-APIG4",
      reason:
        "GET /v1/health returns only a constant liveness contract and intentionally accepts no identity or user input.",
    });
    addRoute("/v1/me", [HttpMethod.GET, HttpMethod.PUT]);
    addRoute("/v1/me/avatar-upload", [HttpMethod.POST]);
    addRoute("/v1/profiles", [HttpMethod.GET]);
    addRoute("/v1/profiles/{id}", [HttpMethod.GET]);
    addRoute("/v1/profiles/{id}/followers", [HttpMethod.GET]);
    addRoute("/v1/profiles/{id}/following", [HttpMethod.GET]);
    addRoute("/v1/profiles/{id}/follow", [HttpMethod.PUT, HttpMethod.DELETE]);
    addRoute("/v1/profiles/{id}/reels", [HttpMethod.GET]);
    const [contactMatchesRoute] = addRoute("/v1/contacts/matches", [HttpMethod.POST]);
    if (contactMatchesRoute === undefined) {
      throw new Error("CDK did not create the contact-matches route");
    }
    addRoute("/v1/device-installations", [HttpMethod.PUT]);
    addRoute("/v1/device-installations/{deviceId}", [HttpMethod.DELETE]);
    addRoute("/v1/questions", [HttpMethod.POST]);
    addRoute("/v1/questions/answerable", [HttpMethod.GET]);
    addRoute("/v1/questions/{id}/decline", [HttpMethod.POST]);
    addRoute("/v1/reel-publish-attempts", [HttpMethod.POST]);
    addRoute("/v1/reel-publish-attempts/{id}", [HttpMethod.GET]);
    addRoute("/v1/reel-publish-attempts/{id}/renew", [HttpMethod.POST]);
    addRoute("/v1/reel-publish-attempts/{id}/retry", [HttpMethod.POST]);
    addRoute("/v1/reel-publish-attempts/{id}/cancel", [HttpMethod.POST]);
    addRoute("/v1/reel-publish-attempts/{id}/upload", [HttpMethod.POST]);
    addRoute("/v1/reel-publish-attempts/{id}/parts", [HttpMethod.POST]);
    addRoute("/v1/reel-publish-attempts/{id}/complete", [HttpMethod.POST]);
    addRoute("/v1/reels/{id}", [HttpMethod.GET]);
    addRoute("/v1/reels/{id}/like", [HttpMethod.PUT, HttpMethod.DELETE]);
    addRoute("/v1/reels/{id}/comments", [HttpMethod.GET, HttpMethod.POST]);
    addRoute("/v1/reels/{id}/views", [HttpMethod.POST]);
    addRoute("/v1/reels/{id}/shares", [HttpMethod.POST]);
    addRoute("/v1/feed", [HttpMethod.GET]);
    addRoute("/v1/media/playback-session", [HttpMethod.POST]);

    const defaultStage = new CfnStage(this, "DefaultStage", {
      apiId: api.apiId,
      stageName: "$default",
      autoDeploy: true,
      defaultRouteSettings: {
        throttlingBurstLimit: 20,
        throttlingRateLimit: 10,
      },
      routeSettings: {
        "POST /v1/contacts/matches": {
          ThrottlingBurstLimit: 2,
          ThrottlingRateLimit: 1,
        },
      },
    });
    // API Gateway rejects per-route settings until the referenced route
    // exists. This explicit dependency is required when adding the route and
    // its settings to an already-deployed stage in the same update.
    defaultStage.node.addDependency(contactMatchesRoute);
    if (props.apiDomainName !== undefined && props.apiCertificateArn !== undefined) {
      const apiCertificate = Certificate.fromCertificateArn(
        this,
        "ApiCertificate",
        props.apiCertificateArn,
      );
      const apiDomain = new DomainName(this, "ApiDomainName", {
        domainName: props.apiDomainName,
        certificate: apiCertificate,
        endpointType: EndpointType.REGIONAL,
        securityPolicy: SecurityPolicy.TLS_1_2,
        ipAddressType: IpAddressType.DUAL_STACK,
      });
      const apiMapping = new CfnApiMapping(this, "ApiDomainMapping", {
        apiId: api.apiId,
        domainName: apiDomain.name,
        stage: defaultStage.ref,
      });
      // DomainName.name may synthesize as a literal string, so make both
      // creation-order dependencies explicit instead of relying on refs.
      apiMapping.node.addDependency(apiDomain);
      apiMapping.node.addDependency(defaultStage);
      new CfnOutput(this, "ApiDomainTarget", {
        value: apiDomain.regionalDomainName,
      });
      new CfnOutput(this, "ApiDomainHostedZoneId", {
        value: apiDomain.regionalHostedZoneId,
      });
      new CfnOutput(this, "ApiBaseUrl", {
        value: `https://${props.apiDomainName}`,
      });
    }
    Validations.of(defaultStage).acknowledge({
      id: "AwsSolutions-APIG1",
      reason: "API access logging is intentionally omitted for this controlled prototype.",
    });
    Validations.of(validatorFunction).acknowledge({
      id: "AwsSolutions-L1",
      reason: "Node.js 24 is the current production runtime selected by the project.",
    });

    new CfnOutput(this, "ApiFunctionArn", {
      value: apiFunction.functionArn,
    });
    new CfnOutput(this, "ValidatorFunctionArn", {
      value: validatorFunction.functionArn,
    });
    new CfnOutput(this, "MediaBaseUrl", {
      value: `https://${distribution.attrDomainName}`,
    });
    new CfnOutput(this, "MediaDistributionDomainName", {
      value: distribution.attrDomainName,
    });
    new CfnOutput(this, "CloudFrontKeyPairId", { value: publicKey.attrId });
  }
}
