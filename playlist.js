(function (root) {
  "use strict";

  function outputName(name, index, total) {
    const digits = Math.max(3, String(total).length);
    return `${String(index + 1).padStart(digits, "0")} - ${name}`;
  }

  function sourceName(track) {
    return track.file ? track.file.name : track.sourceName;
  }

  function extension(name) {
    const dot = name.lastIndexOf(".");
    return dot > 0 ? name.slice(dot) : "";
  }

  function initialTitle(name) {
    const suffix = extension(name);
    return stripPosition(name.slice(0, name.length - suffix.length));
  }

  function stripPosition(title) {
    return title.trim().replace(/^\d+(?:\s*[-_\u2013\u2014]\s*|[.)]\s+|\s+)/, "").trim();
  }

  function fileName(track) {
    const original = sourceName(track);
    if (track.title === undefined) return original;
    const title = track.title.trim();
    if (!title || /[<>:"/\\|?*\u0000-\u001f]/.test(title) || /[. ]$/.test(title)) {
      throw new Error("Indique un nom non vide, sans /, :, ? ni autre caractère interdit.");
    }
    return title + extension(original);
  }

  function move(items, from, to) {
    if (from < 0 || from >= items.length || to < 0 || to >= items.length || from === to) return;
    items.splice(to, 0, items.splice(from, 1)[0]);
  }

  async function copyPlaylist(directory, tracks, onProgress) {
    const entries = tracks.map((track, index) => ({
      track,
      name: outputName(fileName(track), index, tracks.length),
    }));

    for (const entry of entries) {
      try {
        await directory.getFileHandle(entry.name);
      } catch (error) {
        if (error.name === "NotFoundError") continue;
        throw error;
      }
      throw new Error(`Le fichier « ${entry.name} » existe déjà dans le dossier choisi. Aucun fichier n’a été copié.`);
    }

    let completed = 0;
    for (const entry of entries) {
      try {
        const file = entry.track.file || await entry.track.loadFile();
        const handle = await directory.getFileHandle(entry.name, { create: true });
        const writable = await handle.createWritable();
        await file.stream().pipeTo(writable);
        completed++;
        onProgress(completed, entries.length);
      } catch (error) {
        throw new Error(`Échec pour « ${entry.name} » après ${completed} copie(s). Vérifie le dossier de destination avant de réessayer. Détail : ${error.message}`, { cause: error });
      }
    }
    return completed;
  }

  const api = { outputName, sourceName, initialTitle, fileName, move, copyPlaylist };
  if (typeof module !== "undefined" && module.exports) module.exports = api;
  else root.Playlist = api;
})(globalThis);
