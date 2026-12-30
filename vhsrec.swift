// Запись видеокассет с USB-адаптера: vhsrec <файл.mov> [секунды] [усиление звука, дБ]
// Без секунд (или 0) пишет до Ctrl+C. Усиление адаптера 1.5...48 дБ; без аргумента не меняется.
import AVFoundation
import CoreAudio

setvbuf(stdout, nil, _IOLBF, 0)
func die(_ s: String) -> Never { print("ОШИБКА: \(s)"); exit(1) }

let args = CommandLine.arguments
guard args.count >= 2 else { die("использование: vhsrec <файл.mov> [секунды]") }
let url = URL(fileURLWithPath: args[1])
let secs: Double? = args.count > 2 ? Double(args[2]) : nil
let limit: Double? = secs == 0 ? nil : secs
if args.count > 2 && secs == nil { die("длительность должна быть числом секунд") }
if FileManager.default.fileExists(atPath: url.path) { die("файл уже есть, не перезаписываю: \(url.path)") }

func ask(_ t: AVMediaType) -> Bool {
    let s = DispatchSemaphore(value: 0); var ok = false
    AVCaptureDevice.requestAccess(for: t) { ok = $0; s.signal() }
    return s.wait(timeout: .now() + 60) == .success && ok
}
guard ask(.video) else { die("нет доступа к камере") }
guard ask(.audio) else { die("нет доступа к микрофону") }

let found = AVCaptureDevice.DiscoverySession(deviceTypes: [.external, .microphone], mediaType: nil, position: .unspecified).devices
guard let cam = found.first(where: { $0.localizedName == "USB2.0 PC CAMERA" && $0.hasMediaType(.video) }) else { die("адаптер (видео) не найден") }
guard let mic = found.first(where: { $0.localizedName == "USB2.0 MIC" }) else { die("адаптер (звук) не найден") }

if args.count > 3 {
    guard var g = Float32(args[3]) else { die("усиление должно быть числом дБ") }
    var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
    var uid = mic.uniqueID as CFString; var id = AudioObjectID(0); var n = UInt32(4)
    let e1 = withUnsafeMutablePointer(to: &uid) { AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, UInt32(MemoryLayout<CFString>.size), $0, &n, &id) }
    var v = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeDecibels, mScope: kAudioDevicePropertyScopeInput, mElement: 1)
    guard e1 == noErr, id != 0, AudioObjectSetPropertyData(id, &v, 0, nil, 4, &g) == noErr else { die("не удалось выставить усиление") }
    usleep(200_000); n = 4; AudioObjectGetPropertyData(id, &v, 0, nil, &n, &g)
    print("Усиление звука: \(g) дБ")
}

final class Recorder: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    let writer: AVAssetWriter, vIn: AVAssetWriterInput, aIn: AVAssetWriterInput
    var start: CMTime?, lastV = CMTime.invalid, nextA = CMTime.invalid
    var frames = 0, samples = 0, lateV = 0, busyV = 0, busyA = 0, gaps = 0, gapSec = 0.0, longV = 0
    var peak = 0, stopping = false
    var clock: CMClock?, firstSeen: CMTime?, stale = 0
    init(_ url: URL) throws {
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        writer.movieFragmentInterval = CMTime(seconds: 10, preferredTimescale: 600) // при сбое пропадут лишь последние секунды
        vIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 640, AVVideoHeightKey: 480,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 8_000_000,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel, AVVideoMaxKeyFrameIntervalDurationKey: 2]])
        aIn = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false])
        super.init()
        for i in [vIn, aIn] { i.expectsMediaDataInRealTime = true; writer.add(i) }
        guard writer.startWriting() else { throw writer.error! }
    }
    func captureOutput(_ o: AVCaptureOutput, didOutput b: CMSampleBuffer, from c: AVCaptureConnection) {
        if stopping || clock == nil { return }
        let t = CMSampleBufferGetPresentationTimeStamp(b)
        // Адаптер при включении отдаёт кадр со старой меткой времени: такие выбрасываем
        if let clock {
            let now = CMClockGetTime(clock)
            if abs((now - t).seconds) > 2 { stale += 1; return }
            if firstSeen == nil { firstSeen = now }
            if start == nil, (now - firstSeen!).seconds < 1.5 { return } // разгон: звук включается позже видео
        }
        if o is AVCaptureVideoDataOutput {
            if start == nil { start = t; writer.startSession(atSourceTime: t) }
            if lastV.isValid, (t - lastV).seconds > 0.1 { longV += 1 }
            lastV = t
            if vIn.isReadyForMoreMediaData, vIn.append(b) { frames += 1 } else { busyV += 1 }
        } else {
            guard let s = start, t >= s else { return }
            if nextA.isValid { let d = (t - nextA).seconds; if abs(d) > 0.002 { gaps += 1; gapSec += d } }
            let n = CMSampleBufferGetNumSamples(b)
            nextA = t + CMTime(value: CMTimeValue(n), timescale: 48000)
            if let db = CMSampleBufferGetDataBuffer(b), let f = CMSampleBufferGetFormatDescription(b),
               let d = CMAudioFormatDescriptionGetStreamBasicDescription(f)?.pointee, d.mBitsPerChannel == 16 {
                var len = 0; var p: UnsafeMutablePointer<CChar>?
                if CMBlockBufferGetDataPointer(db, atOffset: 0, lengthAtOffsetOut: &len, totalLengthOut: nil, dataPointerOut: &p) == noErr, let p {
                    p.withMemoryRebound(to: Int16.self, capacity: len / 2) { q in for i in 0..<(len / 2) { peak = max(peak, abs(Int(q[i]))) } }
                }
            }
            if aIn.isReadyForMoreMediaData, aIn.append(b) { samples += n } else { busyA += 1 }
        }
    }
    func captureOutput(_ o: AVCaptureOutput, didDrop b: CMSampleBuffer, from c: AVCaptureConnection) { lateV += 1 }
    var elapsed: Double { start == nil || !lastV.isValid ? 0 : (lastV - start!).seconds }
    func report() {
        print(String(format: "%.0f с | кадров %d (%.2f к/с) | звука %.2f с | разрывов звука %d (%.3f с) | пауз видео %d | потеряно: кадров %d+%d, звука %d | старых меток %d | пик %.1f дБ",
            elapsed, frames, Double(frames) / max(elapsed, 0.001), Double(samples) / 48000, gaps, gapSec, longV, lateV, busyV, busyA, stale,
            20 * log10(Double(max(peak, 1)) / 32768)))
        peak = 0
    }
}

let q = DispatchQueue(label: "rec", qos: .userInteractive)
let rec: Recorder
do { rec = try Recorder(url) } catch { die("не создать файл: \(error.localizedDescription)") }
let session = AVCaptureSession()
let vo = AVCaptureVideoDataOutput(), ao = AVCaptureAudioDataOutput()
do {
    session.beginConfiguration()
    session.addInput(try AVCaptureDeviceInput(device: cam))
    session.addInput(try AVCaptureDeviceInput(device: mic))
    vo.alwaysDiscardsLateVideoFrames = false
    ao.audioSettings = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false]
    vo.setSampleBufferDelegate(rec, queue: q); ao.setSampleBufferDelegate(rec, queue: q)
    session.addOutput(vo); session.addOutput(ao)
    session.commitConfiguration()
    try cam.lockForConfiguration()
    if let r = cam.activeFormat.videoSupportedFrameRateRanges.max(by: { $0.maxFrameRate < $1.maxFrameRate }) {
        cam.activeVideoMinFrameDuration = r.minFrameDuration
    }
} catch { die("не открыть адаптер: \(error.localizedDescription)") }
let awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Запись кассеты")
session.startRunning()
guard let clk = session.synchronizationClock else { die("нет часов сессии") }
q.sync { rec.clock = clk }
cam.unlockForConfiguration()
print("Пишу в \(url.path)")

func finish(_ why: String) {
    q.async {
        if rec.stopping { return }
        rec.stopping = true
        guard rec.start != nil else { die("от адаптера не пришло ни одного кадра") }
        rec.vIn.markAsFinished(); rec.aIn.markAsFinished()
        rec.writer.finishWriting {
            print("Стоп: \(why)"); rec.report()
            if rec.writer.status != .completed { die("файл не закрыт: \(rec.writer.error?.localizedDescription ?? "?")") }
            ProcessInfo.processInfo.endActivity(awake); exit(0)
        }
    }
}
signal(SIGINT, SIG_IGN); signal(SIGTERM, SIG_IGN)
let sigs = [SIGINT, SIGTERM].map { n -> DispatchSourceSignal in
    let s = DispatchSource.makeSignalSource(signal: n, queue: .main); s.setEventHandler { finish("остановлено") }; s.resume(); return s }
let began = Date(); var tick = 0
let timer = DispatchSource.makeTimerSource(queue: .main)
timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
timer.setEventHandler {
    tick += 1
    q.async {
        if rec.stopping { return }
        if rec.writer.status == .failed { die("запись прервалась: \(rec.writer.error?.localizedDescription ?? "?")") }
        if tick % 20 == 0 { rec.report() }
        if let l = limit, rec.elapsed >= l { finish("время вышло") }
    }
    if let l = limit, Date().timeIntervalSince(began) > l + 15 { finish("адаптер перестал отдавать кадры") }
}
timer.resume()
_ = sigs
dispatchMain()
