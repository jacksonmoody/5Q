#!/usr/bin/env node

import { App, Validations } from "aws-cdk-lib";
import { AwsSolutionsChecks } from "cdk-nag";
import { deploymentConfigFrom } from "../lib/deployment-config.js";
import { StatefulStack } from "../lib/stateful-stack.js";
import { StatelessStack } from "../lib/stateless-stack.js";
import { WebStack } from "../lib/web-stack.js";

const app = new App();
Validations.of(app).addPlugins(new AwsSolutionsChecks(app, { verbose: true }));
const config = deploymentConfigFrom(app);
const environment = {
  account: config.account,
  region: config.region,
};

const stateful = new StatefulStack(app, "FiveQProductionStateful", {
  env: environment,
  emailSendingAccount: config.emailSendingAccount,
  terminationProtection: true,
  mediaBucketName: `fiveq-production-media-${config.account}`,
});

const stateless = new StatelessStack(app, "FiveQProductionStateless", {
  env: environment,
  userPoolId: stateful.userPoolId,
  userPoolClientId: stateful.userPoolClientId,
  auroraClusterArn: config.auroraClusterArn,
  databaseSecretArn: config.databaseSecretArn,
  // The bucket name is deliberately deterministic, so the stateless template
  // can import it without coupling IAM findings to a cross-stack token.
  mediaBucketName: `fiveq-production-media-${config.account}`,
  cloudFrontPublicKeyPem: config.cloudFrontPublicKeyPem,
  ...(config.apiDomainName === undefined || config.apiCertificateArn === undefined
    ? {}
    : {
        apiDomainName: config.apiDomainName,
        apiCertificateArn: config.apiCertificateArn,
      }),
  ...(config.snsSandboxPlatformApplicationArn === undefined
    ? {}
    : { snsSandboxPlatformApplicationArn: config.snsSandboxPlatformApplicationArn }),
  ...(config.snsProductionPlatformApplicationArn === undefined
    ? {}
    : { snsProductionPlatformApplicationArn: config.snsProductionPlatformApplicationArn }),
});
stateless.addDependency(stateful);

if (config.webCertificateArn !== undefined) {
  new WebStack(app, "FiveQProductionWeb", {
    env: environment,
    certificateArn: config.webCertificateArn,
  });
}

app.synth();
