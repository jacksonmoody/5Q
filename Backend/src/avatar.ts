import { sha256Hex, stableRequestHash } from "./security.js";

function accountPrefix(subject: string): string {
  return `avatars/${sha256Hex(subject)}/`;
}

// A direct upload happens before the profile transaction. Never let it write
// to a committed picture, even if a user switches back to the same photo.
// A retry of the same bytes against an unchanged profile reuses its object.
// A failed save cannot safely delete the candidate since another request
// may still commit it. Abandoned objects under avatars/ have no expiry rule.
export function avatarUploadTarget(
  mediaBaseUrl: string,
  subject: string,
  revision: string,
  checksum: string,
): { key: string; avatarUrl: string } {
  const key = `${accountPrefix(subject)}${stableRequestHash([subject, revision, checksum])}.jpg`;
  const url = new URL(key, `${mediaBaseUrl}/`);
  url.searchParams.set("v", checksum);
  return { key, avatarUrl: url.href };
}

export function ownedAvatarKey(
  mediaBaseUrl: string,
  subject: string,
  avatarUrl: string,
): string | undefined {
  const prefix = accountPrefix(subject);
  const base = new URL(prefix, `${mediaBaseUrl}/`).href;
  if (!avatarUrl.startsWith(base)) return undefined;
  // Existing accounts may retain or retire the legacy profile.jpg.
  const match = /^((?:profile|[a-f0-9]{64})\.jpg)\?v=[a-f0-9]{64}$/u.exec(
    avatarUrl.slice(base.length),
  );
  return match ? prefix + match[1] : undefined;
}
