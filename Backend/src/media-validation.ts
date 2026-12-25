import { execFile } from "node:child_process";
import { open } from "node:fs/promises";
import { promisify } from "node:util";
import { z } from "zod";
import {
  manifestDurationMs,
  maximumReelDurationMs,
  reelDurationLimitMessage,
  type CreatePublishAttemptRequest,
} from "./contracts.js";

const execFileAsync = promisify(execFile);

function safeToolError(error: unknown): Record<string, unknown> {
  if (!(error instanceof Error)) {
    return { errorName: "UnknownError" };
  }
  const details = error as Error & {
    code?: number | string;
    killed?: boolean;
    signal?: string;
    stderr?: string;
  };
  const sanitize = (value: string): string => value
    .replace(/https?:\/\/\S+/giu, "[redacted-url]")
    .replace(/[\r\n\t]+/gu, " ")
    .slice(0, 500);
  return {
    errorName: error.name,
    errorMessage: sanitize(error.message),
    ...(details.code === undefined ? {} : { errorCode: details.code }),
    ...(details.killed === undefined ? {} : { killed: details.killed }),
    ...(details.signal === undefined ? {} : { signal: details.signal }),
    ...(details.stderr === undefined ? {} : { stderr: sanitize(details.stderr) }),
  };
}

export function isTransientMediaToolFailure(error: unknown): boolean {
  if (!(error instanceof Error)) return false;
  const details = error as Error & {
    code?: number | string | null;
    killed?: boolean;
    signal?: string | null;
  };
  return details.killed === true
    || details.signal !== undefined && details.signal !== null
    || typeof details.code === "string";
}

const ffprobeOutputSchema = z.object({
  streams: z.array(z.object({
    codec_type: z.string(),
    codec_name: z.string().optional(),
    width: z.number().int().optional(),
    height: z.number().int().optional(),
    avg_frame_rate: z.string().optional(),
    r_frame_rate: z.string().optional(),
  }).passthrough()),
  format: z.object({
    format_name: z.string(),
    duration: z.string(),
  }).passthrough(),
});

export class MediaValidationError extends Error {
  public constructor(public readonly code: string, message: string) {
    super(message);
    this.name = "MediaValidationError";
  }
}

function frameRate(value: string | undefined): number {
  if (value === undefined) return Number.NaN;
  const [numerator, denominator] = value.split("/").map(Number);
  if (numerator === undefined || denominator === undefined || denominator === 0) {
    return Number.NaN;
  }
  return numerator / denominator;
}

export async function verifyProgressiveMp4(filePath: string): Promise<void> {
  const file = await open(filePath, "r");
  try {
    const { size: fileSize } = await file.stat();
    let offset = 0;
    let moovOffset: number | null = null;
    let mdatOffset: number | null = null;
    while (offset + 8 <= fileSize) {
      const header = Buffer.alloc(16);
      const { bytesRead } = await file.read(header, 0, 16, offset);
      if (bytesRead < 8) break;
      let atomSize = header.readUInt32BE(0);
      const atomType = header.toString("ascii", 4, 8);
      let headerSize = 8;
      if (atomSize === 1) {
        if (bytesRead < 16) {
          throw new MediaValidationError("invalid_mp4_atoms", "An extended MP4 atom is truncated.");
        }
        const extended = header.readBigUInt64BE(8);
        if (extended > BigInt(Number.MAX_SAFE_INTEGER)) {
          throw new MediaValidationError("invalid_mp4_atoms", "An MP4 atom is too large.");
        }
        atomSize = Number(extended);
        headerSize = 16;
      } else if (atomSize === 0) {
        atomSize = fileSize - offset;
      }
      if (atomSize < headerSize || offset + atomSize > fileSize) {
        throw new MediaValidationError("invalid_mp4_atoms", "The MP4 atom table is invalid.");
      }
      if (atomType === "moov" && moovOffset === null) moovOffset = offset;
      if (atomType === "mdat" && mdatOffset === null) mdatOffset = offset;
      offset += atomSize;
    }
    if (moovOffset === null || mdatOffset === null || moovOffset > mdatOffset) {
      throw new MediaValidationError(
        "mp4_not_progressive",
        "The MP4 metadata atom must precede the media payload.",
      );
    }
  } finally {
    await file.close();
  }
}

export interface ProbeResult {
  readonly width: number;
  readonly height: number;
  readonly durationMs: number;
}

export function reelCoverFrameMs(manifest: CreatePublishAttemptRequest): number {
  const firstChapter = manifest.chapters
    .toSorted((left, right) => left.position - right.position)[0];
  if (firstChapter === undefined) {
    throw new MediaValidationError("empty_manifest", "The publish manifest has no chapters.");
  }
  return firstChapter.titleCardDurationMs + firstChapter.coverFrameMs;
}

export async function probeMedia(
  filePath: string,
  manifest: CreatePublishAttemptRequest,
  ffprobePath = process.env["FFPROBE_PATH"] ?? "/usr/bin/ffprobe",
): Promise<ProbeResult> {
  await verifyProgressiveMp4(filePath);
  let stdout: string;
  try {
    const result = await execFileAsync(ffprobePath, [
      "-v", "error",
      "-show_streams",
      "-show_format",
      "-of", "json",
      filePath,
    ], { maxBuffer: 2 * 1_024 * 1_024, timeout: 60_000 });
    stdout = result.stdout;
  } catch (error) {
    console.error(JSON.stringify({
      event: "ffprobe_execution_failed",
      ...safeToolError(error),
    }));
    if (isTransientMediaToolFailure(error)) {
      throw new Error("ffprobe execution failed transiently", { cause: error });
    }
    throw new MediaValidationError("ffprobe_failed", "ffprobe could not inspect the uploaded MP4.");
  }
  let parsed: z.infer<typeof ffprobeOutputSchema>;
  try {
    parsed = ffprobeOutputSchema.parse(JSON.parse(stdout));
  } catch {
    throw new MediaValidationError("invalid_ffprobe_output", "ffprobe returned incomplete metadata.");
  }
  if (!parsed.format.format_name.split(",").some((name) => name === "mp4" || name === "mov")) {
    throw new MediaValidationError("invalid_container", "The upload is not an MP4 container.");
  }
  const videoStreams = parsed.streams.filter((stream) => stream.codec_type === "video");
  const audioStreams = parsed.streams.filter((stream) => stream.codec_type === "audio");
  if (
    videoStreams.length !== 1
    || audioStreams.length !== 1
    || parsed.streams.length !== 2
  ) {
    throw new MediaValidationError(
      "unexpected_media_streams",
      "The MP4 must contain exactly one video stream and one audio stream.",
    );
  }
  const video = videoStreams[0];
  const audio = audioStreams[0];
  if (video?.codec_name !== "h264" || video.width !== 1_080 || video.height !== 1_920) {
    throw new MediaValidationError("invalid_video_format", "Video must be 1080x1920 H.264.");
  }
  if (audio?.codec_name !== "aac") {
    throw new MediaValidationError("invalid_audio_format", "Audio must use AAC.");
  }
  const framesPerSecond = frameRate(video.avg_frame_rate ?? video.r_frame_rate);
  if (!Number.isFinite(framesPerSecond) || Math.abs(framesPerSecond - 30) > 0.05) {
    throw new MediaValidationError("invalid_frame_rate", "Video must be 30 fps.");
  }
  const durationMs = Math.round(Number(parsed.format.duration) * 1_000);
  validateMediaDuration(durationMs, manifest);
  return { width: video.width, height: video.height, durationMs };
}

export function validateMediaDuration(durationMs: number, manifest: CreatePublishAttemptRequest): void {
  if (!Number.isFinite(durationMs) || durationMs < 1) {
    throw new MediaValidationError("invalid_duration", "The reel duration is invalid.");
  }
  if (durationMs > maximumReelDurationMs) {
    throw new MediaValidationError("invalid_duration", reelDurationLimitMessage);
  }
  // Preserve the original allowance for older exports. New renders enforce
  // the same 100 ms of frame and container rounding as the iOS exporter.
  const toleranceMs = manifest.endCardDurationMs === undefined ? 1_000 : 100;
  if (Math.abs(durationMs - manifestDurationMs(manifest)) > toleranceMs) {
    throw new MediaValidationError(
      "timeline_mismatch",
      "The media duration does not match the frozen publish timeline.",
    );
  }
}
