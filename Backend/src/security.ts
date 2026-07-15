import { createHash, createHmac } from "node:crypto";
import { GetParameterCommand, SSMClient } from "@aws-sdk/client-ssm";
import { caseFold } from "unicode-case-folding";

export interface SecureParameterProvider {
  get(name: string): Promise<string>;
}

export class SsmSecureParameterProvider implements SecureParameterProvider {
  private readonly values = new Map<string, Promise<string>>();

  public constructor(private readonly client = new SSMClient({})) {}

  public get(name: string): Promise<string> {
    const cached = this.values.get(name);
    if (cached !== undefined) {
      return cached;
    }
    const loading = this.load(name);
    this.values.set(name, loading);
    return loading;
  }

  private async load(name: string): Promise<string> {
    try {
      const output = await this.client.send(new GetParameterCommand({
        Name: name,
        WithDecryption: true,
      }));
      const value = output.Parameter?.Value;
      if (value === undefined || value.length === 0) {
        throw new Error(`Secure parameter ${name} is empty`);
      }
      return value;
    } catch (error) {
      this.values.delete(name);
      throw error;
    }
  }
}

export function sha256Hex(value: string): string {
  return createHash("sha256").update(value, "utf8").digest("hex");
}

export function normalizeContactName(value: string): string {
  return caseFold(value.normalize("NFKD"))
    .replace(/\p{M}+/gu, "")
    .replace(/\s+/gu, " ")
    .trim();
}

export function contactNameHash(displayName: string): string {
  return sha256Hex(normalizeContactName(displayName));
}

export function contactLookupToken(
  bareNameHash: string,
  pepper: string,
  version = 1,
): string {
  return createHmac("sha256", pepper)
    .update(`v${version}:${bareNameHash}`, "utf8")
    .digest("hex");
}

export function deviceTokenHash(deviceToken: string): string {
  return sha256Hex(deviceToken);
}

export function stableRequestHash(value: unknown): string {
  return sha256Hex(JSON.stringify(value));
}
