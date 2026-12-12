// Send 20 ms mono frames. Average device-rate samples before downsampling.
class VoicePCM extends AudioWorkletProcessor {
  constructor(options) {
    super();
    this.rate = options.processorOptions.rate;
    this.frame = new DataView(new ArrayBuffer(this.rate / 50 * 2));
    this.offset = this.phase = this.total = this.count = 0;
  }
  process(inputs) {
    const samples = inputs[0]?.[0];
    if (!samples) return true;
    for (const s of samples) {
      this.total += s;
      this.count++;
      this.phase += this.rate;
      if (this.phase < sampleRate) continue;
      this.phase -= sampleRate;
      this.frame.setInt16(this.offset, Math.max(-32768, Math.min(32767, this.total / this.count * 32768)), true);
      this.offset += 2;
      this.total = this.count = 0;
      if (this.offset === this.frame.byteLength) {
        this.port.postMessage(this.frame.buffer);
        this.offset = 0;
      }
    }
    return true;
  }
}
registerProcessor('voice-pcm', VoicePCM);
