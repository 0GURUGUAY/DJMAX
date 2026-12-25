"use strict";

const fs = require("node:fs/promises");
const { constants } = require("node:fs");
const { createHash } = require("node:crypto");

function sameFile(left, right) {
  return left.dev === right.dev && left.ino === right.ino;
}

async function verifySource(file, original) {
  const stat = await fs.lstat(file);
  if (!stat.isFile() || !sameFile(stat, original) || stat.size !== original.size || stat.mtimeMs !== original.mtimeMs) {
    throw new Error("Le fichier source a changé pendant le déplacement.");
  }
}

async function removeCreatedTarget(target, created) {
  let stat;
  try { stat = await fs.lstat(target); } catch (error) {
    if (error.code === "ENOENT") return;
    throw error;
  }
  if (!sameFile(stat, created)) throw new Error("La destination a changé : elle n’a pas été supprimée.");
  await fs.unlink(target);
}

async function copyVerified(source, target, original) {
  const input = await fs.open(source, constants.O_RDONLY | constants.O_NOFOLLOW);
  let output;
  try {
    output = await fs.open(target, "wx+", original.mode & 0o777);
    const buffer = Buffer.alloc(1024 * 1024);
    const sourceHash = createHash("sha256");
    let position = 0;
    while (true) {
      const { bytesRead } = await input.read(buffer, 0, buffer.length, position);
      if (!bytesRead) break;
      sourceHash.update(buffer.subarray(0, bytesRead));
      let written = 0;
      while (written < bytesRead) {
        const { bytesWritten } = await output.write(buffer, written, bytesRead - written, position + written);
        if (!bytesWritten) throw new Error("Écriture interrompue pendant la copie.");
        written += bytesWritten;
      }
      position += bytesRead;
    }
    if (position !== original.size) throw new Error("La taille du fichier source a changé pendant la copie.");
    await output.sync();
    const targetHash = createHash("sha256");
    let checked = 0;
    while (true) {
      const { bytesRead } = await output.read(buffer, 0, buffer.length, checked);
      if (!bytesRead) break;
      targetHash.update(buffer.subarray(0, bytesRead));
      checked += bytesRead;
    }
    if (checked !== position || sourceHash.digest("hex") !== targetHash.digest("hex")) {
      throw new Error("La vérification SHA-256 de la copie a échoué. La source est conservée.");
    }
    await verifySource(source, original);
    await output.utimes(original.atime, original.mtime);
    await output.sync();
    return await output.stat();
  } catch (error) {
    if (output) {
      try {
        // Sur exFAT, l’inode provisoire peut changer à la synchronisation.
        await removeCreatedTarget(target, await output.stat());
      } catch (cleanupError) {
        throw new Error(`Copie interrompue ; vérifie « ${target} » avant de continuer. ${error.message} — ${cleanupError.message}`, { cause: error });
      }
    }
    throw error;
  } finally {
    try {
      await Promise.all([input.close(), ...(output ? [output.close()] : [])]);
    } catch (error) {
      throw new Error(`Fermeture de la copie impossible. La source est conservée ; vérifie « ${target} ». ${error.message}`, { cause: error });
    }
  }
}

async function renameExclusive(source, target) {
  const original = await fs.lstat(source);
  if (!original.isFile()) throw new Error("La source du déplacement n’est pas un fichier ordinaire.");
  let created = null;
  try {
    try {
      await fs.link(source, target);
      created = original;
    } catch (error) {
      if (!["ENOTSUP", "EOPNOTSUPP", "ENOSYS"].includes(error.code)) throw error;
      // FAT/exFAT : copie exclusive et contrôlée avant de supprimer la source.
      created = await copyVerified(source, target, original);
    }
    await verifySource(source, original);
    const destination = await fs.lstat(target);
    if (!created || !sameFile(destination, created) || destination.size !== original.size) {
      throw new Error("La destination a changé pendant le déplacement. La source est conservée.");
    }
    await fs.unlink(source);
  } catch (error) {
    if (created) {
      try { await removeCreatedTarget(target, created); } catch (cleanupError) {
        throw new Error(`Déplacement interrompu ; vérifie la destination « ${target} » avant de continuer. ${error.message} — ${cleanupError.message}`, { cause: error });
      }
    }
    if (error.code === "ENOSPC") {
      throw new Error("Espace libre insuffisant sur le support. La méthode FAT/exFAT nécessite temporairement la place d’un WAV supplémentaire.", { cause: error });
    }
    throw error;
  }
}

module.exports = { renameExclusive };
