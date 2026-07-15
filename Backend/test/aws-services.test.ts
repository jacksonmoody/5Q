import assert from "node:assert/strict";
import test from "node:test";
import {
  CreatePlatformEndpointCommand,
  GetEndpointAttributesCommand,
  PublishCommand,
  SetEndpointAttributesCommand,
  SNSClient,
} from "@aws-sdk/client-sns";
import { DeleteObjectCommand, S3Client } from "@aws-sdk/client-s3";
import {
  AvatarObjectStore,
  ChecksumBoundUploadSigner,
  DeviceEndpointRegistrar,
  PushNotifier,
} from "../src/aws-services.js";

test("presigned uploads are checksum-bound and first-write-only", async () => {
  const signer = new ChecksumBoundUploadSigner({
    mediaBucketName: "fiveq-test-media",
    uploadUrlTtlSeconds: 600,
  }, new S3Client({
    region: "us-east-1",
    credentials: { accessKeyId: "test-access-key", secretAccessKey: "test-secret" },
  }));

  const descriptor = await signer.sign("incoming/attempt/upload.mp4", {
    byteLength: 123,
    checksumSha256: "a".repeat(64),
  });

  assert.equal(descriptor.requiredHeaders["if-none-match"], "*");
  const signedHeaders = new URL(descriptor.url).searchParams.get("X-Amz-SignedHeaders");
  assert.ok(signedHeaders?.split(";").includes("if-none-match"));
  assert.ok(signedHeaders?.split(";").includes("x-amz-checksum-sha256"));
  assert.ok(signedHeaders?.split(";").includes("x-amz-server-side-encryption"));
});

test("profile-picture uploads are account-bound, replaceable, and cache-versioned", async () => {
  const store = new AvatarObjectStore({
    mediaBucketName: "fiveq-test-media",
    mediaBaseUrl: "https://media.example.com",
    uploadUrlTtlSeconds: 600,
  }, new S3Client({
    region: "us-east-1",
    credentials: { accessKeyId: "test-access-key", secretAccessKey: "test-secret" },
  }));
  const checksumSha256 = "b".repeat(64);
  const descriptor = await store.sign("account-a", {
    byteLength: 512,
    checksumSha256,
  });

  assert.equal(descriptor.upload.requiredHeaders["content-type"], "image/jpeg");
  assert.equal(descriptor.upload.requiredHeaders["if-none-match"], undefined);
  assert.equal(new URL(descriptor.avatarUrl).searchParams.get("v"), checksumSha256);
  assert.equal(store.owns("account-a", descriptor.avatarUrl), true);
  assert.equal(store.owns("account-b", descriptor.avatarUrl), false);
  assert.equal(store.owns(
    "account-a",
    descriptor.avatarUrl.replace(checksumSha256, "short"),
  ), false);
});

test("profile-picture removal targets only the account's hashed avatar key", async () => {
  const calls: unknown[] = [];
  const client = {
    send: async (command: unknown): Promise<Record<string, unknown>> => {
      calls.push(command);
      return {};
    },
  } as unknown as S3Client;
  const store = new AvatarObjectStore({
    mediaBucketName: "fiveq-test-media",
    mediaBaseUrl: "https://media.example.com",
    uploadUrlTtlSeconds: 600,
  }, client);

  await store.remove("account-a");

  assert.equal(calls.length, 1);
  assert.ok(calls[0] instanceof DeleteObjectCommand);
  const input = (calls[0] as DeleteObjectCommand).input;
  assert.equal(input.Bucket, "fiveq-test-media");
  assert.match(input.Key ?? "", /^avatars\/[0-9a-f]{64}\/profile\.jpg$/u);
});

test("device registration re-enables and refreshes a stored SNS endpoint", async () => {
  const calls: unknown[] = [];
  const client = {
    send: async (command: unknown): Promise<Record<string, unknown>> => {
      calls.push(command);
      if (command instanceof GetEndpointAttributesCommand) {
        return { Attributes: { Enabled: "false", Token: "old-token" } };
      }
      return {};
    },
  } as unknown as SNSClient;
  const registrar = new DeviceEndpointRegistrar({
    production: "arn:aws:sns:us-east-1:111111111111:app/APNS/fiveq",
  }, client);

  const endpoint = await registrar.register(
    "new-token",
    "production",
    "arn:aws:sns:us-east-1:111111111111:endpoint/APNS/fiveq/device",
  );

  assert.equal(calls.length, 2);
  assert.ok(calls[0] instanceof GetEndpointAttributesCommand);
  assert.ok(calls[1] instanceof SetEndpointAttributesCommand);
  assert.equal(endpoint, "arn:aws:sns:us-east-1:111111111111:endpoint/APNS/fiveq/device");
});

test("new SNS endpoints are reconciled before being persisted", async () => {
  const calls: unknown[] = [];
  const endpointArn =
    "arn:aws:sns:us-east-1:111111111111:endpoint/APNS/fiveq/device";
  const client = {
    send: async (command: unknown): Promise<Record<string, unknown>> => {
      calls.push(command);
      if (command instanceof CreatePlatformEndpointCommand) {
        return { EndpointArn: endpointArn };
      }
      if (command instanceof GetEndpointAttributesCommand) {
        return { Attributes: { Enabled: "true", Token: "new-token" } };
      }
      return {};
    },
  } as unknown as SNSClient;
  const registrar = new DeviceEndpointRegistrar({
    production: "arn:aws:sns:us-east-1:111111111111:app/APNS/fiveq",
  }, client);

  assert.equal(await registrar.register("new-token", "production", null), endpointArn);
  assert.equal(calls.length, 2);
  assert.ok(calls[0] instanceof CreatePlatformEndpointCommand);
  assert.ok(calls[1] instanceof GetEndpointAttributesCommand);
});

test("push payloads carry a validated top-level deep link", async () => {
  const calls: unknown[] = [];
  const client = {
    send: async (command: unknown): Promise<Record<string, unknown>> => {
      calls.push(command);
      return {};
    },
  } as unknown as SNSClient;
  const notifier = new PushNotifier({
    production: "arn:aws:sns:us-east-1:111111111111:app/APNS/fiveq",
  }, client);
  await notifier.publish([
    "arn:aws:sns:us-east-1:111111111111:endpoint/APNS/fiveq/device",
  ], "reelPublished", "fiveq://reels/11111111-1111-4111-8111-111111111111");

  assert.equal(calls.length, 1);
  assert.ok(calls[0] instanceof PublishCommand);
  const message = JSON.parse((calls[0] as PublishCommand).input.Message ?? "{}") as {
    APNS?: string;
  };
  const apns = JSON.parse(message.APNS ?? "{}") as { deepLink?: string };
  assert.equal(
    apns.deepLink,
    "fiveq://reels/11111111-1111-4111-8111-111111111111",
  );
});

test("follow, like, and comment pushes retain their supported destinations", async () => {
  const calls: PublishCommand[] = [];
  const client = {
    send: async (command: unknown): Promise<Record<string, unknown>> => {
      assert.ok(command instanceof PublishCommand);
      calls.push(command);
      return {};
    },
  } as unknown as SNSClient;
  const notifier = new PushNotifier({
    production: "arn:aws:sns:us-east-1:111111111111:app/APNS/fiveq",
  }, client);
  const endpoint =
    "arn:aws:sns:us-east-1:111111111111:endpoint/APNS/fiveq/device";
  const profileId = "11111111-1111-4111-8111-111111111111";
  // Swift's UUID.uuidString is uppercase, so APN destinations must accept it.
  const reelId = "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA";

  await notifier.publish([endpoint], "follow", `fiveq://profiles/${profileId}`);
  await notifier.publish([endpoint], "like", `fiveq://reels/${reelId}`);
  await notifier.publish([endpoint], "comment", `fiveq://reels/${reelId}`);

  assert.equal(calls.length, 3);
  assert.deepEqual(calls.map((command) => {
    const message = JSON.parse(command.input.Message ?? "{}") as { APNS?: string };
    const apns = JSON.parse(message.APNS ?? "{}") as {
      fiveq?: { type?: string };
      deepLink?: string;
    };
    return { type: apns.fiveq?.type, deepLink: apns.deepLink };
  }), [
    { type: "follow", deepLink: `fiveq://profiles/${profileId}` },
    { type: "like", deepLink: `fiveq://reels/${reelId}` },
    { type: "comment", deepLink: `fiveq://reels/${reelId}` },
  ]);
});

test("push deep links no longer accept the retired Activity destination", async () => {
  const calls: PublishCommand[] = [];
  const client = {
    send: async (command: unknown): Promise<Record<string, unknown>> => {
      assert.ok(command instanceof PublishCommand);
      calls.push(command);
      return {};
    },
  } as unknown as SNSClient;
  const notifier = new PushNotifier({
    production: "arn:aws:sns:us-east-1:111111111111:app/APNS/fiveq",
  }, client);
  const endpoint =
    "arn:aws:sns:us-east-1:111111111111:endpoint/APNS/fiveq/device";
  await assert.rejects(
    notifier.publish([endpoint], "questionReceived", "fiveq://notifications"),
    /not an allowed 5Q destination/u,
  );
  assert.equal(calls.length, 0);
});
