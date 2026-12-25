"use strict";

const fs = require("node:fs/promises");
const { constants } = require("node:fs");
const path = require("node:path");
const { randomUUID } = require("node:crypto");
const Playlist = require("./playlist.js");
const diskMoves = require("./exclusive-rename.js");
const activeFolders = new Set();

function sameFile(left, right) {
  return left.dev === right.dev && left.ino === right.ino;
}

async function statIfExists(file) {
  try {
    return await fs.lstat(file);
  } catch (error) {
    if (error.code === "ENOENT") return null;
    throw error;
  }
}

async function verifyEntry(directory, entry) {
  const current = await fs.lstat(path.join(directory, entry.name));
  if (!current.isFile() || !sameFile(current, entry.stat) || current.size !== entry.stat.size || current.mtimeMs !== entry.stat.mtimeMs) {
    throw new Error(`Le fichier « ${entry.name} » a changé. Recharge le dossier avant de continuer.`);
  }
  return current;
}

async function readWavFormat(file) {
  const handle = await fs.open(file, constants.O_RDONLY | constants.O_NOFOLLOW);
  try {
    const { size } = await handle.stat();
    const header = Buffer.alloc(12);
    const { bytesRead } = await handle.read(header, 0, 12, 0);
    if (bytesRead !== 12 || header.toString("ascii", 0, 4) !== "RIFF" || header.toString("ascii", 8, 12) !== "WAVE") {
      return { issue: "En-tête WAV non reconnu : compatibilité audio à vérifier." };
    }
    let offset = 12;
    while (offset + 8 <= size) {
      const chunk = Buffer.alloc(8);
      if ((await handle.read(chunk, 0, 8, offset)).bytesRead !== 8) break;
      const length = chunk.readUInt32LE(4);
      if (offset + 8 + length > size) return { issue: "En-tête WAV incomplet : compatibilité audio à vérifier." };
      if (chunk.toString("ascii", 0, 4) === "fmt ") {
        if (length < 16) return { issue: "Description audio WAV invalide." };
        const format = Buffer.alloc(Math.min(length, 40));
        if ((await handle.read(format, 0, format.length, offset + 8)).bytesRead !== format.length) break;
        let code = format.readUInt16LE(0);
        const extensible = code === 65534;
        if (code === 65534 && format.length >= 40) {
          const subtype = format.subarray(24, 40).toString("hex");
          if (subtype === "0100000000001000800000aa00389b71") code = 1;
          else if (subtype === "0300000000001000800000aa00389b71") code = 3;
        }
        const channels = format.readUInt16LE(2);
        const sampleRate = format.readUInt32LE(4);
        const bits = format.readUInt16LE(14);
        if (!channels || !sampleRate) return { issue: "Fréquence ou nombre de canaux WAV invalide." };
        return {
          encoding: (code === 1 ? "PCM" : code === 3 ? "flottant" : `codec ${code}`) + (extensible ? " extensible" : ""),
          channels,
          sampleRate,
          bits,
          standardPcm: !extensible && code === 1 && sampleRate === 44100 && bits === 16 && channels === 2,
        };
      }
      offset += 8 + length + (length % 2);
    }
    return { issue: "Description audio WAV introuvable : compatibilité à vérifier." };
  } finally {
    await handle.close();
  }
}

async function loadFolder(directory) {
  if (typeof directory !== "string" || !path.isAbsolute(directory)) {
    throw new Error("Indique le chemin absolu du dossier contenant les WAV.");
  }
  const resolved = await fs.realpath(directory);
  const files = (await fs.readdir(resolved, { withFileTypes: true }))
    .filter((entry) => entry.isFile() && !entry.name.startsWith("._") && /\.wav$/i.test(entry.name))
    .sort((left, right) => left.name.localeCompare(right.name, "fr", { numeric: true }));
  const entries = [];
  for (const file of files) {
    const stat = await fs.lstat(path.join(resolved, file.name));
    if (!stat.isFile()) throw new Error(`Le fichier « ${file.name} » a changé pendant le chargement.`);
    const format = await readWavFormat(path.join(resolved, file.name));
    entries.push({ id: randomUUID(), name: file.name, stat, format });
  }
  return { directory: resolved, entries };
}

async function renamePlaylist(folder, items) {
  if (!Array.isArray(items) || !items.length) throw new Error("La liste des fichiers à renommer est vide.");
  if (activeFolders.has(folder.directory)) throw new Error("Un renommage est déjà en cours dans ce dossier.");
  activeFolders.add(folder.directory);
  const staged = [];
  const installed = [];
  async function move(operation, target) {
    const current = await fs.lstat(operation.current);
    if (!current.isFile() || !sameFile(current, operation.stat) || current.size !== operation.stat.size || current.mtimeMs !== operation.stat.mtimeMs) {
      throw new Error(`Le fichier « ${path.basename(operation.current)} » a changé pendant le renommage.`);
    }
    await diskMoves.renameExclusive(operation.current, target);
    operation.current = target;
    // FAT/exFAT peuvent changer l’inode lors d’un déplacement : repartir du nouvel emplacement.
    operation.stat = await fs.lstat(target);
  }
  try {
    const ids = new Set();
    const targets = new Set();
    const operations = items.map((item, index) => {
      const entry = folder.entries.find((candidate) => candidate.id === item.id);
      if (!entry || ids.has(item.id) || typeof item.title !== "string") throw new Error("Liste de renommage invalide. Recharge le dossier.");
      ids.add(item.id);
      const name = Playlist.outputName(Playlist.fileName({ sourceName: entry.name, title: item.title }), index, items.length);
      const key = name.normalize("NFC").toLowerCase();
      if (targets.has(key) || Buffer.byteLength(name) > 255) throw new Error(`Nom de destination invalide ou en double : « ${name} ».`);
      targets.add(key);
      return { entry, name, source: path.join(folder.directory, entry.name), target: path.join(folder.directory, name) };
    });
    for (const operation of operations) {
      await verifyEntry(folder.directory, operation.entry);
      const existing = await statIfExists(operation.target);
      if (existing && (!existing.isFile() || !operations.some((candidate) =>
        sameFile(candidate.entry.stat, existing) &&
        candidate.entry.name.normalize("NFC").toLowerCase() === operation.name.normalize("NFC").toLowerCase()))) {
        throw new Error(`Le nom « ${operation.name} » existe déjà. Aucun fichier ne sera écrasé.`);
      }
    }
    const changed = operations.filter((operation) => operation.entry.name !== operation.name);
    // Deux passages libèrent tous les noms avant les permutations, sans écrasement.
    for (const operation of changed) {
      const temporary = path.join(folder.directory, `.djscan-${randomUUID()}.tmp`);
      const tracked = { ...operation, temporary, current: operation.source, stat: operation.entry.stat };
      staged.push(tracked);
      await move(tracked, temporary);
    }
    for (const operation of staged) {
      installed.push(operation);
      await move(operation, operation.target);
    }
    return changed.length;
  } catch (error) {
    const recoveryErrors = [];
    for (const operation of [...installed].reverse()) {
      if (operation.current === operation.temporary) continue;
      try {
        await move(operation, operation.temporary);
      } catch (failure) { recoveryErrors.push(failure.message); }
    }
    for (const operation of [...staged].reverse()) {
      if (operation.current === operation.source) continue;
      try {
        await move(operation, operation.source);
      } catch (failure) { recoveryErrors.push(failure.message); }
    }
    if (recoveryErrors.length) {
      const remaining = staged.filter((operation) => operation.current !== operation.source).map((operation) => path.basename(operation.current));
      throw new Error(`Renommage interrompu. Ne supprime pas les fichiers temporaires : ils contiennent les prises à récupérer. Vérifie ces fichiers : ${remaining.join(", ")}. ${error.message} — ${recoveryErrors.join(" ; ")}`, { cause: error });
    }
    throw new Error(`Renommage annulé, noms originaux conservés. ${error.message}`, { cause: error });
  } finally {
    activeFolders.delete(folder.directory);
  }
}

module.exports = { loadFolder, verifyEntry, renamePlaylist };
