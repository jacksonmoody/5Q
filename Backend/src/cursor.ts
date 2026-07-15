import { z } from "zod";
import { DomainError } from "./errors.js";

const timelineCursorSchema = z.object({
  timestamp: z.string().datetime({ offset: true }),
  id: z.string().uuid(),
});

const searchCursorSchema = z.object({
  handle: z.string().min(1),
  id: z.string().uuid(),
});

export type TimelineCursor = z.infer<typeof timelineCursorSchema>;
export type SearchCursor = z.infer<typeof searchCursorSchema>;

export function encodeCursor(value: TimelineCursor | SearchCursor): string {
  return Buffer.from(JSON.stringify(value), "utf8").toString("base64url");
}

function decode(cursor: string): unknown {
  try {
    return JSON.parse(Buffer.from(cursor, "base64url").toString("utf8"));
  } catch {
    throw new DomainError(400, "invalid_cursor", "The pagination cursor is invalid.");
  }
}

export function decodeTimelineCursor(cursor: string | undefined): TimelineCursor | null {
  if (cursor === undefined) {
    return null;
  }
  const result = timelineCursorSchema.safeParse(decode(cursor));
  if (!result.success) {
    throw new DomainError(400, "invalid_cursor", "The pagination cursor is invalid.");
  }
  return result.data;
}

export function decodeSearchCursor(cursor: string | undefined): SearchCursor | null {
  if (cursor === undefined) {
    return null;
  }
  const result = searchCursorSchema.safeParse(decode(cursor));
  if (!result.success) {
    throw new DomainError(400, "invalid_cursor", "The pagination cursor is invalid.");
  }
  return result.data;
}
