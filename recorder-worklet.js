"use strict";

class PcmCapture extends AudioWorkletProcessor {
  constructor(options) {
    super();
    this.channels = options.processorOptions.channels;
    this.firstChannel = options.processorOptions.firstChannel ?? 0;
    this.buffer = new Float32Array(4096 * this.channels);
    this.used = 0;
    this.stopped = false;
    this.port.onmessage = (event) => {
      if (event.data === "stop") {
        this.flush();
        this.stopped = true;
        this.port.postMessage({ type: "stopped" });
      }
    };
  }

  flush() {
    if (!this.used) return;
    const samples = this.buffer.slice(0, this.used);
    this.port.postMessage({ type: "samples", samples }, [samples.buffer]);
    this.used = 0;
  }

  process(inputs) {
    if (this.stopped) return false;
    const input = inputs[0];
    if (!input || !input.length) return true;
    if (input.length < this.firstChannel + this.channels) {
      this.flush();
      this.port.postMessage({ type: "input-error" });
      this.stopped = true;
      return false;
    }
    for (let frame = 0; frame < input[0].length; frame++) {
      for (let channel = 0; channel < this.channels; channel++) {
        this.buffer[this.used++] = input[this.firstChannel + channel][frame];
      }
      if (this.used === this.buffer.length) this.flush();
    }
    return true;
  }
}

registerProcessor("pcm-capture", PcmCapture);
