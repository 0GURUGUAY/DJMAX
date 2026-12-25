"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const { outputName, initialTitle, fileName, move, copyPlaylist } = require("./playlist.js");

test("numérote dans l’ordre avec suffisamment de chiffres", () => {
  assert.equal(outputName("Titre.wav", 0, 3), "001 - Titre.wav");
  assert.equal(outputName("Titre.mp3", 999, 1000), "1000 - Titre.mp3");
});

test("déplace un morceau sans changer les autres", () => {
  const tracks = ["a", "b", "c"];
  move(tracks, 0, 2);
  assert.deepEqual(tracks, ["b", "c", "a"]);
  move(tracks, 2, 0);
  assert.deepEqual(tracks, ["a", "b", "c"]);
});

function fakeDirectory(existing = {}) {
  const files = new Map(Object.entries(existing));
  return {
    files,
    async getFileHandle(name, options) {
      if (!files.has(name) && !options?.create) throw new DOMException("Missing", "NotFoundError");
      if (!files.has(name)) files.set(name, "");
      return {
        async createWritable() {
          return new WritableStream({
            write(chunk) { files.set(name, files.get(name) + chunk); },
          });
        },
      };
    },
  };
}

function track(name, content) {
  return { file: { name, stream: () => new ReadableStream({ start(controller) { controller.enqueue(content); controller.close(); } }) } };
}

test("copie le contenu sous les noms correspondant à l’ordre", async () => {
  const directory = fakeDirectory();
  const progress = [];
  const result = await copyPlaylist(directory, [track("b.wav", "B"), track("a.wav", "A")], (done) => progress.push(done));
  assert.equal(result, 2);
  assert.deepEqual([...directory.files], [["001 - b.wav", "B"], ["002 - a.wav", "A"]]);
  assert.deepEqual(progress, [1, 2]);
});

test("refuse toute copie si un nom de destination existe déjà", async () => {
  const directory = fakeDirectory({ "002 - b.wav": "original" });
  await assert.rejects(copyPlaylist(directory, [track("a.wav", "A"), track("b.wav", "B")], () => {}), /existe déjà/);
  assert.deepEqual([...directory.files], [["002 - b.wav", "original"]]);
});

test("prépare un titre modifiable sans répéter la numérotation existante", () => {
  for (const prefix of ["012 - ", "1 - ", "02_", "03. ", "4) ", "05 "]) {
    assert.equal(initialTitle(`${prefix}Mon titre.wav`), "Mon titre");
  }
  assert.equal(initialTitle("1984.wav"), "1984");
  assert.equal(initialTitle("4.33.wav"), "4.33");
  assert.equal(initialTitle("001 - 99 Luftballons.wav"), "99 Luftballons");
  assert.equal(fileName({ sourceName: "012 - Ancien.WAV", title: " Nouveau titre " }), "Nouveau titre.WAV");
  assert.equal(fileName({ sourceName: "Ancien.wav", title: "99 Luftballons" }), "99 Luftballons.wav");
  assert.throws(() => fileName({ sourceName: "A.wav", title: "" }), /non vide/);
  assert.throws(() => fileName({ sourceName: "A.wav", title: "../A" }), /interdit/);
});

test("utilise le titre saisi pour les copies sans changer le contenu", async () => {
  const directory = fakeDirectory();
  const source = track("ancien.wav", "audio original");
  source.title = "Nouveau";
  await copyPlaylist(directory, [source], () => {});
  assert.deepEqual([...directory.files], [["001 - Nouveau.wav", "audio original"]]);
});
