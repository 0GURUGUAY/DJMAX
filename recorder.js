"use strict";

(function () {
  const devicesButton = document.querySelector("#recorder-devices");
  const input = document.querySelector("#recorder-input");
  const channels = document.querySelector("#recorder-channels");
  const pair = document.querySelector("#recorder-pair");
  const name = document.querySelector("#recorder-name");
  const start = document.querySelector("#recorder-start");
  const stop = document.querySelector("#recorder-stop");
  const status = document.querySelector("#recorder-status");
  const meter = document.querySelector("#recorder-level");
  const duration = document.querySelector("#recorder-duration");
  const download = document.querySelector("#recorder-download");
  let state = "idle";
  let stream = null;
  let context = null;
  let processor = null;
  let chunks = [];
  let frames = 0;
  let channelCount = 2;
  let takeName = "";
  let downloadUrl = null;
  let stopTimer = null;
  let captureError = "";
  let saving = false;

  function showStatus(text, error = false) {
    status.textContent = text;
    status.classList.toggle("error", error);
  }

  function setState(value) {
    state = value;
    const idle = state === "idle";
    devicesButton.disabled = !idle;
    input.disabled = !idle || !input.value;
    channels.disabled = !idle;
    pair.disabled = !idle;
    name.disabled = !idle;
    start.disabled = !idle || !input.value;
    stop.disabled = state !== "recording";
  }

  function describeError(error) {
    if (error.name === "NotAllowedError") return "Accès audio refusé. Autorise le microphone pour ce site et pour le navigateur dans les réglages macOS.";
    if (error.name === "NotFoundError") return "Aucune entrée audio disponible. Vérifie la connexion de la carte.";
    if (error.name === "OverconstrainedError") return "Le navigateur ne peut pas ouvrir les canaux demandés. Pour les entrées 3–4, quatre canaux d’entrée doivent être exposés par la carte à macOS et au navigateur.";
    if (error.name === "NotReadableError") return "L’entrée audio ne peut pas être ouverte. Vérifie la carte et les autres applications audio.";
    return error.message;
  }

  async function releaseAudio() {
    clearTimeout(stopTimer);
    if (stream) stream.getTracks().forEach((track) => track.stop());
    stream = null;
    if (processor) {
      processor.port.onmessage = null;
      processor.disconnect();
    }
    processor = null;
    const oldContext = context;
    context = null;
    if (oldContext && oldContext.state !== "closed") await oldContext.close();
    meter.value = 0;
  }

  devicesButton.addEventListener("click", async () => {
    setState("preparing");
    let permissionStream = null;
    try {
      if (!navigator.mediaDevices?.getUserMedia || !window.AudioWorkletNode) {
        throw new Error("Ouvre cette page dans Chrome ou Edge depuis http://127.0.0.1:8765/ pour accéder à l’entrée audio.");
      }
      permissionStream = await navigator.mediaDevices.getUserMedia({ audio: true });
      const devices = (await navigator.mediaDevices.enumerateDevices()).filter((device) => device.kind === "audioinput");
      input.replaceChildren();
      devices.forEach((device, index) => {
        const option = document.createElement("option");
        option.value = device.deviceId;
        option.textContent = device.label || `Entrée ${index + 1}`;
        input.append(option);
      });
      if (!devices.length) throw new Error("Aucune entrée audio disponible.");
      showStatus("Choisis l’entrée audio à enregistrer.");
    } catch (error) {
      showStatus(describeError(error), true);
    } finally {
      if (permissionStream) permissionStream.getTracks().forEach((track) => track.stop());
      setState("idle");
    }
  });

  async function finish() {
    if (saving) return;
    saving = true;
    try {
      await releaseAudio();
      if (!frames) throw new Error(captureError || "Aucun échantillon capturé. Vérifie l’entrée et réessaie.");
      const blob = Wav.createWav(chunks, channelCount);
      downloadUrl = URL.createObjectURL(blob);
      download.href = downloadUrl;
      download.download = takeName;
      download.textContent = `Télécharger ${takeName}`;
      download.hidden = false;
      showStatus(captureError
        ? `${captureError} Prise partielle disponible (${(frames / Wav.SAMPLE_RATE).toFixed(1)} s).`
        : `Prise prête : ${takeName} — WAV PCM 16 bits, 48 000 Hz, ${channelCount} canal/canaux.`, Boolean(captureError));
    } catch (error) {
      showStatus(`Impossible de finaliser la prise : ${error.message}`, true);
    } finally {
      chunks = [];
      saving = false;
      setState("idle");
    }
  }

  function stopRecording(error = "") {
    if (state !== "recording") return;
    captureError = error;
    setState("stopping");
    showStatus("Finalisation du WAV…");
    processor.port.postMessage("stop");
    stopTimer = setTimeout(() => {
      captureError = captureError || "L’entrée audio ne répond plus ; les dernières données peuvent manquer.";
      finish();
    }, 2000);
  }

  start.addEventListener("click", async () => {
    setState("preparing");
    try {
      takeName = Wav.filename(name.value);
      channelCount = Number(channels.value);
      const firstChannel = Number(pair.value);
      const captureChannels = firstChannel === 2 ? 4 : channelCount;
      stream = await navigator.mediaDevices.getUserMedia({
        audio: {
          deviceId: { exact: input.value },
          channelCount: { exact: captureChannels },
          sampleRate: { ideal: Wav.SAMPLE_RATE },
          echoCancellation: false,
          noiseSuppression: false,
          autoGainControl: false,
        },
      });
      const audioTrack = stream.getAudioTracks()[0];
      if (firstChannel === 2 && !(audioTrack.getSettings().channelCount >= 4)) {
        throw new Error("Impossible de confirmer quatre canaux d’entrée. L’enregistrement 3–4 est refusé pour éviter de capturer la mauvaise paire. Un enregistreur natif peut être nécessaire pour accéder à ces canaux.");
      }
      context = new AudioContext({ sampleRate: Wav.SAMPLE_RATE });
      if (context.sampleRate !== Wav.SAMPLE_RATE) throw new Error("Le navigateur ne permet pas l’enregistrement à 48 000 Hz.");
      await context.resume();
      if (context.state !== "running") throw new Error("Le moteur audio n’a pas pu démarrer.");
      await context.audioWorklet.addModule("recorder-worklet.js");
      const source = context.createMediaStreamSource(stream);
      processor = new AudioWorkletNode(context, "pcm-capture", {
        channelCount: captureChannels,
        channelCountMode: "explicit",
        channelInterpretation: "discrete",
        numberOfInputs: 1,
        numberOfOutputs: 1,
        outputChannelCount: [channelCount],
        processorOptions: { channels: channelCount, firstChannel },
      });
      const silent = context.createGain();
      silent.gain.value = 0;
      source.connect(processor);
      processor.connect(silent).connect(context.destination);
      chunks = [];
      frames = 0;
      captureError = "";
      duration.textContent = "Durée capturée : 0,0 s";
      download.hidden = true;
      if (downloadUrl) URL.revokeObjectURL(downloadUrl);
      downloadUrl = null;
      processor.port.onmessage = (event) => {
        if (event.data.type === "input-error") {
          stopRecording("La capture ne fournit plus les canaux d’entrée sélectionnés.");
          return;
        }
        if (event.data.type === "stopped") {
          clearTimeout(stopTimer);
          finish();
          return;
        }
        if (event.data.type !== "samples" || (state !== "recording" && state !== "stopping")) return;
        const samples = event.data.samples;
        chunks.push(Wav.encodePcm16(samples));
        frames += samples.length / channelCount;
        let peak = 0;
        for (const sample of samples) peak = Math.max(peak, Math.abs(sample));
        meter.value = peak;
        duration.textContent = `Durée capturée : ${(frames / Wav.SAMPLE_RATE).toFixed(1)} s`;
      };
      processor.onprocessorerror = () => stopRecording("Erreur de capture audio.");
      stream.getAudioTracks().forEach((track) => {
        track.addEventListener("ended", () => stopRecording("L’entrée audio a été déconnectée."));
      });
      context.onstatechange = () => {
        if (context && state === "recording" && context.state !== "running") stopRecording("Le moteur audio a été interrompu.");
      };
      setState("recording");
      const selectedInputs = channelCount === 2 ? `${firstChannel + 1} et ${firstChannel + 2}` : `${firstChannel + 1}`;
      showStatus(`Enregistrement en cours — ${audioTrack.label} — entrée(s) ${selectedInputs}.`);
    } catch (error) {
      let cleanupError = "";
      try { await releaseAudio(); } catch (failure) { cleanupError = ` Fermeture audio impossible : ${failure.message}`; }
      showStatus(describeError(error) + cleanupError, true);
      setState("idle");
    }
  });

  stop.addEventListener("click", () => stopRecording());
  window.addEventListener("beforeunload", (event) => {
    if (state === "idle" && !downloadUrl) return;
    event.preventDefault();
    event.returnValue = "";
  });
  window.addEventListener("pagehide", () => {
    if (stream) stream.getTracks().forEach((track) => track.stop());
  });
})();
