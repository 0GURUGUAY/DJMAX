"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const vm = require("node:vm");
const { encodePcm16, createWav, filename } = require("./wav.js");

function createCapture(options) {
  let Processor;
  const messages = [];
  vm.runInNewContext(fs.readFileSync(require.resolve("./recorder-worklet.js"), "utf8"), {
    AudioWorkletProcessor: class {
      constructor() { this.port = { postMessage: (message) => messages.push(message) }; }
    },
    registerProcessor: (name, value) => { Processor = value; },
    Float32Array,
  });
  const capture = new Processor({ processorOptions: options });
  return { capture, messages };
}

test("capture une seconde stéréo, vide le dernier bloc et écrit un vrai WAV à 48 kHz", async () => {
  const { capture, messages } = createCapture({ channels: 2 });
  const left = new Float32Array(128).fill(0.5);
  const right = new Float32Array(128).fill(-0.5);
  for (let i = 0; i < 375; i++) capture.process([[left, right]]);
  capture.port.onmessage({ data: "stop" });
  assert.equal(messages.at(-1).type, "stopped");
  assert.equal(capture.process([[left, right]]), false);
  const wav = createWav(messages.filter((message) => message.type === "samples").map((message) => encodePcm16(message.samples)), 2);
  const bytes = await wav.arrayBuffer();
  const view = new DataView(bytes);
  assert.equal(new TextDecoder().decode(bytes.slice(0, 4)), "RIFF");
  assert.equal(new TextDecoder().decode(bytes.slice(8, 12)), "WAVE");
  assert.equal(view.getUint16(20, true), 1);
  assert.equal(view.getUint16(22, true), 2);
  assert.equal(view.getUint32(24, true), 48000);
  assert.equal(view.getUint32(28, true), 192000);
  assert.equal(view.getUint16(34, true), 16);
  assert.equal(view.getUint32(40, true), 192000);
  assert.equal(bytes.byteLength, 192044);
  assert.equal(view.getUint32(4, true), bytes.byteLength - 8);
  assert.equal(view.getInt16(44, true), 16384);
  assert.equal(view.getInt16(46, true), -16384);
  assert.equal(view.getInt16(bytes.byteLength - 2, true), -16384);
});

test("enregistre exclusivement les entrées 3 et 4 dans le WAV stéréo", async () => {
  const { capture, messages } = createCapture({ channels: 2, firstChannel: 2 });
  const input = [0.9, 0.8, 0.25, -0.5].map((value) => new Float32Array(128).fill(value));
  capture.process([input]);
  capture.port.onmessage({ data: "stop" });
  const wav = createWav(messages.filter((message) => message.type === "samples").map((message) => encodePcm16(message.samples)), 2);
  const view = new DataView(await wav.arrayBuffer());
  for (let frame = 0; frame < 128; frame++) {
    assert.equal(view.getInt16(44 + frame * 4, true), 8192);
    assert.equal(view.getInt16(46 + frame * 4, true), -16384);
  }
});

test("refuse un flux à deux canaux quand la paire 3–4 est sélectionnée", () => {
  const { capture, messages } = createCapture({ channels: 2, firstChannel: 2 });
  assert.equal(capture.process([[new Float32Array(128), new Float32Array(128)]]), false);
  assert.equal(messages.length, 1);
  assert.equal(messages[0].type, "input-error");
});

test("en mono, conserve seulement l’entrée 3 de la paire 3–4", () => {
  const { capture, messages } = createCapture({ channels: 1, firstChannel: 2 });
  capture.process([[0.9, 0.8, 0.25, -0.5].map((value) => new Float32Array(128).fill(value))]);
  capture.port.onmessage({ data: "stop" });
  assert.equal(messages[0].samples.length, 128);
  assert.equal(messages[0].samples.every((sample) => sample === 0.25), true);
});

test("écrête les dépassements PCM et encode une prise mono", async () => {
  const wav = createWav([encodePcm16(new Float32Array([-2, 0, 2]))], 1);
  const view = new DataView(await wav.arrayBuffer());
  assert.equal(view.getUint16(22, true), 1);
  assert.equal(view.getUint32(28, true), 96000);
  assert.deepEqual([44, 46, 48].map((offset) => view.getInt16(offset, true)), [-32768, 0, 32767]);
  assert.throws(() => createWav([], 2), /Aucun échantillon/);
  assert.throws(() => createWav([new Uint8Array(2)], 2), /incomplètes/);
});

test("conserve un nom WAV personnalisé sans accepter un chemin de fichier", () => {
  assert.equal(filename("  Ma prise.WAV  "), "Ma prise.wav");
  assert.equal(filename("prise-001"), "prise-001.wav");
  for (const invalid of ["", ".wav", "../prise", "prise/test", "prise:test", "prise?"]) {
    assert.throws(() => filename(invalid), /nom de fichier/);
  }
});
