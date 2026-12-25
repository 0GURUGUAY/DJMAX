"use strict";

const tracks = [];
const input = document.querySelector("#files");
const list = document.querySelector("#tracks");
const count = document.querySelector("#count");
const empty = document.querySelector("#empty");
const status = document.querySelector("#status");
const exportButton = document.querySelector("#export");
const clearButton = document.querySelector("#clear");
const audio = document.querySelector("#audio");
const nowPlaying = document.querySelector("#now-playing");
const folderForm = document.querySelector("#folder-form");
const folderPath = document.querySelector("#folder-path");
const folderOpen = document.querySelector("#folder-open");
const folderSelect = document.querySelector("#folder-select");
const folderCurrent = document.querySelector("#folder-current");
const renameButton = document.querySelector("#rename");
let currentTrack = null;
let currentUrl = null;
let draggedTrack = null;
let busy = false;
let folderSession = null;
let loadedDirectory = "";

function setStatus(message, isError = false) {
  status.textContent = message;
  status.classList.toggle("error", isError);
}

function render() {
  list.replaceChildren();
  count.textContent = `${tracks.length} morceau${tracks.length === 1 ? "" : "x"}`;
  empty.hidden = tracks.length > 0;
  updateActions();
  clearButton.disabled = busy || tracks.length === 0;
  input.disabled = busy;
  folderPath.disabled = busy;
  folderOpen.disabled = busy;
  folderSelect.disabled = busy;
  folderCurrent.textContent = loadedDirectory || "Aucun dossier sélectionné.";

  tracks.forEach((track, index) => {
    const item = document.createElement("li");
    item.className = "track";
    item.draggable = !busy;
    item.classList.toggle("playing", track === currentTrack);

    const position = document.createElement("span");
    position.className = "position";
    position.textContent = String(index + 1).padStart(3, "0");

    const title = document.createElement("div");
    title.className = "track-title";
    const original = document.createElement("strong");
    const sourceName = Playlist.sourceName(track);
    original.textContent = sourceName;
    const field = document.createElement("input");
    field.type = "text";
    field.value = track.title;
    field.className = "track-name";
    field.setAttribute("aria-label", `Nouveau nom pour ${sourceName} (sans extension)`);
    field.disabled = busy;
    field.draggable = false;
    const preview = document.createElement("span");
    function updatePreview() {
      try {
        preview.textContent = `Nom final : ${Playlist.outputName(Playlist.fileName(track), index, tracks.length)}`;
        field.setCustomValidity("");
      } catch (error) {
        preview.textContent = error.message;
        field.setCustomValidity(error.message);
      }
    }
    updatePreview();
    field.addEventListener("input", () => {
      track.title = field.value;
      updatePreview();
      updateActions();
    });
    field.addEventListener("dragstart", (event) => event.stopPropagation());
    title.append(original, field, preview);
    const format = document.createElement("span");
    format.className = "track-format";
    if (track.format?.issue) {
      format.textContent = track.format.issue;
      format.classList.add("format-warning");
    } else if (track.format) {
      const info = track.format;
      format.textContent = `${info.encoding} ${info.bits} bits · ${(info.sampleRate / 1000).toLocaleString("fr-FR")} kHz · ${info.channels} canal/canaux`;
      if (!info.standardPcm) {
        format.textContent += " — à vérifier sur tes platines";
        format.classList.add("format-warning");
      }
    } else {
      format.textContent = "Format non analysé : sélectionne le dossier pour consulter les caractéristiques audio.";
    }
    title.append(format);

    const actions = document.createElement("div");
    actions.className = "actions";
    const play = makeButton("▶", `Lire ${sourceName}`, () => playTrack(track));
    const up = makeButton("↑", `Monter ${sourceName}`, () => reorder(index, index - 1));
    const down = makeButton("↓", `Descendre ${sourceName}`, () => reorder(index, index + 1));
    const remove = makeButton("×", `Retirer ${sourceName}`, () => {
      if (currentTrack === track) stopPlayback();
      tracks.splice(tracks.indexOf(track), 1);
      render();
    });
    up.disabled = busy || index === 0;
    down.disabled = busy || index === tracks.length - 1;
    play.disabled = busy;
    remove.disabled = busy;
    actions.append(play, up, down, remove);
    item.append(position, title, actions);

    item.addEventListener("dragstart", (event) => {
      draggedTrack = track;
      event.dataTransfer.effectAllowed = "move";
      event.dataTransfer.setData("text/plain", "playlist-track");
    });
    item.addEventListener("dragover", (event) => {
      if (draggedTrack && !busy) event.preventDefault();
    });
    item.addEventListener("drop", (event) => {
      event.preventDefault();
      if (draggedTrack && !busy) reorder(tracks.indexOf(draggedTrack), tracks.indexOf(track));
      draggedTrack = null;
    });
    item.addEventListener("dragend", () => { draggedTrack = null; });
    list.append(item);
  });
}

function updateActions() {
  const invalid = tracks.some((track) => {
    try { Playlist.fileName(track); return false; } catch { return true; }
  });
  exportButton.disabled = busy || !tracks.length || invalid;
  renameButton.disabled = busy || !tracks.length || invalid || !folderSession || tracks.some((track) => !track.diskId);
}

async function postAction(url, data) {
  const response = await fetch(url, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(data),
  });
  if (!response.headers.get("Content-Type")?.includes("application/json")) {
    throw new Error("Le serveur local doit être redémarré : Ctrl+C puis node server.js.");
  }
  const result = await response.json();
  if (!response.ok) throw new Error(result.error || `Erreur serveur (HTTP ${response.status}).`);
  return result;
}

function showFolder(folder) {
  stopPlayback();
  folderSession = folder.session;
  loadedDirectory = folder.directory;
  folderPath.value = folder.directory;
  tracks.splice(0, tracks.length, ...folder.files.map((entry) => ({
    sourceName: entry.name,
    title: entry.title,
    diskId: entry.id,
    format: entry.format,
    async loadFile() {
      const url = `/api/audio?${new URLSearchParams({ session: folder.session, id: entry.id })}`;
      const response = await fetch(url);
      if (!response.ok) {
        const error = await response.json();
        throw new Error(error.error || `Lecture impossible (HTTP ${response.status}).`);
      }
      return new File([await response.blob()], entry.name, { type: "audio/wav" });
    },
  })));
}

async function openFolder(select) {
  if (location.protocol !== "http:") {
    setStatus("Pour renommer sur disque, lance node server.js et ouvre http://127.0.0.1:8765/.", true);
    return;
  }
  busy = true;
  render();
  setStatus(select ? "Choisis le dossier dans la fenêtre macOS… Le premier lancement du sélecteur peut prendre quelques secondes." : "Chargement du dossier…");
  try {
    const folder = await postAction(select ? "/api/select-folder" : "/api/folder", select ? {} : { directory: folderPath.value.trim() });
    if (folder.cancelled) {
      setStatus("Sélection du dossier annulée. La liste actuelle est conservée.");
      return;
    }
    showFolder(folder);
    setStatus(`${tracks.length} WAV chargé(s). Modifie les noms et l’ordre, puis applique le renommage sur disque.`);
  } catch (error) {
    setStatus(`Ouverture impossible : ${error.message}`, true);
  } finally {
    busy = false;
    render();
  }
}

folderSelect.addEventListener("click", () => openFolder(true));
folderForm.addEventListener("submit", (event) => {
  event.preventDefault();
  openFolder(false);
});

renameButton.addEventListener("click", async () => {
  if (!window.confirm(`Renommer ${tracks.length} fichier(s) ORIGINAL(AUX) dans ce dossier ?\n\n${loadedDirectory}\n\nLes noms finaux affichés seront appliqués sur disque. Le contenu audio ne sera pas modifié.`)) return;
  busy = true;
  stopPlayback();
  render();
  setStatus("Renommage en cours… Sur carte SD/FAT/exFAT, les WAV sont copiés et vérifiés avant de retirer les anciens noms. Ne retire pas le support.");
  try {
    const folder = await postAction("/api/rename", {
      session: folderSession,
      items: tracks.map((track) => ({ id: track.diskId, title: track.title })),
    });
    showFolder(folder);
    setStatus(`${folder.renamed} fichier(s) renommé(s) sur disque.`);
  } catch (error) {
    setStatus(`${error.message} Vérifie le dossier et recharge-le avant de réessayer.`, true);
  } finally {
    busy = false;
    render();
  }
});

function makeButton(text, label, action) {
  const button = document.createElement("button");
  button.type = "button";
  button.textContent = text;
  button.setAttribute("aria-label", label);
  button.title = label;
  button.addEventListener("click", action);
  return button;
}

function reorder(from, to) {
  Playlist.move(tracks, from, to);
  render();
}

function stopPlayback() {
  audio.pause();
  audio.removeAttribute("src");
  audio.load();
  if (currentUrl) URL.revokeObjectURL(currentUrl);
  currentUrl = null;
  currentTrack = null;
  nowPlaying.textContent = "Sélectionne un morceau dans la liste.";
}

async function playTrack(track) {
  stopPlayback();
  currentTrack = track;
  nowPlaying.textContent = Playlist.sourceName(track);
  render();
  try {
    const file = track.file || await track.loadFile();
    if (currentTrack !== track) return;
    currentUrl = URL.createObjectURL(file);
    audio.src = currentUrl;
    await audio.play();
  } catch (error) {
    if (currentTrack === track) setStatus(`Lecture impossible : ${error.message}`, true);
  }
}

input.addEventListener("change", () => {
  tracks.push(...Array.from(input.files, (file) => ({ file, title: Playlist.initialTitle(file.name) })));
  input.value = "";
  setStatus("");
  render();
});

audio.addEventListener("ended", () => {
  const next = tracks[tracks.indexOf(currentTrack) + 1];
  if (currentTrack && next) playTrack(next);
});
audio.addEventListener("error", () => {
  if (audio.getAttribute("src")) setStatus("Ce fichier ne peut pas être lu par le navigateur. Il peut néanmoins être copié.", true);
});

clearButton.addEventListener("click", () => {
  stopPlayback();
  tracks.length = 0;
  folderSession = null;
  loadedDirectory = "";
  setStatus("");
  render();
});

exportButton.addEventListener("click", async () => {
  if (!window.showDirectoryPicker) {
    setStatus("La copie par lot nécessite Chrome ou Edge sur ordinateur. Ouvre cette page dans l’un de ces navigateurs.", true);
    return;
  }
  try {
    const directory = await window.showDirectoryPicker({ mode: "readwrite" });
    busy = true;
    render();
    setStatus("Vérification des fichiers existants…");
    const copied = await Playlist.copyPlaylist(directory, tracks, (done, total) => {
      setStatus(`Copie en cours : ${done} / ${total}`);
    });
    setStatus(`${copied} fichier${copied === 1 ? "" : "s"} copié${copied === 1 ? "" : "s"} avec succès.`);
  } catch (error) {
    if (error.name === "AbortError") setStatus("Sélection du dossier annulée.");
    else setStatus(error.message || `Erreur : ${error.name}`, true);
  } finally {
    busy = false;
    render();
  }
});

render();
