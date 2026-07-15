export class DomainError extends Error {
  public constructor(
    public readonly statusCode: number,
    public readonly code: string,
    message: string,
    public readonly retryable = false,
    public readonly fieldErrors: Record<string, string[]> = {},
  ) {
    super(message);
    this.name = "DomainError";
  }
}

export class ValidationClaimBusyError extends Error {
  public constructor() {
    super("This media event is already being validated by another invocation.");
    this.name = "ValidationClaimBusyError";
  }
}

export function isUniqueViolation(error: unknown): boolean {
  return error instanceof Error
    && (error.message.includes("duplicate key value violates unique constraint")
      || error.name === "ConflictException");
}
