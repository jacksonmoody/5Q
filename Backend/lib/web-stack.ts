import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import {
  CfnOutput,
  RemovalPolicy,
  Stack,
  Tags,
  Validations,
  type StackProps,
} from "aws-cdk-lib";
import { Certificate } from "aws-cdk-lib/aws-certificatemanager";
import {
  AllowedMethods,
  CachePolicy,
  Distribution,
  Function as CloudFrontFunction,
  FunctionCode,
  FunctionEventType,
  FunctionRuntime,
  HttpVersion,
  PriceClass,
  ResponseHeadersPolicy,
  SecurityPolicyProtocol,
  ViewerProtocolPolicy,
} from "aws-cdk-lib/aws-cloudfront";
import { S3BucketOrigin } from "aws-cdk-lib/aws-cloudfront-origins";
import {
  BlockPublicAccess,
  Bucket,
  BucketEncryption,
  type IBucket,
} from "aws-cdk-lib/aws-s3";
import {
  BucketDeployment,
  CacheControl,
  Source,
} from "aws-cdk-lib/aws-s3-deployment";
import type { Construct } from "constructs";

export const FIVEQ_WEB_HOST = "www.5q.io";
export const FIVEQ_SHARE_HOST = "share.5q.io";

export interface WebStackProps extends StackProps {
  readonly certificateArn: string;
}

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
  if (Array.isArray(value["Fn::GetAtt"])) {
    const [resource, attribute] = value["Fn::GetAtt"] as unknown[];
    return `<${flattenCfnReference(resource)}.${flattenCfnReference(attribute)}>`;
  }
  if (value["Ref"] !== undefined) {
    return `<${flattenCfnReference(value["Ref"])}>`;
  }
  return JSON.stringify(reference);
}

function acknowledgeGranular(
  scope: Construct,
  id: string,
  reason: string,
): void {
  scope.node.addMetadata(Validations.ACKNOWLEDGED_RULES_METADATA_KEY, {
    [`annotation::${id}`]: reason,
  });
}

const routeRewriteCode = `
function handler(event) {
  var request = event.request;
  var uri = request.uri;

  if (uri === "/") {
    request.uri = "/index.html";
    return request;
  }
  if (uri === "/privacy" || uri === "/privacy/") {
    request.uri = "/privacy/index.html";
    return request;
  }
  if (uri === "/support" || uri === "/support/") {
    request.uri = "/support/index.html";
    return request;
  }
  var parts = uri.split("/");
  var resource = parts[1];
  var profile = resource === "profile" || resource === "profiles";
  var supported = profile || resource === "reel" || resource === "reels";
  var hasIdentifier = parts[2] && parts[2].length > 0;
  var connection = profile && (parts[3] === "followers" || parts[3] === "following");
  var end = connection ? 4 : 3;
  var cleanEnding = parts.length === end || (parts.length === end + 1 && parts[end] === "");
  if (supported && hasIdentifier && cleanEnding) {
    request.uri = "/index.html";
  }
  return request;
}
`;

export class WebStack extends Stack {
  public constructor(scope: Construct, id: string, props: WebStackProps) {
    super(scope, id, props);

    Tags.of(this).add("Project", "5Q");
    Tags.of(this).add("Environment", "production");

    const siteBucket = new Bucket(this, "SiteBucket", {
      bucketName: `fiveq-production-web-${this.account}`,
      blockPublicAccess: BlockPublicAccess.BLOCK_ALL,
      encryption: BucketEncryption.S3_MANAGED,
      enforceSSL: true,
      versioned: false,
      removalPolicy: RemovalPolicy.RETAIN,
    });
    Validations.of(siteBucket).acknowledge({
      id: "AwsSolutions-S1",
      reason:
        "Access logging is intentionally omitted for the low-traffic static launch site to avoid a second persistent bucket.",
    });
    const siteBucketInterface = siteBucket as unknown as IBucket;

    const certificate = Certificate.fromCertificateArn(
      this,
      "WebCertificate",
      props.certificateArn,
    );
    const rewrite = new CloudFrontFunction(this, "RouteRewrite", {
      functionName: "fiveq-production-web-route-rewrite",
      comment: "Maps clean landing and Universal Link paths to static pages",
      code: FunctionCode.fromInline(routeRewriteCode),
      runtime: FunctionRuntime.JS_2_0,
    });
    const distribution = new Distribution(this, "WebDistribution", {
      comment: "5Q production landing page and Universal Link fallback",
      certificate,
      domainNames: [FIVEQ_WEB_HOST, FIVEQ_SHARE_HOST],
      defaultRootObject: "index.html",
      enableIpv6: true,
      httpVersion: HttpVersion.HTTP2_AND_3,
      minimumProtocolVersion: SecurityPolicyProtocol.TLS_V1_2_2021,
      priceClass: PriceClass.PRICE_CLASS_100,
      defaultBehavior: {
        origin: S3BucketOrigin.withOriginAccessControl(siteBucketInterface),
        allowedMethods: AllowedMethods.ALLOW_GET_HEAD_OPTIONS,
        cachePolicy: CachePolicy.CACHING_OPTIMIZED,
        compress: true,
        responseHeadersPolicy: ResponseHeadersPolicy.SECURITY_HEADERS,
        viewerProtocolPolicy: ViewerProtocolPolicy.REDIRECT_TO_HTTPS,
        functionAssociations: [{
          eventType: FunctionEventType.VIEWER_REQUEST,
          function: rewrite,
        }],
      },
    });
    for (const [id, reason] of [
      [
        "AwsSolutions-CFR1",
        "The controlled launch is intentionally reachable worldwide so Apple can fetch AASA from any CDN region.",
      ],
      [
        "AwsSolutions-CFR2",
        "The distribution serves immutable static assets only; a WAF would add cost without protecting dynamic state.",
      ],
      [
        "AwsSolutions-CFR3",
        "CloudFront access logs are intentionally omitted for this low-traffic static launch site and no visitor analytics are collected.",
      ],
    ] as const) {
      Validations.of(distribution).acknowledge({ id, reason });
    }

    const sitePath = resolve(import.meta.dirname, "../site");
    new BucketDeployment(this, "SiteDeployment", {
      destinationBucket: siteBucketInterface,
      sources: [
        Source.asset(sitePath, { exclude: ["apple-app-site-association"] }),
      ],
      cacheControl: [CacheControl.fromString("public,max-age=86400")],
      distribution,
      distributionPaths: ["/*"],
      prune: false,
    });

    const association = readFileSync(
      resolve(sitePath, "apple-app-site-association"),
      "utf8",
    );
    new BucketDeployment(this, "AssociationDeployment", {
      destinationBucket: siteBucketInterface,
      sources: [
        Source.data("apple-app-site-association", association),
        Source.data(".well-known/apple-app-site-association", association),
      ],
      cacheControl: [CacheControl.fromString("public,max-age=3600")],
      contentType: "application/json; charset=utf-8",
      distribution,
      distributionPaths: [
        "/apple-app-site-association",
        "/.well-known/apple-app-site-association",
      ],
      prune: false,
    });

    acknowledgeGranular(
      this,
      "AwsSolutions-IAM4[Policy::arn:<AWS::Partition>:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole]",
      "The CDK-owned BucketDeployment provider uses its generated basic execution role.",
    );
    for (const action of [
      "s3:GetBucket*",
      "s3:GetObject*",
      "s3:List*",
      "s3:Abort*",
      "s3:DeleteObject*",
    ]) {
      acknowledgeGranular(
        this,
        `AwsSolutions-IAM5[Action::${action}]`,
        "The CDK BucketDeployment provider uses AWS-defined wildcard action families for source reads and destination synchronization.",
      );
    }
    acknowledgeGranular(
      this,
      `AwsSolutions-IAM5[Resource::arn:<AWS::Partition>:s3:::cdk-hnb659fds-assets-${this.account}-${this.region}/*]`,
      "Deployment source reads are limited to this environment's CDK bootstrap asset bucket.",
    );
    acknowledgeGranular(
      this,
      `AwsSolutions-IAM5[Resource::${flattenCfnReference(this.resolve(siteBucket.arnForObjects("*")))}]`,
      "Deployment writes and cleanup are limited to objects in the dedicated public-web bucket.",
    );
    acknowledgeGranular(
      this,
      "AwsSolutions-IAM5[Resource::*]",
      "CloudFront invalidation APIs do not support resource-level permissions in the CDK deployment provider.",
    );
    Validations.of(this).acknowledge({
      id: "AwsSolutions-L1",
      reason:
        "The CDK-owned BucketDeployment provider runtime is controlled by the pinned current CDK release.",
    });

    new CfnOutput(this, "LandingPageUrl", {
      value: `https://${FIVEQ_WEB_HOST}`,
    });
    new CfnOutput(this, "UniversalLinkBaseUrl", {
      value: `https://${FIVEQ_SHARE_HOST}`,
    });
    new CfnOutput(this, "WebDistributionDomainName", {
      value: distribution.distributionDomainName,
    });
  }
}
