import test from "node:test";
import assert from "node:assert/strict";
import { readFile, open } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import { resolve, relative } from "node:path";
import { inflateRawSync } from "node:zlib";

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
  const supported = new Set(["de", "en", "es", "fi", "fr", "it", "ja", "pl", "ru"]);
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

// Read the ZIP central directory so compressed EPUBs are checked on every platform.
function zipEntries(buffer) {
  let end = buffer.length - 22;
  const limit = Math.max(0, end - 65535);
  while (end >= limit && buffer.readUInt32LE(end) !== 0x06054b50) end--;
  assert.ok(end >= limit, "missing ZIP directory");
  const count = buffer.readUInt16LE(end + 10);
  let offset = buffer.readUInt32LE(end + 16);
  const entries = new Map();
  for (let i = 0; i < count; i++) {
    assert.equal(buffer.readUInt32LE(offset), 0x02014b50);
    const method = buffer.readUInt16LE(offset + 10);
    const size = buffer.readUInt32LE(offset + 20);
    const nameSize = buffer.readUInt16LE(offset + 28);
    const extraSize = buffer.readUInt16LE(offset + 30);
    const commentSize = buffer.readUInt16LE(offset + 32);
    const local = buffer.readUInt32LE(offset + 42);
    const name = buffer.toString("utf8", offset + 46, offset + 46 + nameSize);
    const start = local + 30 + buffer.readUInt16LE(local + 26) + buffer.readUInt16LE(local + 28);
    const bytes = buffer.subarray(start, start + size);
    entries.set(name, () => method === 0 ? bytes : inflateRawSync(bytes));
    offset += 46 + nameSize + extraSize + commentSize;
  }
  return entries;
}

test("curated translations match the catalog and contain readable chapters", async () => {
  const manifest = JSON.parse(await readFile(new URL("./library-translations.json", import.meta.url), "utf8"));
  assert.equal(new Set(manifest.map(e => e.work + "/" + e.language)).size, manifest.length);
  for (const language of ["it", "de", "fr", "pl"]) {
    assert.ok(manifest.filter(e => e.language === language).length >= 4, language);
  }
  for (const entry of manifest) {
    const work = catalog.find(w => w.id === entry.work);
    assert.ok(work && work.originalLanguage !== entry.language, entry.work);
    const edition = work.editions.find(e => e.language === entry.language);
    assert.ok(edition, entry.work + "/" + entry.language);
    assert.equal(edition.source, entry.source);
    assert.equal(edition.rights, entry.rights);
    const files = zipEntries(await readFile(resolve(root, edition.file)));
    assert.ok(files.get("OEBPS/content.opf")().toString().includes("<dc:rights>"), edition.file);
    const chapters = [...files.keys()].filter(name => /^OEBPS\/c\d+\.xhtml$/.test(name));
    assert.ok(chapters.length > 0, edition.file);
    const text = chapters.map(name => files.get(name)().toString()).join("");
    assert.ok(text.includes("<p") && text.length > 3000, edition.file);
  }
});

test("Kafka and Dickens editions retain their attribution and chapters", async () => {
  const manifest = JSON.parse(await readFile(new URL("./kafka-dickens.json", import.meta.url), "utf8"));
  assert.equal(manifest.length, 5);
  for (const item of manifest) {
    if (item.catalog === false) {
      assert.ok(!catalog.some(w => w.id === item.id), item.id);
      continue;
    }
    const work = catalog.find(w => w.id === item.id);
    assert.ok(work, item.id);
    for (const entry of item.editions) {
      const edition = work.editions.find(e => e.language === entry.language);
      assert.ok(edition, `${item.id}/${entry.language}`);
      assert.equal(edition.source, entry.source);
      assert.equal(edition.rights, entry.rights);
      const files = zipEntries(await readFile(resolve(root, edition.file)));
      const opf = files.get("OEBPS/content.opf")().toString();
      assert.ok(opf.includes("<dc:source>") && opf.includes("<dc:rights>"), edition.file);
      const chapters = [...files.keys()].filter(name => /^OEBPS\/c\d+\.xhtml$/.test(name));
      if (entry.chapters) assert.equal(chapters.length, entry.chapters, edition.file);
      else if (entry.minimum) assert.ok(chapters.length >= entry.minimum, edition.file);
      assert.ok(chapters.length > 0, edition.file);
      for (const chapter of chapters) {
        const content = files.get(chapter)().toString();
        assert.ok(content.includes("<p>"), `${edition.file}/${chapter}`);
      }
    }
  }
  assert.ok(catalog.find(w => w.id === "a-christmas-carol").editions.some(e => e.language === "fi"));
});
