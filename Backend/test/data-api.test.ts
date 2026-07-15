import assert from "node:assert/strict";
import test from "node:test";
import {
  BeginTransactionCommand,
  CommitTransactionCommand,
  ExecuteStatementCommand,
  RDSDataClient,
  RollbackTransactionCommand,
} from "@aws-sdk/client-rds-data";
import { DataApiDatabase } from "../src/db/data-api.js";

const config = {
  auroraClusterArn: "arn:aws:rds:us-east-1:111111111111:cluster:fiveq",
  databaseSecretArn:
    "arn:aws:secretsmanager:us-east-1:111111111111:secret:fiveq-app-ABCDEF",
  databaseName: "fiveq",
};

test("the default Data API client disables hidden middleware retries", async () => {
  const database = new DataApiDatabase(config);
  const client = (database as unknown as { client: RDSDataClient }).client;
  assert.equal(await client.config.maxAttempts(), 1);
});

test("Data API transactions set a bounded local statement timeout first", async () => {
  const calls: unknown[] = [];
  const client = {
    send: async (command: unknown): Promise<Record<string, unknown>> => {
      calls.push(command);
      if (command instanceof BeginTransactionCommand) {
        return { transactionId: "transaction-1" };
      }
      if (command instanceof ExecuteStatementCommand) {
        return { formattedRecords: "[]" };
      }
      return {};
    },
  } as unknown as RDSDataClient;
  const database = new DataApiDatabase(config, client);

  await database.transaction(async (transaction) => {
    await transaction.query("SELECT 1");
  });

  assert.ok(calls[0] instanceof BeginTransactionCommand);
  assert.ok(calls[1] instanceof ExecuteStatementCommand);
  assert.equal(
    (calls[1] as ExecuteStatementCommand).input.sql,
    "SET LOCAL statement_timeout = '12000ms'",
  );
  assert.equal((calls[1] as ExecuteStatementCommand).input.continueAfterTimeout, false);
  assert.ok(calls[2] instanceof ExecuteStatementCommand);
  assert.equal((calls[2] as ExecuteStatementCommand).input.sql, "SELECT 1");
  assert.ok(calls[3] instanceof CommitTransactionCommand);
});

test("Aurora resume errors use bounded retries before opening a transaction", async () => {
  let beginAttempts = 0;
  const delays: number[] = [];
  const client = {
    send: async (command: unknown): Promise<Record<string, unknown>> => {
      if (command instanceof BeginTransactionCommand) {
        beginAttempts += 1;
        if (beginAttempts < 3) {
          const error = new Error("Aurora is resuming");
          error.name = "DatabaseResumingException";
          throw error;
        }
        return { transactionId: "transaction-1" };
      }
      if (command instanceof ExecuteStatementCommand) {
        return { formattedRecords: "[]" };
      }
      return {};
    },
  } as unknown as RDSDataClient;
  const database = new DataApiDatabase(
    config,
    client,
    async (attempt) => { delays.push(attempt); },
  );

  await database.transaction(async () => undefined);

  assert.equal(beginAttempts, 3);
  assert.deepEqual(delays, [0, 1]);
});

test("retryable non-transaction reads use the full bounded backoff budget", async () => {
  let executeAttempts = 0;
  const delays: number[] = [];
  const client = {
    send: async (command: unknown): Promise<Record<string, unknown>> => {
      if (command instanceof ExecuteStatementCommand) {
        executeAttempts += 1;
        if (executeAttempts < 5) {
          const error = new Error("Aurora is unavailable");
          error.name = "DatabaseUnavailableException";
          throw error;
        }
        return { formattedRecords: "[]" };
      }
      return {};
    },
  } as unknown as RDSDataClient;
  const database = new DataApiDatabase(
    config,
    client,
    async (attempt) => { delays.push(attempt); },
  );

  await database.query("SELECT 1", {}, { retryTransient: true });

  assert.equal(executeAttempts, 5);
  assert.deepEqual(delays, [0, 1, 2, 3]);
});

test("opened-transaction statements are never replayed after a transient error", async () => {
  let statementAttempts = 0;
  let rollbacks = 0;
  const delays: number[] = [];
  const client = {
    send: async (command: unknown): Promise<Record<string, unknown>> => {
      if (command instanceof BeginTransactionCommand) {
        return { transactionId: "transaction-1" };
      }
      if (command instanceof ExecuteStatementCommand) {
        if ((command.input.sql ?? "").startsWith("SET LOCAL")) {
          return { formattedRecords: "[]" };
        }
        statementAttempts += 1;
        const error = new Error("Aurora is unavailable");
        error.name = "DatabaseUnavailableException";
        throw error;
      }
      if (command instanceof RollbackTransactionCommand) {
        rollbacks += 1;
      }
      return {};
    },
  } as unknown as RDSDataClient;
  const database = new DataApiDatabase(
    config,
    client,
    async (attempt) => { delays.push(attempt); },
  );

  await assert.rejects(database.transaction(async (transaction) => {
    await transaction.query("UPDATE app.profiles SET updated_at = now()");
  }));

  assert.equal(statementAttempts, 1);
  assert.equal(rollbacks, 1);
  assert.deepEqual(delays, []);
});
