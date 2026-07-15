import assert from "node:assert/strict";
import test from "node:test";
import {
  contactLookupToken,
  contactNameHash,
  deviceTokenHash,
} from "../src/security.js";

const contactFixtures = new Map([
  ["José García", "9296e1d84b951e31a83a4b212c607e4502e4d378efc85850477e31a0ae01a75f"],
  ["Ａｌｉｃｅ", "2bd806c97f0e00af1a1fc3328fa763a9269723c8db8fac4f93af71db186d6e90"],
  ["İpek IŞIK", "44c2ea9174519f4f1581a253d4d827d615c6f102e12719cd70ec5fb650629e19"],
  ["Straße", "16d96952087774fee069b7585d3991b24d90c181c09b2129b4908c35baa7f0c0"],
  ["ﬃ", "10c825a38cbf050c85d7a19982b1755e1fe93936cf696be5d7b73c98b934a9ca"],
  ["Ångström", "b35727cee9bfa4223fd39fd5333c59931ea840f3ea5fc32061a40b366ce350d0"],
]);

test("contact-name hashes match the cross-platform normalization fixtures", () => {
  for (const [input, expected] of contactFixtures) {
    assert.equal(contactNameHash(input), expected);
  }
});

test("contact lookup tokens are keyed and device tokens are one-way hashes", () => {
  const nameHash = contactNameHash("Alice");
  assert.notEqual(contactLookupToken(nameHash, "pepper-a"), nameHash);
  assert.notEqual(
    contactLookupToken(nameHash, "pepper-a"),
    contactLookupToken(nameHash, "pepper-b"),
  );
  assert.match(deviceTokenHash("a".repeat(64)), /^[0-9a-f]{64}$/u);
  assert.notEqual(deviceTokenHash("a".repeat(64)), "a".repeat(64));
});
