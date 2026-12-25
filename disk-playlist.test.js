"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs/promises");
const os = require("node:os");
const path = require("node:path");
const { loadFolder, renamePlaylist } = require("./disk-playlist.js");
const { createServer } = require("./server.js");
const Playlist = require("./playlist.js");
const Wav = require("./wav.js");
const diskMoves = require("./exclusive-rename.js");

async function fixture(t, files) {
  const directory = await fs.mkdtemp(path.join(os.tmpdir(), "djscan-test-"));
  t.after(() => fs.rm(directory, { recursive: true, force: true }));
  for (const [name, content] of Object.entries(files)) await fs.writeFile(path.join(directory, name), content);
  return directory;
}

test("charge les WAV sans suivre les liens ni afficher les fichiers auxiliaires AppleDouble", async (t) => {
  const directory = await fixture(t, { "010 - Dix.wav": "D", "002 - Deux.WAV": "B", "._002 - Deux.WAV": "métadonnées macOS", "notes.txt": "note" });
  await fs.symlink(path.join(directory, "010 - Dix.wav"), path.join(directory, "lien.wav"));
  const folder = await loadFolder(directory);
  assert.deepEqual(folder.entries.map((entry) => entry.name), ["002 - Deux.WAV", "010 - Dix.wav"]);
});

test("permute les originaux sur disque sans modifier leurs données ni leurs inodes", async (t) => {
  const directory = await fixture(t, { "001 - A.wav": "A", "002 - B.wav": "B" });
  const folder = await loadFolder(directory);
  const [a, b] = folder.entries;
  assert.equal(await renamePlaylist(folder, [{ id: b.id, title: "A" }, { id: a.id, title: "B" }]), 2);
  assert.equal(await fs.readFile(path.join(directory, "001 - A.wav"), "utf8"), "B");
  assert.equal(await fs.readFile(path.join(directory, "002 - B.wav"), "utf8"), "A");
  assert.equal((await fs.stat(path.join(directory, "001 - A.wav"))).ino, b.stat.ino);
  assert.equal((await fs.stat(path.join(directory, "002 - B.wav"))).ino, a.stat.ino);
  assert.deepEqual((await fs.readdir(directory)).sort(), ["001 - A.wav", "002 - B.wav"]);
});

test("refuse les conflits et les chemins saisis comme titres sans modifier les originaux", async (t) => {
  const directory = await fixture(t, { "source.wav": "source", "001 - Occupé.wav": "existant" });
  const folder = await loadFolder(directory);
  const source = folder.entries.find((entry) => entry.name === "source.wav");
  await assert.rejects(renamePlaylist(folder, [{ id: source.id, title: "Occupé" }]), /existe déjà/);
  await assert.rejects(renamePlaylist(folder, [{ id: source.id, title: "../hors-dossier" }]), /caractère interdit/);
  assert.equal(await fs.readFile(path.join(directory, "source.wav"), "utf8"), "source");
  assert.equal(await fs.readFile(path.join(directory, "001 - Occupé.wav"), "utf8"), "existant");
  assert.equal((await fs.readdir(directory)).length, 2);
});

test("refuse de renommer un fichier modifié depuis l’ouverture du dossier", async (t) => {
  const directory = await fixture(t, { "source.wav": "source" });
  const folder = await loadFolder(directory);
  await fs.writeFile(path.join(directory, "source.wav"), "nouvelle prise");
  await assert.rejects(renamePlaylist(folder, [{ id: folder.entries[0].id, title: "Titre" }]), /a changé/);
  assert.deepEqual(await fs.readdir(directory), ["source.wav"]);
});

test("remplace les anciens numéros et conserve les données après plusieurs renommages", async (t) => {
  const directory = await fixture(t, { "1 - Ancien.wav": "A", "09_Autre.wav": "B" });
  let folder = await loadFolder(directory);
  const items = [...folder.entries].reverse().map((entry) => ({ id: entry.id, title: Playlist.initialTitle(entry.name) }));
  await renamePlaylist(folder, items);
  assert.equal(await fs.readFile(path.join(directory, "001 - Autre.wav"), "utf8"), "B");
  assert.equal(await fs.readFile(path.join(directory, "002 - Ancien.wav"), "utf8"), "A");
  folder = await loadFolder(directory);
  assert.equal(await renamePlaylist(folder, folder.entries.map((entry) => ({ id: entry.id, title: Playlist.initialTitle(entry.name) }))), 0);
  assert.deepEqual((await fs.readdir(directory)).sort(), ["001 - Autre.wav", "002 - Ancien.wav"]);
});

test("affiche les caractéristiques PCM et signale les WAV non reconnus sans les convertir", async (t) => {
  const data = Buffer.from(await Wav.createWav([Wav.encodePcm16(new Float32Array(960))], 2).arrayBuffer());
  const common = Buffer.from(data);
  common.writeUInt32LE(44100, 24);
  common.writeUInt32LE(176400, 28);
  const directory = await fixture(t, { "48k.wav": data, "44k.wav": common, "invalide.wav": "pas un WAV" });
  const folder = await loadFolder(directory);
  const formats = Object.fromEntries(folder.entries.map((entry) => [entry.name, entry.format]));
  assert.deepEqual(formats["44k.wav"], { encoding: "PCM", channels: 2, sampleRate: 44100, bits: 16, standardPcm: true });
  assert.equal(formats["48k.wav"].sampleRate, 48000);
  assert.equal(formats["48k.wav"].standardPcm, false);
  assert.match(formats["invalide.wav"].issue, /non reconnu/);
  assert.deepEqual(await fs.readFile(path.join(directory, "48k.wav")), data);
});

test("restaure les originaux si une erreur survient pendant l’application des noms", async (t) => {
  const directory = await fixture(t, { "A.wav": "A", "B.wav": "B" });
  t.mock.method(fs, "link", async () => {
    throw Object.assign(new Error("Liens non pris en charge"), { code: "ENOTSUP" });
  });
  const folder = await loadFolder(directory);
  const rename = diskMoves.renameExclusive;
  t.mock.method(diskMoves, "renameExclusive", async (source, target) => {
    if (path.basename(target) === "002 - Deux.wav") throw new Error("Échec simulé");
    return rename(source, target);
  });
  await assert.rejects(renamePlaylist(folder, [
    { id: folder.entries[0].id, title: "Un" },
    { id: folder.entries[1].id, title: "Deux" },
  ]), /noms originaux conservés/);
  assert.deepEqual((await fs.readdir(directory)).sort(), ["A.wav", "B.wav"]);
  assert.equal(await fs.readFile(path.join(directory, "A.wav"), "utf8"), "A");
  assert.equal(await fs.readFile(path.join(directory, "B.wav"), "utf8"), "B");
});

test("renomme et permute même si les liens physiques ne sont pas pris en charge", async (t) => {
  const audioA = Buffer.alloc(1024 * 1024 + 17, 0x41);
  const audioB = Buffer.from("B");
  const directory = await fixture(t, { "001 - A.wav": audioA, "002 - B.wav": audioB });
  t.mock.method(fs, "link", async () => {
    throw Object.assign(new Error("Liens physiques non pris en charge"), { code: "ENOTSUP" });
  });
  const folder = await loadFolder(directory);
  assert.equal(await renamePlaylist(folder, [
    { id: folder.entries[1].id, title: "A" },
    { id: folder.entries[0].id, title: "B" },
  ]), 2);
  assert.deepEqual(await fs.readFile(path.join(directory, "001 - A.wav")), audioB);
  assert.deepEqual(await fs.readFile(path.join(directory, "002 - B.wav")), audioA);
  assert.ok(fs.link.mock.callCount() > 0);
  assert.deepEqual((await fs.readdir(directory)).sort(), ["001 - A.wav", "002 - B.wav"]);
});

test("n’écrase pas un fichier créé après la vérification des conflits", async (t) => {
  const directory = await fixture(t, { "A.wav": "original" });
  const folder = await loadFolder(directory);
  t.mock.method(fs, "link", async () => {
    throw Object.assign(new Error("Liens non pris en charge"), { code: "ENOTSUP" });
  });
  const rename = diskMoves.renameExclusive;
  t.mock.method(diskMoves, "renameExclusive", async (source, target) => {
    if (path.basename(target) === "001 - Nouveau.wav") await fs.writeFile(target, "fichier extérieur");
    return rename(source, target);
  });
  await assert.rejects(renamePlaylist(folder, [{ id: folder.entries[0].id, title: "Nouveau" }]), /EEXIST/);
  assert.equal(await fs.readFile(path.join(directory, "A.wav"), "utf8"), "original");
  assert.equal(await fs.readFile(path.join(directory, "001 - Nouveau.wav"), "utf8"), "fichier extérieur");
  assert.deepEqual((await fs.readdir(directory)).sort(), ["001 - Nouveau.wav", "A.wav"]);
});

for (const failure of ["espace insuffisant", "copie corrompue"]) {
  test(`conserve la source et nettoie la copie incomplète en cas de ${failure}`, async (t) => {
    const directory = await fixture(t, { "A.wav": "audio original" });
    const folder = await loadFolder(directory);
    t.mock.method(fs, "link", async () => {
      throw Object.assign(new Error("Liens non pris en charge"), { code: "ENOTSUP" });
    });
    const open = fs.open;
    t.mock.method(fs, "open", async (file, flags, mode) => {
      const handle = await open(file, flags, mode);
      if (flags === "wx+") {
        const write = handle.write.bind(handle);
        t.mock.method(handle, "write", async (buffer, offset, length, position) => {
          if (failure === "espace insuffisant") throw Object.assign(new Error("Disque plein"), { code: "ENOSPC" });
          const damaged = Buffer.from(buffer.subarray(offset, offset + length));
          damaged[0] ^= 1;
          return write(damaged, 0, damaged.length, position);
        });
      }
      return handle;
    });
    await assert.rejects(renamePlaylist(folder, [{ id: folder.entries[0].id, title: "Nouveau" }]), failure === "espace insuffisant" ? /Espace libre insuffisant/ : /SHA-256/);
    assert.deepEqual(await fs.readdir(directory), ["A.wav"]);
    assert.equal(await fs.readFile(path.join(directory, "A.wav"), "utf8"), "audio original");
  });
}

test("le serveur ouvre, lit et renomme réellement les WAV, uniquement depuis son origine", async (t) => {
  const directory = await fixture(t, { "A.wav": "audio A", "B.wav": "audio B", "C.wav": "audio C" });
  let selectedDirectory = directory;
  const server = createServer({ chooseFolder: async () => selectedDirectory });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  t.after(() => new Promise((resolve) => server.close(resolve)));
  const origin = `http://127.0.0.1:${server.address().port}`;
  const post = (route, data, headers = { Origin: origin }) => fetch(origin + route, {
    method: "POST",
    headers: { "Content-Type": "application/json", ...headers },
    body: JSON.stringify(data),
  });
  const djmax = await fetch(`${origin}/djmax.html`);
  assert.equal(djmax.status, 200);
  assert.match(await djmax.text(), /DJMax\.app/);
  assert.equal((await post("/api/folder", { directory }, { Origin: "https://example.com" })).status, 403);
  const opened = await post("/api/select-folder", {});
  assert.equal(opened.status, 200);
  const folder = await opened.json();
  const audio = await fetch(`${origin}/api/audio?${new URLSearchParams({ session: folder.session, id: folder.files[0].id })}`);
  assert.equal(await audio.text(), "audio A");
  const renamed = await post("/api/rename", {
    session: folder.session,
    items: [{ id: folder.files[1].id, title: "Final" }, { id: folder.files[0].id, title: "Intro" }],
  });
  assert.equal(renamed.status, 200);
  const result = await renamed.json();
  assert.equal(result.renamed, 2);
  assert.deepEqual(result.files.map((file) => file.name), ["001 - Final.wav", "002 - Intro.wav"]);
  assert.equal(await fs.readFile(path.join(directory, "001 - Final.wav"), "utf8"), "audio B");
  assert.equal(await fs.readFile(path.join(directory, "002 - Intro.wav"), "utf8"), "audio A");
  assert.equal(await fs.readFile(path.join(directory, "C.wav"), "utf8"), "audio C");
  selectedDirectory = null;
  const cancelled = await post("/api/select-folder", {});
  assert.deepEqual(await cancelled.json(), { cancelled: true });
  assert.equal((await fetch(`${origin}/api/audio?session=inconnu&id=inconnu`)).status, 400);
});
