import test from "node:test";
import assert from "node:assert/strict";
import { readFile, open } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import { resolve, relative } from "node:path";

const root = fileURLToPath(new URL("../web/public/library/", import.meta.url));
const catalog = JSON.parse(await readFile(resolve(root, "catalog.json"), "utf8"));

test("library contains multilingual works with unique editions", () => {
  assert.ok(catalog.length > 0);
  assert.equal(new Set(catalog.map(work => work.id)).size, catalog.length);
  for (const work of catalog) {
    assert.ok(work.title && work.author && work.id);
    assert.ok(work.editions.length >= 2, work.id);
    assert.equal(new Set(work.editions.map(e => e.language)).size, work.editions.length);
    assert.ok(work.editions.some(e => e.language === work.originalLanguage), work.id);
  }
  const languages = new Set(catalog.flatMap(w => w.editions.map(e => e.language)));
  const supported = new Set(["de", "en", "es", "fi", "fr", "ja", "ru"]);
  assert.ok(languages.size >= 2);
  assert.ok([...languages].every(language => supported.has(language)));
});

test("each edition is a local EPUB with source and rights information", async () => {
  for (const work of catalog) for (const edition of work.editions) {
    assert.equal(new URL(edition.source).protocol, "https:");
    assert.ok(edition.title && edition.rights);
    const path = resolve(root, edition.file);
    assert.ok(!relative(root, path).startsWith("..") && path.endsWith(".epub"));
    const handle = await open(path, "r");
    try {
      const header = Buffer.alloc(4);
      await handle.read(header, 0, 4, 0);
      assert.equal(header.toString("hex"), "504b0304", edition.file);
    } finally { await handle.close(); }
  }
});
