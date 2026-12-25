"use strict";

const http = require("node:http");
const fs = require("node:fs");
const path = require("node:path");
const { randomUUID } = require("node:crypto");
const { execFile } = require("node:child_process");
const { promisify } = require("node:util");
const { loadFolder, verifyEntry, renamePlaylist } = require("./disk-playlist.js");
const Playlist = require("./playlist.js");
const runFile = promisify(execFile);
let pickerOpen = false;

async function pickFolder() {
  if (process.platform !== "darwin") throw new Error("Le sélecteur natif nécessite macOS. Utilise la saisie du chemin.");
  if (pickerOpen) throw new Error("Une fenêtre de sélection de dossier est déjà ouverte.");
  pickerOpen = true;
  try {
    const { stdout } = await runFile("/usr/bin/swift", [path.join(__dirname, "folder-picker.swift")], { timeout: 120000, maxBuffer: 16384 });
    const selection = JSON.parse(stdout);
    if (selection.cancelled === true) return null;
    if (typeof selection.directory !== "string") throw new Error("Le sélecteur n’a pas renvoyé de dossier.");
    return selection.directory;
  } finally {
    pickerOpen = false;
  }
}

const files = new Map([
  ["/", ["index.html", "text/html; charset=utf-8"]],
  ["/index.html", ["index.html", "text/html; charset=utf-8"]],
  ["/djmax.html", ["djmax.html", "text/html; charset=utf-8"]],
  ["/style.css", ["style.css", "text/css; charset=utf-8"]],
  ["/playlist.js", ["playlist.js", "text/javascript; charset=utf-8"]],
  ["/app.js", ["app.js", "text/javascript; charset=utf-8"]],
  ["/recorder.html", ["recorder.html", "text/html; charset=utf-8"]],
  ["/recorder.js", ["recorder.js", "text/javascript; charset=utf-8"]],
  ["/recorder-worklet.js", ["recorder-worklet.js", "text/javascript; charset=utf-8"]],
  ["/wav.js", ["wav.js", "text/javascript; charset=utf-8"]],
]);

function createServer({ chooseFolder = pickFolder } = {}) {
  const sessions = new Map();
  const server = http.createServer(async (request, response) => {
    const origin = `http://127.0.0.1:${server.address().port}`;
    if (request.headers.host !== new URL(origin).host) {
      response.writeHead(400).end("Adresse locale invalide.");
      return;
    }
    const url = new URL(request.url, origin);
    if (url.pathname.startsWith("/api/")) {
      if (request.headers["sec-fetch-site"] === "cross-site" || (request.method !== "GET" && request.headers.origin !== origin)) {
        response.writeHead(403).end("Origine non autorisée.");
        return;
      }
      function json(code, data) {
        response.writeHead(code, { "Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store", "Referrer-Policy": "no-referrer" });
        response.end(JSON.stringify(data));
      }
      function describeFolder(id, folder) {
        return { session: id, directory: folder.directory, files: folder.entries.map((entry) => ({ id: entry.id, name: entry.name, title: Playlist.initialTitle(entry.name), format: entry.format })) };
      }
      try {
        if (request.method === "GET" && url.pathname === "/api/audio") {
          const folder = sessions.get(url.searchParams.get("session"));
          const entry = folder?.entries.find((file) => file.id === url.searchParams.get("id"));
          if (!entry) throw new Error("Fichier inconnu. Recharge le dossier.");
          await verifyEntry(folder.directory, entry);
          const handle = await fs.promises.open(path.join(folder.directory, entry.name), fs.constants.O_RDONLY | fs.constants.O_NOFOLLOW);
          const stat = await handle.stat();
          if (stat.dev !== entry.stat.dev || stat.ino !== entry.stat.ino || stat.size !== entry.stat.size || stat.mtimeMs !== entry.stat.mtimeMs) {
            await handle.close();
            throw new Error("Le fichier a changé. Recharge le dossier.");
          }
          response.writeHead(200, { "Content-Type": "audio/wav", "Content-Length": stat.size, "Cache-Control": "no-store", "Referrer-Policy": "no-referrer" });
          const audio = handle.createReadStream();
          response.on("close", () => audio.destroy());
          audio.on("error", (error) => { console.error("Lecture audio impossible :", error.message); response.destroy(error); });
          audio.pipe(response);
          return;
        }
        if (request.method !== "POST" || !["/api/folder", "/api/select-folder", "/api/rename"].includes(url.pathname)) {
          json(404, { error: "Action inconnue." });
          return;
        }
        let body = "";
        request.setEncoding("utf8");
        for await (const chunk of request) {
          body += chunk;
          if (Buffer.byteLength(body) > 1024 * 1024) throw new Error("La demande est trop volumineuse.");
        }
        const data = JSON.parse(body);
        if (url.pathname === "/api/folder" || url.pathname === "/api/select-folder") {
          const directory = url.pathname === "/api/select-folder" ? await chooseFolder() : data.directory;
          if (directory === null) {
            json(200, { cancelled: true });
            return;
          }
          const folder = await loadFolder(directory);
          const id = randomUUID();
          sessions.set(id, folder);
          json(200, describeFolder(id, folder));
        } else {
          const folder = sessions.get(data.session);
          if (!folder) throw new Error("Le dossier n’est plus ouvert. Recharge-le.");
          const renamed = await renamePlaylist(folder, data.items);
          const updated = await loadFolder(folder.directory);
          sessions.set(data.session, updated);
          const selectedNames = new Set(data.items.map((item, index) => {
            const entry = folder.entries.find((candidate) => candidate.id === item.id);
            return Playlist.outputName(Playlist.fileName({ sourceName: entry.name, title: item.title }), index, data.items.length);
          }));
          const visible = { ...updated, entries: updated.entries.filter((entry) => selectedNames.has(entry.name)) };
          json(200, { ...describeFolder(data.session, visible), renamed });
        }
      } catch (error) {
        console.error("Action sur les WAV impossible :", error.message);
        if (!response.headersSent) json(400, { error: error.message });
        else response.destroy(error);
      }
      return;
    }
    const file = files.get(url.pathname);
    if (request.method !== "GET" || !file) {
      response.writeHead(404).end("Introuvable.");
      return;
    }
    fs.readFile(path.join(__dirname, file[0]), (error, data) => {
      if (error) {
        console.error(`Impossible de lire ${file[0]} :`, error.message);
        response.writeHead(500).end("Erreur de lecture du fichier.");
        return;
      }
      response.writeHead(200, {
        "Content-Type": file[1],
        "Cache-Control": "no-store",
        "X-Content-Type-Options": "nosniff",
        "Referrer-Policy": "no-referrer",
      });
      response.end(data);
    });
  });
  return server;
}

if (require.main === module) createServer().listen(8765, "127.0.0.1", () => {
  console.log("Prototype disponible sur http://127.0.0.1:8765/ — Ctrl+C pour arrêter.");
});

module.exports = { createServer };
