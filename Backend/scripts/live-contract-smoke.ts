// Use two disposable, already-onboarded accounts, without registered push devices.
// Inject short-lived access tokens into the process, never command-line arguments.
// FIVEQ_SMOKE_ISOLATED=1, FIVEQ_SMOKE_VIEWER_TOKEN, FIVEQ_SMOKE_AUTHOR_TOKEN
// Optional FIVEQ_SMOKE_API_URL (HTTPS base including /v1), FIVEQ_SMOKE_REEL_ID
// (a published test video belonging to the author, required for engagement).
// A live run leaves declined questions. Media checks leave comments, views and
// share counts. The fixture owner must remove the isolated data after testing.
import { randomUUID } from "node:crypto";
import type { ZodType } from "zod";
import {
  apiErrorSchema, commentPageSchema, commentSchema, followResponseSchema,
  healthResponseSchema, likeResponseSchema, playbackSessionResponseSchema,
  profilePageSchema, profileSchema, questionPageSchema, questionSchema,
  reelPageSchema, reelSchema, shareResponseSchema, uuidSchema, viewResponseSchema,
  type Profile, type Reel,
} from "../src/contracts.js";
import { contactNameHash } from "../src/security.js";

// Only controlled messages reach the console. Never log headers, bodies, URLs
// with query parameters, signed playback cookies, or exception internals.
class SmokeFailure extends Error {}

function check(condition: unknown, message: string): asserts condition {
  if (!condition) throw new SmokeFailure(message);
}

function client(base: string, accessToken: string) {
  return async function request<T>(
    path: string, schema: ZodType<T>, method = "GET", body?: unknown,
    key: string = randomUUID(), status = 200,
  ): Promise<T> {
    const operation = method + " " + path.split("?")[0];
    const headers = new Headers({ Authorization: "Bearer " + accessToken });
    if (method !== "GET") headers.set("Idempotency-Key", key);
    if (body !== undefined) headers.set("Content-Type", "application/json");
    const response = await fetch(base + path, {
      headers, method, redirect: "error", signal: AbortSignal.timeout(45_000),
      ...(body === undefined ? {} : { body: JSON.stringify(body) }),
    }).catch(() => { throw new SmokeFailure(operation + " network failure"); });
    const result: unknown = await response.json().catch(() => null);
    if (response.status !== status) {
      const error = apiErrorSchema.safeParse(result);
      const code = error.success && /^[a-z_0-9]{1,60}$/u.test(error.data.error.code)
        ? " (" + error.data.error.code + ")" : "";
      throw new SmokeFailure(operation + " returned " + response.status + code);
    }
    const parsed = schema.safeParse(result);
    check(parsed.success, operation + " returned an invalid response");
    return parsed.data;
  };
}

type Client = ReturnType<typeof client>;

async function checkContacts(viewer: Client, me: Profile, author: Profile) {
  const hash = contactNameHash(author.displayName);
  const matches = await viewer("/contacts/matches", profilePageSchema, "POST", {
    nameHashes: [hash, hash, contactNameHash(me.displayName)],
  });
  check(matches.items.filter(({ id }) => id === author.id).length === 1, "Missing or duplicate contact");
  check(!matches.items.some(({ id }) => id === me.id), "Contacts included the viewer");
  console.log("PASS contacts, deduplication and self-exclusion");
}

async function checkQuestion(
  viewer: Client, author: Client, me: Profile, recipient: Profile, sourceChapterId?: string,
) {
  const key = randomUUID();
  const body = {
    recipientId: recipient.id, sourceChapterId,
    text: sourceChapterId ? "What happened next?" : "What inspired this project?",
  };
  const send = () => viewer("/questions", questionSchema, "POST", body, key, 201);
  const question = await send();
  check(question.asker.id === me.id && question.recipient.id === recipient.id
    && question.state === "pending" && question.sourceChapterId === (sourceChapterId ?? null)
    && question.text === body.text, "Incorrect question or chapter");
  const path = "/questions/answerable?limit=50";
  try {
    check((await send()).id === question.id, "A question retry changed the question ID");
    const inbox = await author(path, questionPageSchema);
    check(inbox.items.some(({ id }) => id === question.id), "Question absent from Answer");
  } finally {
    const declined = await author("/questions/" + question.id + "/decline", questionSchema, "POST");
    check(declined.id === question.id && declined.state === "declined", "Decline failed");
  }
  const refreshed = await author(path, questionPageSchema);
  check(!refreshed.items.some(({ id }) => id === question.id), "Declined question remained in Answer");
  console.log("PASS " + (sourceChapterId ? "follow-up" : "question") + ", retry, Answer and decline");
}

async function checkPlayback(viewer: Client, reel: Reel) {
  const session = await viewer("/media/playback-session", playbackSessionResponseSchema, "POST", {
    reelId: reel.id,
  });
  const url = new URL(session.mediaUrl);
  check(session.reelId === reel.id && session.mediaUrl === reel.media.url
    && url.protocol === "https:" && url.hostname.endsWith(".cloudfront.net")
    && url.pathname.startsWith("/published/" + reel.id + "/")
    && Date.parse(session.expiresAt) > Date.now(), "Playback session mismatch");
  check(new Set(session.cookies.map(({ name }) => name)).size === 3
    && session.cookies.every((cookie) => cookie.domain === url.hostname
      && url.pathname.startsWith(cookie.path) && Date.parse(cookie.expiresAt) > Date.now()),
  "Missing or incorrectly scoped playback cookies");
  const response = await fetch(url, {
    headers: {
      Range: "bytes=0-31",
      Cookie: session.cookies.map(({ name, value }) => name + "=" + value).join("; "),
    },
    redirect: "error", signal: AbortSignal.timeout(30_000),
  });
  if (response.status !== 206) {
    await response.body?.cancel();
    throw new SmokeFailure("Signed media range returned " + response.status);
  }
  const bytes = Buffer.from(await response.arrayBuffer());
  check(bytes.length === 32 && bytes.toString("ascii", 4, 8) === "ftyp", "Missing MP4 file header");
  console.log("PASS signed playback session and MP4 range");
}

async function checkEngagement(viewer: Client, me: Profile, reel: Reel) {
  const path = "/reels/" + reel.id;
  const changeLike = (like: boolean) => viewer(path + "/like", likeResponseSchema, like ? "PUT" : "DELETE");
  try {
    const liked = await changeLike(!reel.viewerHasLiked);
    check(liked.reelId === reel.id && liked.liked !== reel.viewerHasLiked
      && liked.likeCount === reel.likeCount + (liked.liked ? 1 : -1), "Like count mismatch");
    const read = await viewer(path, reelSchema);
    check(read.viewerHasLiked === liked.liked && read.likeCount === liked.likeCount, "Like not persisted");
  } finally {
    const restored = await changeLike(reel.viewerHasLiked);
    check(restored.liked === reel.viewerHasLiked && restored.likeCount === reel.likeCount, "Like restore failed");
  }

  const commentKey = randomUUID();
  const text = "Thanks for sharing your perspective!";
  const post = () => viewer(path + "/comments", commentSchema, "POST", { text }, commentKey, 201);
  const comment = await post();
  check(comment.author.id === me.id && comment.text === text && comment.reelId === reel.id
    && (await post()).id === comment.id, "Comment or retry mismatch");
  const ids = new Set<string>();
  let cursor: string | null = null;
  do {
    const query = new URLSearchParams({ limit: ids.size === 0 ? "1" : "50" });
    if (cursor) query.set("cursor", cursor);
    const page = await viewer(path + "/comments?" + query.toString(), commentPageSchema);
    for (const row of page.items) {
      check(row.reelId === reel.id && !ids.has(row.id), "Duplicate or misplaced comment");
      ids.add(row.id);
    }
    check(page.nextCursor === null || page.items.length > 0, "Comment pagination stalled");
    cursor = page.nextCursor;
  } while (cursor && ids.size <= reel.commentCount + 1);
  check(ids.has(comment.id) && ids.size === reel.commentCount + 1, "Comments list mismatch");

  const view = () => viewer(path + "/views", viewResponseSchema, "POST");
  const viewed = await view();
  check(viewed.reelId === reel.id && [reel.uniqueViewCount, reel.uniqueViewCount + 1].includes(viewed.uniqueViewCount)
    && (await view()).uniqueViewCount === viewed.uniqueViewCount, "Unique view mismatch");
  const shareKey = randomUUID();
  const share = () => viewer(path + "/shares", shareResponseSchema, "POST", undefined, shareKey);
  const shared = await share();
  check(shared.reelId === reel.id && shared.shareCount === reel.shareCount + 1
    && (await share()).shareCount === shared.shareCount, "Share retry mismatch");
  const updated = await viewer(path, reelSchema);
  check(updated.shareCount === shared.shareCount && updated.uniqueViewCount === viewed.uniqueViewCount
    && updated.commentCount === ids.size && updated.viewerHasLiked === reel.viewerHasLiked
    && updated.likeCount === reel.likeCount, "Final engagement counts mismatch");
  console.log("PASS like/unlike, comments, unique views, shares and retries");
}

async function run() {
  const mode = process.argv[2] ?? "live";
  check(["live", "contacts", "engagement"].includes(mode), "Expected live, contacts or engagement");
  check(process.env["FIVEQ_SMOKE_ISOLATED"] === "1", "Use FIVEQ_SMOKE_ISOLATED=1 only for disposable test accounts.");
  const viewerToken = process.env["FIVEQ_SMOKE_VIEWER_TOKEN"];
  const authorToken = process.env["FIVEQ_SMOKE_AUTHOR_TOKEN"];
  check(viewerToken && authorToken, "Provide FIVEQ_SMOKE_VIEWER_TOKEN and FIVEQ_SMOKE_AUTHOR_TOKEN.");
  const base = (process.env["FIVEQ_SMOKE_API_URL"] ?? "https://api.5q.io/v1").replace(/\/+$/u, "");
  const url = new URL(base);
  check(url.protocol === "https:" && !url.username && !url.password && !url.search && !url.hash
    && url.pathname.endsWith("/v1"), "Expected an HTTPS FIVEQ_SMOKE_API_URL ending with /v1");
  const reelID = uuidSchema.optional().safeParse(process.env["FIVEQ_SMOKE_REEL_ID"]);
  check(reelID.success && (mode !== "engagement" || reelID.data), "Supply a valid FIVEQ_SMOKE_REEL_ID.");
  const viewer = client(base, viewerToken);
  const author = client(base, authorToken);
  await viewer("/health", healthResponseSchema);
  const me = await viewer("/me", profileSchema);
  const recipient = await author("/me", profileSchema);
  check(me.id !== recipient.id, "Use two distinct isolated accounts.");
  console.log("PASS health and both profiles");
  if (mode !== "engagement") await checkContacts(viewer, me, recipient);
  if (mode === "contacts") return;

  const profilePath = "/profiles/" + recipient.id;
  const profile = await viewer(profilePath, profileSchema);
  check(profile.id === recipient.id, "Unexpected author profile");
  const results = await viewer("/profiles?query=" + encodeURIComponent(recipient.handle), profilePageSchema);
  check(results.items.some(({ id }) => id === recipient.id), "Author missing from search");
  const reel = reelID.data ? await viewer("/reels/" + reelID.data, reelSchema) : undefined;
  if (reel) {
    check(reel.id === reelID.data && reel.author.id === recipient.id, "Reel must belong to the test author");
  }

  const follow = (enabled: boolean) => viewer(profilePath + "/follow", followResponseSchema, enabled ? "PUT" : "DELETE");
  try {
    const followed = await follow(true);
    check(followed.profileId === recipient.id && followed.following, "Follow failed");
    for (const path of ["/profiles?following=true", "/profiles/" + me.id + "/following"]) {
      const list = await viewer(path, profilePageSchema);
      check(list.items.some(({ id }) => id === recipient.id), "Missing following relationship");
    }
    const followers = await author(profilePath + "/followers", profilePageSchema);
    check(followers.items.some(({ id }) => id === me.id), "Missing follower");
    console.log("PASS search, follow, following and followers");
    if (mode === "live") await checkQuestion(viewer, author, me, recipient);
    if (reel) {
      for (const path of ["/feed", profilePath + "/reels"]) {
        const list = await viewer(path + "?limit=50", reelPageSchema);
        check(list.items.some(({ id }) => id === reel.id), "Test reel missing from feed or author videos");
      }
      await checkPlayback(viewer, reel);
      await checkEngagement(viewer, me, reel);
      if (mode === "live") await checkQuestion(viewer, author, me, recipient, reel.chapters[0]!.id);
    } else {
      console.log("SKIP media, engagement and follow-up (no FIVEQ_SMOKE_REEL_ID)");
    }
  } finally {
    if (!profile.isFollowedByViewer) {
      const restored = await follow(false);
      check(!restored.following && !(await viewer(profilePath, profileSchema)).isFollowedByViewer,
        "Follow restore failed");
      console.log("PASS unfollow and restore");
    }
  }
}

run().catch((error: unknown) => {
  console.error(error instanceof SmokeFailure ? error.message : "Smoke failed (network or configuration error).");
  process.exitCode = 1;
});
