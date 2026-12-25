(function (root) {
  "use strict";

  const SAMPLE_RATE = 48000;

  function encodePcm16(samples) {
    const bytes = new Uint8Array(samples.length * 2);
    const view = new DataView(bytes.buffer);
    for (let i = 0; i < samples.length; i++) {
      const sample = Math.max(-1, Math.min(1, samples[i]));
      view.setInt16(i * 2, sample < 0 ? Math.round(sample * 32768) : Math.round(sample * 32767), true);
    }
    return bytes;
  }

  function createWav(chunks, channels) {
    if (channels !== 1 && channels !== 2) throw new Error("Choisis un ou deux canaux.");
    const size = chunks.reduce((total, chunk) => total + chunk.byteLength, 0);
    if (!size) throw new Error("Aucun échantillon audio capturé.");
    if (size % (channels * 2)) throw new Error("Les données audio sont incomplètes.");
    if (size > 0xffffffff - 36) throw new Error("La prise dépasse la taille maximale du format WAV.");
    const header = new ArrayBuffer(44);
    const view = new DataView(header);
    function text(offset, value) {
      for (let i = 0; i < value.length; i++) view.setUint8(offset + i, value.charCodeAt(i));
    }
    text(0, "RIFF");
    view.setUint32(4, size + 36, true);
    text(8, "WAVE");
    text(12, "fmt ");
    view.setUint32(16, 16, true);
    view.setUint16(20, 1, true);
    view.setUint16(22, channels, true);
    view.setUint32(24, SAMPLE_RATE, true);
    view.setUint32(28, SAMPLE_RATE * channels * 2, true);
    view.setUint16(32, channels * 2, true);
    view.setUint16(34, 16, true);
    text(36, "data");
    view.setUint32(40, size, true);
    return new Blob([header, ...chunks], { type: "audio/wav" });
  }

  function filename(value) {
    const name = value.trim().replace(/\.wav$/i, "").trim();
    if (!name || /[<>:"/\\|?*\u0000-\u001f]/.test(name) || /[. ]$/.test(name)) {
      throw new Error("Indique un nom de fichier sans caractères spéciaux tels que /, : ou ?.");
    }
    return name + ".wav";
  }

  const api = { SAMPLE_RATE, encodePcm16, createWav, filename };
  if (typeof module !== "undefined" && module.exports) module.exports = api;
  else root.Wav = api;
})(globalThis);
