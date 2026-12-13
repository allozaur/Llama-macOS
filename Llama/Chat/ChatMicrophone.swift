import AVFoundation
import CoreAudio
import WebKit
import os

/// Records the microphone in the app and streams it into the page's `getUserMedia`: WebKit's
/// capture uses voice processing, which ducks other apps' sound and ramps the level up.
@MainActor
final class ChatMicrophone: NSObject {
  static let messageHandlerName = "llamaMicrophone"

  private static let logger = Logger(subsystem: Logging.subsystem, category: "ChatMicrophone")
  /// About 20 ms at 48 kHz.
  private static let chunkFrames: AVAudioFrameCount = 1024

  private weak var webView: WKWebView?
  private var engine: AVAudioEngine?
  private var configurationObserver: NSObjectProtocol?
  /// Drops chunks still in flight from a stopped engine.
  private var generation = 0

  init(webView: WKWebView) {
    self.webView = webView
  }

  func stop() {
    generation += 1
    if let configurationObserver {
      NotificationCenter.default.removeObserver(configurationObserver)
      self.configurationObserver = nil
    }
    engine?.inputNode.removeTap(onBus: 0)
    engine?.stop()
    engine = nil
  }

  /// Stops recording with the page still open, and ends its tracks so it doesn't record silence.
  func end() {
    guard engine != nil else { return }
    stop()
    webView?.evaluateJavaScript("window.__llamaMicrophone?.end()", completionHandler: nil)
  }

  // MARK: - Requests from the page

  private func start(deviceId: String?) async throws -> [String: Any] {
    stop()
    try await Self.requestAccess()

    let engine = AVAudioEngine()
    let input = engine.inputNode
    if let deviceId, let device = Self.audioDeviceID(forUID: deviceId), let unit = input.audioUnit {
      var device = device
      let status = AudioUnitSetProperty(
        unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
        &device, UInt32(MemoryLayout<AudioDeviceID>.size))
      if status != noErr {
        Self.logger.error("Couldn't pick microphone \(deviceId, privacy: .public): \(status)")
      }
    }

    let format = input.outputFormat(forBus: 0)
    guard format.sampleRate > 0, format.channelCount > 0 else {
      throw MicrophoneError("NotFoundError", "No microphone is available.")
    }

    generation += 1
    let generation = generation
    input.installTap(
      onBus: 0, bufferSize: Self.chunkFrames, format: format,
      block: Self.tap { [weak self] chunk in self?.send(chunk, generation: generation) })

    do {
      engine.prepare()
      try engine.start()
    } catch {
      input.removeTap(onBus: 0)
      throw MicrophoneError("NotReadableError", "The microphone couldn't start: \(error.localizedDescription)")
    }
    self.engine = engine
    // The engine stops when the input device changes or goes away.
    configurationObserver = NotificationCenter.default.addObserver(
      forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.end() }
    }

    return ["sampleRate": format.sampleRate, "label": Self.label(of: deviceId)]
  }

  /// Runs on Core Audio's thread.
  nonisolated private static func tap(
    _ deliver: @escaping @MainActor (String) -> Void
  ) -> AVAudioNodeTapBlock {
    { buffer, _ in
      guard let samples = buffer.floatChannelData?[0] else { return }
      let chunk = Data(bytes: samples, count: Int(buffer.frameLength) * MemoryLayout<Float>.size)
        .base64EncodedString()
      DispatchQueue.main.async { deliver(chunk) }
    }
  }

  private func send(_ chunk: String, generation: Int) {
    guard generation == self.generation, let webView else { return }
    webView.evaluateJavaScript("window.__llamaMicrophone?.push('\(chunk)')", completionHandler: nil)
  }

  private static func devices() -> [[String: String]] {
    let discovered = AVCaptureDevice.DiscoverySession(
      deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified
    ).devices
    let defaultID = AVCaptureDevice.default(for: .audio)?.uniqueID
    let ordered = discovered.filter { $0.uniqueID == defaultID } + discovered.filter { $0.uniqueID != defaultID }
    return ordered.map { ["deviceId": $0.uniqueID, "label": $0.localizedName] }
  }

  private static func label(of deviceId: String?) -> String {
    let device = deviceId.flatMap(AVCaptureDevice.init(uniqueID:)) ?? AVCaptureDevice.default(for: .audio)
    return device?.localizedName ?? "Microphone"
  }

  private static var permissionState: String {
    switch AVCaptureDevice.authorizationStatus(for: .audio) {
    case .authorized: "granted"
    case .denied, .restricted: "denied"
    default: "prompt"
    }
  }

  private static func requestAccess() async throws {
    switch AVCaptureDevice.authorizationStatus(for: .audio) {
    case .authorized:
      return
    case .notDetermined:
      if await AVCaptureDevice.requestAccess(for: .audio) { return }
    default:
      break
    }
    throw MicrophoneError(
      "NotAllowedError",
      "Llama isn't allowed to use the microphone. Allow it in System Settings > Privacy & Security > Microphone.")
  }

  private static func audioDeviceID(forUID uid: String) -> AudioDeviceID? {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain)
    var uid = uid as CFString
    var device = AudioDeviceID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    let status = withUnsafeMutablePointer(to: &uid) { uidPointer in
      AudioObjectGetPropertyData(
        AudioObjectID(kAudioObjectSystemObject), &address,
        UInt32(MemoryLayout<CFString>.size), uidPointer, &size, &device)
    }
    return status == noErr && device != kAudioObjectUnknown ? device : nil
  }

  private struct MicrophoneError: Error {
    let name: String
    let message: String
    init(_ name: String, _ message: String) {
      self.name = name
      self.message = message
    }
  }
}

extension ChatMicrophone: WKScriptMessageHandlerWithReply {
  func userContentController(
    _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
  ) async -> (Any?, String?) {
    guard message.frameInfo.isMainFrame, message.webView === webView,
      let body = message.body as? [String: Any], let type = body["type"] as? String
    else { return (nil, nil) }
    switch type {
    case "start":
      do {
        return (try await start(deviceId: body["deviceId"] as? String), nil)
      } catch let error as MicrophoneError {
        return (nil, "\(error.name): \(error.message)")
      } catch {
        return (nil, "NotReadableError: \(error.localizedDescription)")
      }
    case "stop":
      stop()
      return (true, nil)
    case "devices":
      return (Self.devices(), nil)
    case "permission":
      return (Self.permissionState, nil)
    default:
      return (nil, nil)
    }
  }
}

extension ChatMicrophone {
  /// Video still goes to WebKit. Recording stops a moment after the last track, so a stream
  /// opened ahead doesn't restart it.
  static let script = """
    (() => {
      const handler = window.webkit?.messageHandlers?.\(messageHandlerName);
      const devices = navigator.mediaDevices;
      if (!handler || !devices) return;
      const ask = (message) => handler.postMessage(message).catch((error) => {
        const text = String(error?.message ?? error);
        const at = text.indexOf(': ');
        throw at > 0 ? new DOMException(text.slice(at + 2), text.slice(0, at)) : new DOMException(text, 'NotReadableError');
      });

      const PROCESSOR = `
        registerProcessor('llama-microphone', class extends AudioWorkletProcessor {
          constructor() {
            super();
            this.chunks = [];
            this.offset = 0;
            this.port.onmessage = (event) => {
              this.chunks.push(event.data);
              if (this.chunks.length > 16) { this.chunks.splice(0, this.chunks.length - 2); this.offset = 0; }
            };
          }
          process(inputs, outputs) {
            const out = outputs[0][0];
            let filled = 0;
            while (filled < out.length && this.chunks.length) {
              const chunk = this.chunks[0];
              const count = Math.min(out.length - filled, chunk.length - this.offset);
              out.set(chunk.subarray(this.offset, this.offset + count), filled);
              filled += count;
              this.offset += count;
              if (this.offset >= chunk.length) { this.chunks.shift(); this.offset = 0; }
            }
            return true;
          }
        });`;
      const processorURL = URL.createObjectURL(new Blob([PROCESSOR], { type: 'text/javascript' }));

      let session = null;
      let stopTimer;

      const stopSession = () => {
        const current = session;
        session = null;
        if (!current) return;
        current.ready.then(({ context }) => context.close()).catch(() => {});
        ask({ type: 'stop' }).catch(() => {});
      };

      const openSession = (deviceId) => {
        const ready = (async () => {
          const info = await ask({ type: 'start', deviceId: deviceId ?? null });
          const context = new AudioContext({ sampleRate: info.sampleRate });
          await context.audioWorklet.addModule(processorURL);
          const node = new AudioWorkletNode(context, 'llama-microphone', { numberOfInputs: 0, outputChannelCount: [1] });
          context.resume().catch(() => {});
          return { context, node, info };
        })();
        ready.catch(() => { if (session?.ready === ready) session = null; });
        return { deviceId, ready, tracks: new Set() };
      };

      const requestedDevice = (audio) => {
        const id = typeof audio === 'object' ? audio.deviceId : undefined;
        const value = typeof id === 'object' && id !== null ? (id.exact ?? id.ideal) : id;
        return Array.isArray(value) ? value[0] : value || undefined;
      };

      window.__llamaMicrophone = {
        push(base64) {
          if (!session) return;
          const bytes = Uint8Array.from(atob(base64), (c) => c.charCodeAt(0));
          const samples = new Float32Array(bytes.buffer);
          session.ready.then(({ node }) => node.port.postMessage(samples, [samples.buffer])).catch(() => {});
        },
        end() {
          const current = session;
          if (!current) return;
          session = null;
          clearTimeout(stopTimer);
          for (const track of [...current.tracks]) {
            track.stop();
            track.dispatchEvent(new Event('ended'));
          }
          current.ready.then(({ context }) => context.close()).catch(() => {});
        }
      };

      const getUserMedia = devices.getUserMedia.bind(devices);
      devices.getUserMedia = async (constraints = {}) => {
        if (constraints.video || !constraints.audio) return getUserMedia(constraints);
        clearTimeout(stopTimer);
        const deviceId = requestedDevice(constraints.audio);
        if (session && session.deviceId !== deviceId && session.tracks.size === 0) stopSession();
        session ??= openSession(deviceId);
        const current = session;
        const { context, node, info } = await current.ready;

        const destination = context.createMediaStreamDestination();
        destination.channelCount = 1;
        node.connect(destination);
        const track = destination.stream.getAudioTracks()[0];
        current.tracks.add(track);
        const settings = track.getSettings.bind(track);
        Object.defineProperties(track, {
          label: { value: info.label },
          getSettings: {
            value: () => ({
              ...settings(), deviceId: deviceId ?? 'default', sampleRate: info.sampleRate, channelCount: 1,
              echoCancellation: false, noiseSuppression: false, autoGainControl: false
            })
          }
        });
        const stop = track.stop.bind(track);
        track.stop = () => {
          stop();
          try { node.disconnect(destination); } catch {}
          current.tracks.delete(track);
          if (current.tracks.size === 0 && session === current) {
            clearTimeout(stopTimer);
            stopTimer = setTimeout(() => { if (session === current && current.tracks.size === 0) stopSession(); }, 1000);
          }
        };
        return destination.stream;
      };

      const enumerateDevices = devices.enumerateDevices.bind(devices);
      devices.enumerateDevices = async () => {
        const [others, inputs] = await Promise.all([
          enumerateDevices().then((list) => list.filter((device) => device.kind !== 'audioinput')).catch(() => []),
          ask({ type: 'devices' }).catch(() => [])
        ]);
        return [
          ...inputs.map(({ deviceId, label }) => ({
            deviceId, label, kind: 'audioinput', groupId: '',
            toJSON() { return { deviceId, label, kind: 'audioinput', groupId: '' }; }
          })),
          ...others
        ];
      };

      const permissions = navigator.permissions;
      if (permissions?.query) {
        const query = permissions.query.bind(permissions);
        permissions.query = async (descriptor) => {
          if (descriptor?.name !== 'microphone') return query(descriptor);
          const state = await ask({ type: 'permission' }).catch(() => 'prompt');
          const status = new EventTarget();
          return Object.assign(status, { name: 'microphone', state, onchange: null });
        };
      }
    })();
    """
}
