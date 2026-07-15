import {
  BeginTransactionCommand,
  CommitTransactionCommand,
  ExecuteStatementCommand,
  RDSDataClient,
  RollbackTransactionCommand,
  type BeginTransactionCommandOutput,
  type SqlParameter,
} from "@aws-sdk/client-rds-data";
import type { RuntimeConfig } from "../runtime-config.js";

export type SqlScalar = string | number | boolean | null;
export type SqlParameters = Readonly<Record<string, SqlScalar>>;

export interface QueryOptions {
  readonly transactionId?: string;
  readonly retryTransient?: boolean;
}

export interface DatabaseTransaction {
  query<T extends Record<string, unknown>>(
    sql: string,
    parameters?: SqlParameters,
  ): Promise<T[]>;
}

export interface Database extends DatabaseTransaction {
  query<T extends Record<string, unknown>>(
    sql: string,
    parameters?: SqlParameters,
    options?: QueryOptions,
  ): Promise<T[]>;
  transaction<T>(work: (transaction: DatabaseTransaction) => Promise<T>): Promise<T>;
}

const transientErrorNames = new Set([
  "DatabaseResumingException",
  "DatabaseUnavailableException",
  "ServiceUnavailableError",
]);
const APP_STATEMENT_TIMEOUT_MS = 12_000;
const MAX_TRANSIENT_RETRIES = 4;

function parameter(name: string, value: SqlScalar): SqlParameter {
  if (value === null) {
    return { name, value: { isNull: true } };
  }
  if (typeof value === "string") {
    return { name, value: { stringValue: value } };
  }
  if (typeof value === "boolean") {
    return { name, value: { booleanValue: value } };
  }
  if (Number.isInteger(value)) {
    return { name, value: { longValue: value } };
  }
  return { name, value: { doubleValue: value } };
}

function sqlParameters(values: SqlParameters): SqlParameter[] {
  return Object.entries(values).map(([name, value]) => parameter(name, value));
}

function parseFormattedRecords<T extends Record<string, unknown>>(
  formattedRecords: string | undefined,
): T[] {
  if (formattedRecords === undefined || formattedRecords.length === 0) {
    return [];
  }
  const parsed: unknown = JSON.parse(formattedRecords);
  if (!Array.isArray(parsed)) {
    throw new Error("RDS Data API returned a non-array JSON result");
  }
  return parsed as T[];
}

function jitter(attempt: number): Promise<void> {
  const maximumMilliseconds = Math.min(2_400, 400 * 2 ** attempt);
  const minimumMilliseconds = Math.floor(maximumMilliseconds / 2);
  const delayMilliseconds = minimumMilliseconds
    + Math.floor(Math.random() * (maximumMilliseconds - minimumMilliseconds + 1));
  return new Promise((resolve) => {
    setTimeout(resolve, delayMilliseconds);
  });
}

function isTransient(error: unknown): error is Error {
  return error instanceof Error && transientErrorNames.has(error.name);
}

export class DataApiDatabase implements Database {
  public constructor(
    private readonly config: Pick<
      RuntimeConfig,
      "auroraClusterArn" | "databaseSecretArn" | "databaseName"
    >,
    // Disable middleware retries so opened-transaction statements and commit
    // outcomes are never replayed behind this class's explicit safety rules.
    private readonly client = new RDSDataClient({ maxAttempts: 1 }),
    private readonly retryDelay: (attempt: number) => Promise<void> = jitter,
  ) {}

  public async query<T extends Record<string, unknown>>(
    sql: string,
    parameters: SqlParameters = {},
    options: QueryOptions = {},
  ): Promise<T[]> {
    const command = new ExecuteStatementCommand({
      resourceArn: this.config.auroraClusterArn,
      secretArn: this.config.databaseSecretArn,
      database: this.config.databaseName,
      sql,
      parameters: sqlParameters(parameters),
      transactionId: options.transactionId,
      formatRecordsAs: "JSON",
      continueAfterTimeout: false,
    });

    for (let attempt = 0; ; attempt += 1) {
      try {
        const output = await this.client.send(command);
        return parseFormattedRecords<T>(output.formattedRecords);
      } catch (error) {
        if (
          !options.retryTransient
          || options.transactionId !== undefined
          || attempt >= MAX_TRANSIENT_RETRIES
          || !isTransient(error)
        ) {
          throw error;
        }
        await this.retryDelay(attempt);
      }
    }
  }

  public async transaction<T>(
    work: (transaction: DatabaseTransaction) => Promise<T>,
  ): Promise<T> {
    let begin: BeginTransactionCommandOutput | undefined;
    for (let attempt = 0; ; attempt += 1) {
      try {
        begin = await this.client.send(new BeginTransactionCommand({
          resourceArn: this.config.auroraClusterArn,
          secretArn: this.config.databaseSecretArn,
          database: this.config.databaseName,
        }));
        break;
      } catch (error) {
        if (attempt >= MAX_TRANSIENT_RETRIES || !isTransient(error)) {
          throw error;
        }
        await this.retryDelay(attempt);
      }
    }
    if (begin === undefined) {
      throw new Error("RDS Data API did not begin a transaction");
    }
    const transactionId = begin.transactionId;
    if (transactionId === undefined) {
      throw new Error("RDS Data API did not return a transaction ID");
    }

    const transaction: DatabaseTransaction = {
      query: async <Row extends Record<string, unknown>>(
        sql: string,
        parameters: SqlParameters = {},
      ) => this.query<Row>(sql, parameters, { transactionId }),
    };

    try {
      await transaction.query(
        `SET LOCAL statement_timeout = '${APP_STATEMENT_TIMEOUT_MS}ms'`,
      );
      const result = await work(transaction);
      await this.client.send(new CommitTransactionCommand({
        resourceArn: this.config.auroraClusterArn,
        secretArn: this.config.databaseSecretArn,
        transactionId,
      }));
      return result;
    } catch (error) {
      try {
        await this.client.send(new RollbackTransactionCommand({
          resourceArn: this.config.auroraClusterArn,
          secretArn: this.config.databaseSecretArn,
          transactionId,
        }));
      } catch {
        // Preserve the original database/business error. CloudTrail and the
        // Data API service expose rollback failures for operational diagnosis.
      }
      throw error;
    }
  }
}
