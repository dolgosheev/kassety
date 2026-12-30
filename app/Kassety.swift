// «Кассеты»: запись видеокассет с USB-адаптера. Сборка: ./build.sh
import SwiftUI
import AVFoundation
import CoreAudio

let debug = ProcessInfo.processInfo.environment["VHS_SELFTEST"] != nil
let store = debug ? UserDefaults(suiteName: "local.kassety.selftest")! : UserDefaults.standard
/// Язык интерфейса. Русский текст в коде служит ключом; переводы лежат в lang/en.json и lang/zh.json внутри приложения
enum Lang: String, CaseIterable {
    case ru, en, zh
    var title: String { self == .ru ? "Русский" : self == .en ? "English" : "中文" }
    static let tables: [Lang: [String: String]] = {
        var t: [Lang: [String: String]] = [:]
        for l in [Lang.en, .zh] {
            if let u = Bundle.main.url(forResource: l.rawValue, withExtension: "json", subdirectory: "lang"), let d = try? Data(contentsOf: u),
               let j = try? JSONSerialization.jsonObject(with: d) as? [String: String] { t[l] = j }
        }
        return t
    }()
    /// Выбранный язык; при первом запуске берём язык системы, в самопроверке русский или VHS_LANG
    static var current: Lang = {
        if debug { return Lang(rawValue: ProcessInfo.processInfo.environment["VHS_LANG"] ?? "ru") ?? .ru }
        if let s = store.string(forKey: "lang"), let l = Lang(rawValue: s) { return l }
        let sys = Locale.preferredLanguages.first ?? "en"
        return sys.hasPrefix("ru") ? .ru : sys.hasPrefix("zh") ? .zh : .en
    }()
    static func text(_ key: String, _ l: Lang = current) -> String { tables[l]?[key] ?? key }
    /// Одна и та же подпись на всех языках: чтобы читать сведения из файла, записанного при другом языке
    static func variants(_ key: String) -> [String] { allCases.map { text(key, $0) } }
}
/// Строка интерфейса: текст остаётся ключом, вставки подставляются в перевод по порядку или по номеру (%1$@)
struct Loc: ExpressibleByStringInterpolation {
    var key: String, args: [String] = []
    init(stringLiteral v: String) { key = v }
    init(stringInterpolation v: StringInterpolation) { key = v.key; args = v.args }
    struct StringInterpolation: StringInterpolationProtocol {
        var key = "", args: [String] = []
        init(literalCapacity: Int, interpolationCount: Int) {}
        mutating func appendLiteral(_ l: String) { key += l }
        mutating func appendInterpolation<V>(_ v: V) { key += "%@"; args.append("\(v)") }
    }
}
func T(_ l: Loc) -> String {
    var s = Lang.text(l.key)
    if l.args.isEmpty { return s }
    for (i, a) in l.args.enumerated() { s = s.replacingOccurrences(of: "%\(i + 1)$@", with: a) }
    var out = "", rest = Substring(s), i = 0
    while i < l.args.count, let r = rest.range(of: "%@") { out += rest[..<r.lowerBound] + l.args[i]; rest = rest[r.upperBound...]; i += 1 }
    return out + rest
}
extension String {
    /// Десятичная запятая по-русски, точка в остальных языках
    var localDecimal: String { Lang.current == .ru ? replacingOccurrences(of: ".", with: ",") : self }
}
enum Signal { case waiting, blue, ok }
struct Stats { var elapsed = 0.0, lost = 0, gaps = 0, peak = -90.0, signal = Signal.waiting }
struct Toast: Identifiable, Equatable { let id = UUID(); let text: String; let error: Bool }

/// Один файл записи. Все методы вызываются только на очереди захвата.
final class Take {
    let url: URL, writer: AVAssetWriter, vIn: AVAssetWriterInput, aIn: AVAssetWriterInput
    var start: CMTime?, lastV = CMTime.invalid, nextA = CMTime.invalid
    var lost = 0, gaps = 0
    init(_ url: URL) throws {
        self.url = url
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        writer.movieFragmentInterval = CMTime(seconds: 10, preferredTimescale: 600) // при сбое пропадут лишь последние секунды
        vIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 640, AVVideoHeightKey: 480,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 8_000_000,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel, AVVideoMaxKeyFrameIntervalDurationKey: 2]])
        aIn = AVAssetWriterInput(mediaType: .audio, outputSettings: Engine.pcm)
        for i in [vIn, aIn] { i.expectsMediaDataInRealTime = true; writer.add(i) }
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    }
    var elapsed: Double { start.map { lastV.isValid ? (lastV - $0).seconds : 0 } ?? 0 }
    func video(_ b: CMSampleBuffer, _ t: CMTime) {
        if start == nil { start = t; writer.startSession(atSourceTime: t) }
        if lastV.isValid, (t - lastV).seconds > 0.1 { gaps += 1 }
        lastV = t
        if !(vIn.isReadyForMoreMediaData && vIn.append(b)) { lost += 1 }
    }
    private var dropping = false
    /// Дорожка звука должна быть сплошной: разрыв заполняем тишиной, нахлёст пропускаем. Иначе всё, что дальше, съедет
    func audio(_ b: CMSampleBuffer, _ t: CMTime) {
        guard let s = start, t >= s else { return }
        if nextA.isValid {
            let gap = (t - nextA).seconds
            if gap < -0.002 { if !dropping { gaps += 1; dropping = true; if debug { print("звук внахлёст", gap) } }; return }
            if gap > 0.002 { gaps += 1; if debug { print("разрыв звука", gap) }; if !silence(nextA, gap, b) { lost += 1 } }
        }
        dropping = false
        nextA = t + CMTime(value: CMTimeValue(CMSampleBufferGetNumSamples(b)), timescale: 48000)
        if !(aIn.isReadyForMoreMediaData && aIn.append(b)) { lost += 1 }
    }
    private func silence(_ at: CMTime, _ sec: Double, _ like: CMSampleBuffer) -> Bool {
        guard sec < 30, let f = CMSampleBufferGetFormatDescription(like), let d = CMAudioFormatDescriptionGetStreamBasicDescription(f)?.pointee else { return false }
        let n = Int((sec * d.mSampleRate).rounded()), bytes = n * Int(d.mBytesPerFrame)
        var block: CMBlockBuffer?, out: CMSampleBuffer?
        guard bytes > 0, CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: bytes, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr, let block,
              CMBlockBufferFillDataBytes(with: 0, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes) == noErr,
              CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block, formatDescription: f, sampleCount: n, presentationTimeStamp: at, packetDescriptions: nil, sampleBufferOut: &out) == noErr, let out else { return false }
        return aIn.isReadyForMoreMediaData && aIn.append(out)
    }
}

/// Сведения о записи. Хранятся внутри MP4 (дата, описание, ключевые слова), теги видны и в Finder
struct Info: Codable, Equatable {
    var date = "", place = "", people = "", tags: [String] = [], note = ""
    var filled: Int { [date, place, people, note].filter { !$0.isEmpty }.count + (tags.isEmpty ? 0 : 1) }
    var words: [String] { var a: [String] = []; for w in tags + Info.split(place) + Info.split(people) where !a.contains(w) { a.append(w) }; return a }
    var finderTags: [String] { var a = tags; for w in Info.split(place) where !a.contains(w) { a.append(w) }; return a }
    static func split(_ s: String) -> [String] { s.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }
    func trimmed() -> Info {
        let t = { (x: String) in x.trimmingCharacters(in: .whitespacesAndNewlines) }
        return Info(date: t(date), place: Info.split(place).joined(separator: ", "), people: Info.split(people).joined(separator: ", "), tags: tags, note: t(note))
    }
    /// 24.05.1998, 05.1998 и 1998 → 1998-05-24, 1998-05, 1998; остальное как есть
    var isoDate: String {
        let n = date.split(whereSeparator: { ".-/".contains($0) }).map(String.init)
        guard n.allSatisfy({ Int($0) != nil }), (1...3).contains(n.count) else { return date }
        let o = n[0].count == 4 ? n : n.reversed()
        guard o[0].count == 4, o.count < 2 || (1...12).contains(Int(o[1])!), o.count < 3 || (1...31).contains(Int(o[2])!) else { return date }
        return ([o[0]] + o.dropFirst().map { String(format: "%02d", Int($0)!) }).joined(separator: "-")
    }
    /// Год обязателен; месяц числом или словом («май», «мая», «сент.»), день по желанию
    var when: (y: Int, m: Int?, d: Int?)? {
        let months = ["янв", "фев", "мар", "апр", "ма", "июн", "июл", "авг", "сен", "окт", "ноя", "дек"], english = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
        var y: Int?, m: Int?, d: Int?, nums: [Int] = [], yearFirst = false
        for (i, t) in date.lowercased().split(whereSeparator: { " .,-/".contains($0) }).enumerated() {
            if let n = Int(t) { if t.count == 4, (1800...2100).contains(n), y == nil { y = n; yearFirst = i == 0 } else { nums.append(n) } }
            else if let k = months.firstIndex(where: { t.hasPrefix($0) }) ?? english.firstIndex(where: { t.hasPrefix($0) }) { m = k + 1 }
        }
        guard let y else { return nil }
        if m != nil { d = nums.first }
        else if nums.count >= 2 { (d, m) = yearFirst ? (nums[1], nums[0]) : (nums[0], nums[1]) }
        else { m = nums.first }
        if let v = m, !(1...12).contains(v) { m = nil; d = nil }
        if let v = d, !(1...31).contains(v) { d = nil }
        return (y, m, d)
    }
    var shot: Date? { when.flatMap { Calendar.current.date(from: DateComponents(year: $0.y, month: $0.m ?? 1, day: $0.d ?? 1, hour: 12)) } }
    /// Текст для поля «Комментарии» в свойствах Finder
    var comment: String { [[date, place].filter { !$0.isEmpty }.joined(separator: " · "), people.isEmpty ? "" : T("В кадре: ") + people, note].filter { !$0.isEmpty }.joined(separator: "\n") }
    func args(_ title: String, _ ext: String = "mp4") -> [String] {
        let about = [place.isEmpty ? "" : T("Место: ") + place, people.isEmpty ? "" : T("В кадре: ") + people, note].filter { !$0.isEmpty }.joined(separator: "\n")
        var a = ["-metadata", "title=\(title)", "-metadata", "date=\(isoDate)", "-metadata", "description=\(about)", "-metadata", "keywords=\(words.joined(separator: ", "))"]
        if ext == "avi" { a += ["-metadata", "comment=\(about)", "-metadata", "IKEY=\(words.joined(separator: ", "))"] } // других полей у AVI нет
        // дата создания: по ней фотоархивы ставят ролик на своё место
        if let w = when {
            let full = String(format: "%04d-%02d-%02d", w.y, w.m ?? 1, w.d ?? 1)
            for k in ["-metadata", "-metadata:s"] { a += [k, "creation_time=\(full)T12:00:00Z"] }
        }
        return a
    }
    static func read(_ u: URL) -> Info {
        var i = Info(), words: [String] = []
        func date(_ v: String) { let d = v.split(separator: "-"); i.date = d.allSatisfy { Int($0) != nil } ? d.reversed().joined(separator: ".") : v }
        func about(_ v: String) {
            var rest: [String] = []
            for l in v.components(separatedBy: "\n") {
                // подпись могла быть записана при другом языке интерфейса
                if rest.isEmpty, let p = Lang.variants("Место: ").first(where: { l.hasPrefix($0) }) { i.place = String(l.dropFirst(p.count)) }
                else if rest.isEmpty, let p = Lang.variants("В кадре: ").first(where: { l.hasPrefix($0) }) { i.people = String(l.dropFirst(p.count)) } else { rest.append(l) }
            }
            i.note = rest.joined(separator: "\n")
        }
        if Media.native(u) {
            for m in AVURLAsset(url: u).metadata(forFormat: .iTunesMetadata) {
                guard let id = m.identifier?.rawValue, let v = m.stringValue else { continue }
                if id.hasSuffix("/%A9day") { date(v) } else if id.hasSuffix("/keyw") { words = split(v) } else if id.hasSuffix("/desc") { about(v) }
            }
        } else { // в AVI описание лежит в comment, ключевые слова в IKEY
            let t = Media.tags(u)
            if let v = t["date"], !v.isEmpty { date(v) }
            if let v = t["keywords"] ?? t["ikey"] { words = split(v) }
            if let v = t["description"] ?? t["comment"], !v.isEmpty { about(v) }
        }
        let other = split(i.place) + split(i.people); i.tags = words.filter { !other.contains($0) }
        return i
    }
    /// Для склейки: собираем всё, дату оставляем, только если она общая
    static func join(_ a: [Info]) -> Info {
        func uniq(_ x: [String]) -> [String] { var o: [String] = []; for w in x where !w.isEmpty && !o.contains(w) { o.append(w) }; return o }
        let d = uniq(a.map(\.date))
        return Info(date: d.count == 1 ? d[0] : "", place: uniq(a.flatMap { split($0.place) }).joined(separator: ", "), people: uniq(a.flatMap { split($0.people) }).joined(separator: ", "),
                    tags: uniq(a.flatMap(\.tags)), note: uniq(a.map(\.note)).joined(separator: "\n"))
    }
    /// Меняем в Finder только свои теги, поставленные вручную не трогаем
    static func mark(_ u: URL, old: Info, new: Info) {
        let now = (try? u.resourceValues(forKeys: [.tagNamesKey]).tagNames) ?? []
        let keep = now.filter { !old.finderTags.contains($0) && !new.finderTags.contains($0) }
        let all = keep + new.finderTags, key = "com.apple.metadata:_kMDItemUserTags"
        guard all != now else { return }
        if all.isEmpty { removexattr(u.path, key, 0); return }
        if let d = try? PropertyListSerialization.data(fromPropertyList: all, format: .binary, options: 0) { _ = d.withUnsafeBytes { setxattr(u.path, key, $0.baseAddress, d.count, 0, 0) } }
    }
    /// Сведения для поиска Spotlight и окна свойств: сам MP4 система на них не читает. Дата съёмки становится датой создания файла
    static func spotlight(_ u: URL, _ i: Info) {
        func set(_ k: String, _ v: Any?) {
            let key = "com.apple.metadata:" + k
            guard let v, let d = try? PropertyListSerialization.data(fromPropertyList: v, format: .binary, options: 0) else { removexattr(u.path, key, 0); return }
            _ = d.withUnsafeBytes { setxattr(u.path, key, $0.baseAddress, d.count, 0, 0) }
        }
        set("kMDItemDescription", i.note.isEmpty ? nil : i.note)
        set("kMDItemKeywords", i.words.isEmpty ? nil : i.words)
        set("kMDItemNamedLocation", i.place.isEmpty ? nil : i.place)
        set("kMDItemParticipants", split(i.people).isEmpty ? nil : split(i.people))
        set("kMDItemContentCreationDate", i.shot)
        if let d = i.shot { var u = u, v = URLResourceValues(); v.creationDate = d; try? u.setResourceValues(v) }
    }
}
/// Ранее введённые значения, чтобы выбирать, а не печатать
enum Memory {
    static var presets: [String] { [T("Семья"), T("Дети"), T("День рождения"), T("Праздник"), T("Новый год"), T("Свадьба"), T("Школа"), T("Отпуск"), T("Дача"), T("Друзья")] }
    static func list(_ k: String) -> [String] { store.stringArray(forKey: "memory." + k) ?? [] }
    static func add(_ i: Info) {
        for (k, v) in [("place", Info.split(i.place)), ("people", Info.split(i.people)), ("tags", i.tags.filter { !presets.contains($0) })] where !v.isEmpty {
            store.set(Array((v + list(k).filter { !v.contains($0) }).prefix(40)), forKey: "memory." + k)
        }
    }
}

/// MKV и AVI система не читает: длину, формат и кадр берём через ffmpeg, а для просмотра перепаковываем запись во временный файл
enum Media {
    static let kinds = ["mp4", "mkv", "avi"]
    static func native(_ u: URL) -> Bool { ["mp4", "mov", "m4v"].contains(u.pathExtension.lowercased()) }
    /// Готовая запись, а не файл, который ещё пишется
    static func ready(_ u: URL) -> Bool { kinds.contains(u.pathExtension.lowercased()) && !u.deletingPathExtension().lastPathComponent.hasSuffix(".part") }
    struct Facts {
        var length = 0.0, bytes = 0, video = "", audio = "", size = CGSize.zero, streams = 0, ext = ""
        var codec: String { ["h264": "H.264", "hevc": "H.265", "mpeg4": "Xvid"][video] ?? video.uppercased() }
        var label: String { ext.uppercased() + (codec.isEmpty ? "" : " · " + codec) }
        var sizeText: String { Media.sizeText(Double(bytes)) }
        /// Сколько места занимает минута записи: чем меньше, тем плотнее сжатие
        var rate: String {
            guard length > 1, bytes > 0 else { return "" }
            let v = Double(bytes) / 1e6 / (length / 60)
            return (v >= 10 ? String(format: "%.0f", v) : String(format: "%.1f", v).localDecimal) + T(" МБ/мин")
        }
        var line: String { [label, rate].filter { !$0.isEmpty }.joined(separator: " · ") }
    }
    static func sizeText(_ bytes: Double) -> String {
        bytes >= 1e9 ? String(format: "%.1f", bytes / 1e9).localDecimal + T(" ГБ")
            : bytes >= 1e7 ? String(format: T("%.0f МБ"), bytes / 1e6) : String(format: T("%.1f МБ"), bytes / 1e6).localDecimal
    }
    static func run(_ tool: String, _ args: [String], low: Bool = false) -> Data? {
        let p = Process(), pipe = Pipe(); p.executableURL = URL(fileURLWithPath: tool); p.arguments = args
        if low { p.qualityOfService = .utility }
        p.standardOutput = pipe; p.standardError = FileHandle.nullDevice; p.standardInput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
        return p.terminationStatus == 0 ? d : nil
    }
    static func facts(_ u: URL) -> Facts {
        var f = Facts(); f.ext = u.pathExtension.lowercased(); f.bytes = (try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard let d = run(Engine.ffprobe, ["-v", "error", "-show_entries", "stream=codec_type,codec_name,width,height:format=duration", "-of", "json", u.path]),
              let j = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return f }
        f.length = Double((j["format"] as? [String: Any])?["duration"] as? String ?? "") ?? 0
        for st in j["streams"] as? [[String: Any]] ?? [] {
            f.streams += 1
            let c = st["codec_name"] as? String ?? "", kind = st["codec_type"] as? String
            if kind == "video", f.video.isEmpty { f.video = c; f.size = CGSize(width: st["width"] as? Int ?? 0, height: st["height"] as? Int ?? 0) }
            else if kind == "audio", f.audio.isEmpty { f.audio = c }
        }
        return f
    }
    /// Теги файла, ключи строчными буквами
    static func tags(_ u: URL) -> [String: String] {
        guard let d = run(Engine.ffprobe, ["-v", "error", "-show_entries", "format_tags", "-of", "json", u.path]),
              let j = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any], let t = (j["format"] as? [String: Any])?["tags"] as? [String: Any] else { return [:] }
        var out: [String: String] = [:]
        for (k, v) in t { if let v = v as? String { out[k.lowercased()] = v } }
        return out
    }
    /// Длина и число дорожек: по ним проверяем, что копия полная
    static func whole(_ u: URL) -> (length: Double, tracks: Int) {
        if native(u) { let a = AVURLAsset(url: u); return (a.duration.seconds, a.tracks.count) }
        let f = facts(u); return (f.length, f.streams)
    }
    static func shot(_ u: URL, at: Double) -> CGImage? {
        if native(u) {
            let g = AVAssetImageGenerator(asset: AVURLAsset(url: u)); g.maximumSize = CGSize(width: 480, height: 360); g.appliesPreferredTrackTransform = true
            return try? g.copyCGImage(at: CMTime(seconds: at, preferredTimescale: 600), actualTime: nil)
        }
        let d = run(Engine.ffmpeg, ["-v", "error", "-nostdin", "-ss", String(format: "%.2f", at), "-i", u.path, "-frames:v", "1", "-vf", "scale=480:-2", "-f", "image2pipe", "-c:v", "png", "pipe:1"])
        return d.flatMap { NSBitmapImageRep(data: $0)?.cgImage }
    }
    /// Сколько байт занимают пакеты файла на отрезке
    static func packets(_ u: URL, from: Double, length: Double) -> Double {
        guard let d = run(Engine.ffprobe, ["-v", "error", "-read_intervals", String(format: "%.2f%%+%.2f", from, length + 1), "-show_entries", "packet=pts_time,size", "-of", "csv=p=0", u.path], low: true),
              let t = String(data: d, encoding: .utf8) else { return 0 }
        var sum = 0.0
        for l in t.split(separator: "\n") {
            let c = l.split(separator: ",")
            if c.count >= 2, let at = Double(c[0]), let size = Double(c[1]), at >= from, at < from + length { sum += size }
        }
        return sum
    }
    /// Примерный размер после сжатия. Сжимаем несколько коротких кусков записи теми же настройками и считаем двумя способами:
    /// по размеру кусков на секунду и по тому, во сколько раз куски стали меньше тех же мест нынешнего файла
    static func sample(_ args: [String], ext: String, length: Double, now: URL, bytes: Int, alive: () -> Bool) -> Double? {
        let n = length > 600 ? 5 : 3, piece = min(5.0, length), starts = length < 20 ? [0.0] : (0..<n).map { (Double($0) + 0.5) / Double(n) * (length - piece) }
        var new = 0.0, old = 0.0
        for at in starts {
            guard alive(), piece > 0 else { return nil }
            let out = FileManager.default.temporaryDirectory.appendingPathComponent("kassety-probe-\(UUID().uuidString).\(ext)")
            defer { try? FileManager.default.removeItem(at: out) }
            guard run(Engine.ffmpeg, ["-v", "error", "-nostdin", "-y", "-ss", String(format: "%.2f", at), "-t", String(format: "%.2f", piece)] + args + [out.path], low: true) != nil else { return nil }
            new += Double((try? out.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0); old += packets(now, from: at, length: piece)
        }
        guard new > 0 else { return nil }
        // Два счёта ошибаются в разные стороны, когда куски попали на сцены проще или сложнее средних: берём середину между ними
        let direct = new / (piece * Double(starts.count)) * length
        return old > 0 ? (direct * Double(bytes) * new / old).squareRoot() : direct
    }
    // Файл для плеера
    static let viewDir = FileManager.default.temporaryDirectory.appendingPathComponent("kassety-view")
    private static let viewQ = DispatchQueue(label: "kassety.view"), lock = NSLock()
    private static var viewRun: Process?, ticket = 0
    /// Родной формат отдаём сразу. Остальное перепаковываем: картинка как есть, звук в AAC. Ответ приходит только на последний запрос
    static func playable(_ u: URL, _ done: @escaping (URL?) -> Void) {
        if native(u) { return done(u) }
        lock.lock(); ticket += 1; let mine = ticket; viewRun?.terminate(); lock.unlock()
        func last() -> Bool { lock.lock(); defer { lock.unlock() }; return mine == ticket }
        viewQ.async {
            guard last() else { return }
            let f = facts(u), fm = FileManager.default, date = (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.timeIntervalSince1970 ?? 0
            let out = viewDir.appendingPathComponent("\(abs(u.path.hashValue))-\(f.bytes)-\(Int(date)).mp4"), tmp = out.appendingPathExtension("tmp")
            if fm.fileExists(atPath: out.path) { return DispatchQueue.main.async { done(out) } }
            try? fm.removeItem(at: viewDir); try? fm.createDirectory(at: viewDir, withIntermediateDirectories: true) // держим один такой файл
            let free = (try? viewDir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage) ?? 0
            guard ["h264", "hevc", "mpeg4"].contains(f.video), free > Int64(f.bytes) + 2_000_000_000 else { return DispatchQueue.main.async { done(nil) } }
            let p = Process(); p.executableURL = URL(fileURLWithPath: Engine.ffmpeg)
            p.arguments = ["-v", "error", "-nostdin", "-y", "-i", u.path, "-map", "0:v:0", "-map", "0:a:0?", "-c:v", "copy"] + (f.video == "hevc" ? ["-tag:v", "hvc1"] : [])
                + (f.audio == "aac" ? ["-c:a", "copy"] : ["-c:a", "aac", "-b:a", "160k"]) + ["-f", "mp4", tmp.path]
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            lock.lock(); viewRun = p; lock.unlock()
            let ran = (try? p.run()) != nil
            if ran { p.waitUntilExit() }
            lock.lock(); viewRun = nil; lock.unlock()
            let ok = ran && p.terminationStatus == 0 && last() && (try? fm.moveItem(at: tmp, to: out)) != nil
            if !ok { try? fm.removeItem(at: tmp) }
            if last() { DispatchQueue.main.async { done(ok ? out : nil) } }
        }
    }
    /// Убираем временный файл просмотра
    static func clearView(wait: Bool = false) {
        lock.lock(); ticket += 1; viewRun?.terminate(); lock.unlock()
        if wait { try? FileManager.default.removeItem(at: viewDir) } else { viewQ.async { try? FileManager.default.removeItem(at: viewDir) } }
    }
}

/// Насколько сильно сжимать картинку при смене формата
enum Quality: String, CaseIterable, Identifiable {
    case high, medium, low
    var id: String { rawValue }
    var step: Int { self == .high ? 0 : self == .medium ? 1 : 2 }
    var title: String { [T("Высокое"), T("Среднее"), T("Экономное")][step] }
    var about: String { [T("Как при записи, файл самый большой"), T("Файл заметно меньше, картинка чуть мягче"), T("Самый маленький файл, на картинке видны следы сжатия")][step] }
    var suffix: String { ["", T(" среднее"), T(" экономное")][step] } // пометка в имени копии
}

enum VideoFormat: String, CaseIterable, Identifiable {
    case h264, h265, mkv, avi
    var id: String { rawValue }
    var title: String { switch self { case .h264: "MP4, H.264"; case .h265: "MP4, H.265 (HEVC)"; case .mkv: "MKV"; case .avi: "AVI" } }
    var about: String {
        switch self {
        case .h264: T("Открывается на любом устройстве. Обычный формат «Кассет»")
        case .h265: T("Файл примерно вдвое меньше при том же качестве. Для iPhone, новых телевизоров и компьютеров")
        case .mkv: T("Картинка и звук переносятся как есть, качество то же. Для компьютера и медиаплееров")
        case .avi: T("Для старых DVD-плееров и телевизоров с USB. Качество немного ниже")
        }
    }
    var ext: String { self == .mkv ? "mkv" : self == .avi ? "avi" : "mp4" }
    var suffix: String { self == .h264 ? " H.264" : self == .h265 ? " H.265" : "" } // для копии рядом с исходным MP4
    /// copy: меняется только упаковка, картинка и звук переносятся как есть
    func args(_ src: URL, copy: Bool = false, hevc: Bool = false, quality: Quality = .high) -> [String] {
        if self == .mkv || copy { return ["-i", src.path, "-map", "0:v:0", "-map", "0:a:0", "-c", "copy"] + (hevc && self != .mkv ? ["-tag:v", "hvc1"] : []) }
        // из исходной записи с адаптера убираем повторы кадров, как при обычной подготовке MP4
        let mov = src.pathExtension == "mov"
        let head = ["-i", src.path] + (mov ? ["-vf", "mpdecimate,fps=25"] : []) + ["-af", "aresample=async=1:first_pts=0" + (mov ? ",highpass=f=40" : "")]
        let q = quality.step, aac = ["-c:a", "aac", "-b:a", ["160k", "128k", "96k"][q]]
        switch self {
        case .h264: return head + ["-c:v", "libx264", "-preset", "medium", "-crf", ["18", "23", "28"][q], "-pix_fmt", "yuv420p"] + aac
        case .h265: return head + ["-c:v", "libx265", "-preset", "medium", "-crf", ["22", "27", "32"][q], "-x265-params", "log-level=error", "-tag:v", "hvc1", "-pix_fmt", "yuv420p"] + aac
        default: return head + ["-c:v", "mpeg4", "-vtag", "XVID", "-q:v", ["3", "5", "8"][q], "-c:a", "libmp3lame", "-q:a", ["3", "4", "5"][q]]
        }
    }
}

/// Что сделать: MP4 целиком или кусок с указанного места
struct Job {
    let src: URL, out: URL, from: Double?, sec: Double
    var parts: [URL] = [], lengths: [Double] = [], same = false, size = CGSize(width: 640, height: 480) // склейка: части по порядку
    var keep: [ClosedRange<Double>] = [] // обрезка с вырезанными кусками: что оставить, по порядку
    var info = Info(), old: Info? = nil // old задан, когда меняем сведения в готовом файле
    var copy = false, hevc = false, quality = Quality.high // смена формата без повторного сжатия; hevc: картинка в H.265
    var format: VideoFormat? = nil, replaces: URL? = nil // смена формата; replaces уходит в Корзину после проверки нового файла
    var done: String { (old != nil ? T("Сведения сохранены: ") : format != nil ? T("Формат изменён: ") : T("MP4 готов: ")) + out.lastPathComponent }
    var label: String { (old != nil ? T("Записываю сведения") : format != nil ? T("Меняю формат") : T("Готовлю MP4")) + " «\(out.deletingPathExtension().lastPathComponent)»" }
    /// Аргументы ffmpeg до имени выходного файла. list: файл со списком частей
    func args(_ list: URL) -> [String] {
        if old != nil { return ["-i", src.path, "-map", "0", "-ignore_unknown", "-c", "copy"] }
        if let format { return format.args(src, copy: copy, hevc: hevc, quality: quality) }
        let video = ["-c:v", "libx264", "-preset", "medium", "-crf", "18", "-pix_fmt", "yuv420p", "-c:a", "aac", "-b:a", "160k"]
        if keep.count > 1 {
            // каждый оставляемый кусок открываем отдельно и сшиваем; звук куска подгоняем под его длину, чтобы стыки не копили расхождение
            let each = keep.indices.map { i -> String in
                let d = String(format: "%.3f", keep[i].upperBound - keep[i].lowerBound)
                return "[\(i):v:0]mpdecimate,fps=25,trim=0:\(d),setpts=PTS-STARTPTS[v\(i)];[\(i):a:0]aresample=48000:async=1:first_pts=0,highpass=f=40,apad,atrim=0:\(d),asetpts=PTS-STARTPTS[a\(i)];"
            }.joined()
            return keep.flatMap { ["-ss", String(format: "%.3f", $0.lowerBound), "-t", String(format: "%.3f", $0.upperBound - $0.lowerBound + 0.5), "-i", src.path] }
                + ["-filter_complex", each + keep.indices.map { "[v\($0)][a\($0)]" }.joined() + "concat=n=\(keep.count):v=1:a=1[v][a]", "-map", "[v]", "-map", "[a]"] + video
        }
        if parts.isEmpty {
            // 60 к/с адаптера содержат повторы: оставляем 25 настоящих кадров PAL
            return (from.map { ["-ss", String(format: "%.3f", $0), "-t", String(format: "%.3f", sec)] } ?? [])
                + ["-i", src.path, "-vf", "mpdecimate,fps=25", "-af", "aresample=async=1:first_pts=0,highpass=f=40"] + video
        }
        if same {
            // Картинка без повторного сжатия. Звук каждой части подгоняем под длину её картинки, иначе на каждом стыке набегает по 40 мс
            let each = parts.indices.map { "[\($0 + 1):a:0]aresample=48000:async=1:first_pts=0,apad,atrim=0:\(String(format: "%.6f", lengths[$0])),asetpts=PTS-STARTPTS[a\($0)];" }.joined()
            return ["-f", "concat", "-safe", "0", "-i", list.path] + parts.flatMap { ["-i", $0.path] }
                + ["-filter_complex", each + parts.indices.map { "[a\($0)]" }.joined() + "concat=n=\(parts.count):v=0:a=1[a]", "-map", "0:v:0", "-map", "[a]", "-c:v", "copy", "-c:a", "aac", "-b:a", "160k"]
        }
        let w = Int(size.width) / 2 * 2, h = Int(size.height) / 2 * 2
        let each = parts.indices.map { "[\($0):v:0]scale=\(w):\(h):force_original_aspect_ratio=decrease,pad=\(w):\(h):-1:-1,setsar=1,fps=25,format=yuv420p[v\($0)];[\($0):a:0]aresample=48000:async=1:first_pts=0,aformat=channel_layouts=mono[a\($0)];" }.joined()
        let join = parts.indices.map { "[v\($0)][a\($0)]" }.joined() + "concat=n=\(parts.count):v=1:a=1[v][a]"
        return parts.flatMap { ["-i", $0.path] } + ["-filter_complex", each + join, "-map", "[v]", "-map", "[a]"] + video
    }
}

/// Устройство захвата в списке выбора
struct Source: Identifiable, Equatable { let id: String, name: String; var linked: [String] = [] }
enum Sources {
    /// Картинка: выбранное владельцем, иначе знакомый адаптер, иначе первое внешнее устройство
    static func cam(_ cams: [Source], saved: String?) -> Source? {
        cams.first { $0.id == saved } ?? cams.first { $0.name == "USB2.0 PC CAMERA" } ?? cams.first
    }
    /// Звук сам подбирается только к своему адаптеру: по связи устройств, по знакомой паре или по общему первому слову в названии.
    /// Посторонний USB-звук и встроенный микрофон сами не выбираются
    static func mic(_ mics: [Source], for cam: Source, saved: String?) -> Source? {
        if let m = mics.first(where: { $0.id == saved }) { return m }
        if let m = mics.first(where: { cam.linked.contains($0.id) }) { return m }
        if cam.name == "USB2.0 PC CAMERA", let m = mics.first(where: { $0.name == "USB2.0 MIC" }) { return m }
        let word = cam.name.split(separator: " ").first.map(String.init) ?? ""
        let same = mics.filter { word.count > 2 && $0.name.hasPrefix(word + " ") }
        return same.count == 1 ? same[0] : nil
    }
}

final class Engine: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    static let pcm: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false]
    /// ffmpeg ставится отдельно: Homebrew кладёт его в /opt/homebrew/bin (Apple Silicon) или в /usr/local/bin (Intel), MacPorts в /opt/local/bin
    static func tool(_ n: String) -> String {
        let all = ["/opt/homebrew/bin/", "/usr/local/bin/", "/opt/local/bin/"].map { $0 + n }
        return all.first { FileManager.default.isExecutableFile(atPath: $0) } ?? all[0]
    }
    static var ffmpeg: String { tool("ffmpeg") }
    static var ffprobe: String { tool("ffprobe") }
    static var hasTools: Bool {
        if debug, ProcessInfo.processInfo.environment["VHS_NOFF"] != nil { return false }
        return [ffmpeg, ffprobe].allSatisfy { FileManager.default.isExecutableFile(atPath: $0) }
    }
    /// Длина любого файла, в том числе MKV и AVI, которые система не читает
    static func duration(_ u: URL) -> Double? {
        let p = Process(), pipe = Pipe(); p.executableURL = URL(fileURLWithPath: ffprobe)
        p.arguments = ["-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", u.path]; p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
        return Double(String(data: d, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
    }

    @Published var ready = false
    /// Нет ffmpeg: запись работает, MP4 и работа с готовыми записями ждут установки
    @Published var noTools = !Engine.hasTools
    func checkTools(loud: Bool = false) {
        let no = !Engine.hasTools
        if no != noTools { noTools = no; if !no { say(T("ffmpeg найден, всё готово к работе")) } }
        else if no, loud { say(T("ffmpeg пока не найден"), error: true) }
    }
    func copyInstall() {
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString("brew install ffmpeg", forType: .string)
        say(T("Команда скопирована, вставьте её в Терминал"))
    }
    /// Перед работой с готовыми записями: без ffmpeg говорим, что делать
    private func tools() -> Bool {
        checkTools()
        if noTools { say(T("Сначала установите ffmpeg: в Терминале brew install ffmpeg"), error: true) }
        return !noTools
    }
    // Устройства захвата: что видно, что сейчас в работе
    @Published var cams: [Source] = []
    @Published var mics: [Source] = []
    @Published var camUID = ""
    @Published var micUID = ""
    /// Что отмечено в окне выбора: выбор виден сразу, даже пока адаптер не подключён
    @Published var camMark = ""
    @Published var micMark = ""
    @Published var sourceOpen = false
    private var linkNo = 0 // растёт при каждом переподключении: старый отложенный «готов» не должен сработать
    /// Что мешает записи. Хранится замыканием, чтобы текст менялся вместе с языком
    @Published var issue: () -> String = { T("Ищу адаптер…") }
    var problem: String { issue() }
    @Published var recording = false
    @Published var finishing = false
    @Published var stats = Stats()
    @Published var toast: Toast?
    @Published var name = ""
    /// Папка по умолчанию: «Фильмы › Кассеты» в домашней папке
    static let defaultFolder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies").appendingPathComponent(T("Кассеты"))
    @Published var folder = Engine.defaultFolder
    // Автостоп: 0 выключен, больше нуля готовое время в секундах, меньше нуля своё время из двух полей
    @Published var stopChoice = store.double(forKey: "stop.choice") { didSet { store.set(stopChoice, forKey: "stop.choice") } }
    @Published var stopHours = store.string(forKey: "stop.hours") ?? "1" { didSet { store.set(stopHours, forKey: "stop.hours") } }
    @Published var stopMinutes = store.string(forKey: "stop.minutes") ?? "30" { didSet { store.set(stopMinutes, forKey: "stop.minutes") } }
    var stopAfter: Double {
        guard stopChoice < 0 else { return stopChoice }
        let n = { (t: String) in max(Double(t.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")) ?? 0, 0) }
        return min(n(stopHours) * 3600 + n(stopMinutes) * 60, 24 * 3600)
    }
    @Published var makeMP4 = true
    @Published var gain = 26.0 { didSet { applyGain() } }
    @Published var volume = 0.7 { didSet { let v = Float(volume); sessionQ.async { self.speaker.volume = v } } }
    @Published var converting: (name: String, part: Double)?
    @Published var freeGB = 0.0
    @Published var lastFile: URL?
    @Published var closing = false
    @Published var trim: TrimModel?
    @Published var merge: MergeModel?
    @Published var editor: InfoEditor?
    @Published var formatter: FormatModel?
    @Published var pick: PickModel?   // выбор записи перед обрезкой
    @Published var naming: NameAsk?   // вопрос о названии нового файла
    var screenOpen: Bool { trim != nil || merge != nil || editor != nil || formatter != nil || pick != nil }
    /// Вопрос перед тем, как бросить несохранённую работу
    struct Leave { let title: String, text: String, button: String, go: () -> Void }
    @Published var leaving: Leave?
    @Published var lang = Lang.current {
        didSet {
            let auto = !recording && name == freeName() // название по умолчанию переводим вместе с интерфейсом
            Lang.current = lang; if !debug { store.set(lang.rawValue, forKey: "lang") }
            if auto { name = freeName() }
            onLang?()
        }
    }
    var onLang: (() -> Void)?
    /// Несохранённая работа на открытом экране: что пропадёт, если его закрыть
    var unsaved: (title: String, text: String)? {
        if let t = trim, !t.marks.isEmpty {
            return (T("Обрезка ещё не сохранена"), T("Разрезы на записи «\(t.file.deletingPathExtension().lastPathComponent)» пропадут") + (t.saved.isEmpty ? "" : T(". Куски, сохранённые отдельными видео, останутся")))
        }
        if let ed = editor, ed.changed { return (T("Сведения ещё не сохранены"), T("Изменения в сведениях о записи «\(ed.file.deletingPathExtension().lastPathComponent)» пропадут")) }
        if let m = merge, m.chosen.count > 1 { return (T("Склейка ещё не сохранена"), T("Выбранные записи и их порядок пропадут")) }
        return nil
    }
    /// Уйти с экрана; если на нём несохранённая работа, сначала спросить
    func leave(_ button: String = T("Закрыть без сохранения"), _ go: @escaping () -> Void) {
        guard let u = unsaved else { return go() }
        trim?.pause(); editor?.pause()
        leaving = Leave(title: u.title, text: u.text, button: button, go: go)
    }
    func confirmLeave() { let l = leaving; leaving = nil; l?.go() }
    var waiting: Int { queue.count }
    /// Предлагаем название и ждём, пока его примут или поправят
    func askName(_ title: String, _ suggested: URL, _ action: @escaping (URL) -> Void) {
        naming = NameAsk(title: title, dir: suggested.deletingLastPathComponent(), ext: suggested.pathExtension, name: suggested.deletingPathExtension().lastPathComponent, action: action)
    }
    /// Возвращает текст ошибки или nil, если название принято или вопроса нет
    @discardableResult func confirmName() -> String? {
        guard let a = naming else { return nil }
        var n = clean(a.name)
        if n.lowercased().hasSuffix("." + a.ext) { n = String(n.dropLast(a.ext.count + 1)) }
        let out = a.dir.appendingPathComponent(n + "." + a.ext)
        if n.isEmpty || n.hasPrefix(".") { a.problem = T("Введите название") }
        else if FileManager.default.fileExists(atPath: out.path) || busyNames.contains(out.path) { a.problem = T("Файл «\(out.lastPathComponent)» уже есть, выберите другое название") }
        else { naming = nil; a.action(out); return nil }
        return a.problem
    }
    func chooseFolder() {
        guard !recording else { return }
        let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true; p.directoryURL = folder; p.prompt = T("Выбрать"); p.message = T("Папка, куда сохраняются записи")
        if p.runModal() == .OK, let u = p.url { folder = u; store.set(u.path, forKey: "folder"); refreshSpace() }
    }
    func showFiles() { if let f = lastFile { NSWorkspace.shared.activateFileViewerSelecting([f]) } else { NSWorkspace.shared.open(folder) } }
    @Published var infoOpen = false
    let form = InfoForm() // сведения для текущей или следующей записи
    @Published var pending: [URL] = []

    let session = AVCaptureSession()
    private let q = DispatchQueue(label: "capture", qos: .userInteractive)
    private let sessionQ = DispatchQueue(label: "session")
    private let speaker = AVCaptureAudioPreviewOutput()
    // только на очереди q
    private var take: Take?, clock: CMClock?, shift = 0.0, lags: [(at: Double, lag: Double)] = [], peak = 0, signal = Signal.waiting, frameNo = 0
    // только на главной очереди
    private var timer: Timer?, tickNo = 0, awake: NSObjectProtocol?, queue: [Job] = [], jobNow: Job?, ff: Process?, mp4Start = Date()
    private(set) var force = false
    private var finderWarned = false

    override init() {
        super.init()
        var lost: URL?
        if let d = ProcessInfo.processInfo.environment["VHS_SELFTEST"] { folder = URL(fileURLWithPath: d) }
        else if let saved = store.string(forKey: "folder") {
            // выбранная папка запоминается; если её диск не подключён, пишем в папку по умолчанию и говорим об этом
            var dir: ObjCBool = false
            if FileManager.default.fileExists(atPath: saved, isDirectory: &dir), dir.boolValue { folder = URL(fileURLWithPath: saved) } else { lost = URL(fileURLWithPath: saved) }
        }
        if folder == Engine.defaultFolder {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if !debug, lost == nil { store.set(folder.path, forKey: "folder") } // чтобы папка не менялась вместе с языком
        }
        if let lost { DispatchQueue.main.async { self.say(T("Папка «\(placeText(lost))» недоступна, записи пойдут в «\(placeText(self.folder))»"), error: true) } }
        name = freeName(); refreshSpace()
        let nc = NotificationCenter.default
        nc.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: nil, queue: .main) { [weak self] n in
            guard let self, let d = n.object as? AVCaptureDevice, d.uniqueID == self.camUID || d.uniqueID == self.micUID else { return }
            self.linkNo += 1; self.ready = false; self.issue = { T("Адаптер отключён, подключите его снова") }; self.rescan()
            if self.recording { self.stop(T("Адаптер отключился, запись остановлена и сохранена"), error: true) }
        }
        nc.addObserver(forName: AVCaptureDevice.wasConnectedNotification, object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { if self?.ready == false { self?.connect() } else { self?.rescan() } }
        }
        nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in self?.checkTools() }
        nc.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: .main) { [weak self] n in
            guard let self else { return }
            let e = (n.userInfo?[AVCaptureSessionErrorKey] as? NSError)?.localizedDescription ?? T("неизвестная ошибка")
            self.ready = false; self.issue = { T("Захват прервался: \(e)") }
            if self.recording { self.stop(T("Захват прервался, запись остановлена и сохранена"), error: true) }
        }
        timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer!, forMode: .common)
        AVCaptureDevice.requestAccess(for: .video) { v in
            AVCaptureDevice.requestAccess(for: .audio) { a in
                DispatchQueue.main.async {
                    if v && a { self.connect() } else {
                        self.issue = { T("Нет доступа к \(v ? T("микрофону") : T("камере")): включите «Кассеты» в Системных настройках → Конфиденциальность и безопасность") }
                    }
                }
            }
        }
    }

    // MARK: подключение
    /// Картинку берём только у внешних устройств: встроенная камера кассету не покажет.
    /// Камера iPhone тоже числится внешней, её убираем: иначе приложение само включило бы телефон
    private static func devices() -> (cams: [AVCaptureDevice], mics: [AVCaptureDevice]) {
        var seen = Set<String>()
        let all = AVCaptureDevice.DiscoverySession(deviceTypes: [.external, .microphone], mediaType: nil, position: .unspecified).devices.filter { seen.insert($0.uniqueID).inserted }
        return (all.filter { $0.hasMediaType(.video) && !$0.isContinuityCamera }, all.filter { $0.hasMediaType(.audio) && !$0.hasMediaType(.video) })
    }
    private static func lists(_ d: (cams: [AVCaptureDevice], mics: [AVCaptureDevice])) -> (cams: [Source], mics: [Source]) {
        (d.cams.map { c in Source(id: c.uniqueID, name: c.localizedName, linked: c.linkedDevices.map(\.uniqueID)) }, d.mics.map { Source(id: $0.uniqueID, name: $0.localizedName) })
    }
    /// Обновить списки в окне выбора, не трогая идущий захват
    func rescan() { sessionQ.async { let l = Engine.lists(Engine.devices()); DispatchQueue.main.async { self.show(l) } } }
    /// Списки и отметки в окне выбора: отмечено то, что будет записываться при нынешнем выборе
    private func show(_ l: (cams: [Source], mics: [Source])) {
        let cam = Sources.cam(l.cams, saved: store.string(forKey: "cam")), saved = store.string(forKey: "mic")
        cams = l.cams; mics = l.mics; camMark = cam?.id ?? ""
        micMark = (cam.flatMap { Sources.mic(l.mics, for: $0, saved: saved) } ?? l.mics.first { $0.id == saved })?.id ?? ""
    }
    func openSource() { guard !recording, !finishing else { return }; rescan(); sourceOpen = true }
    func pick(cam id: String) {
        guard !recording, !finishing, id != camMark else { return }
        store.set(id, forKey: "cam"); store.removeObject(forKey: "mic") // звук к новому устройству подбирается заново
        camMark = id; micMark = ""; relink()
    }
    func pick(mic id: String) {
        guard !recording, !finishing, id != micMark else { return }
        store.set(id, forKey: "mic"); micMark = id; relink()
    }
    /// Только для снимков в README: вид «адаптер подключён, кассета ещё не играет» без самого адаптера
    func stageIdle() { guard debug else { return }; linkNo += 1; ready = true; issue = { "" }; q.async { self.signal = .blue } }
    private func relink() { linkNo += 1; ready = false; issue = { T("Переключаю устройство…") }; connect() }
    func connect() {
        sessionQ.async { [self] in
            let found = Engine.devices(), l = Engine.lists(found)
            let camS = Sources.cam(l.cams, saved: store.string(forKey: "cam"))
            let micS = camS.flatMap { Sources.mic(l.mics, for: $0, saved: store.string(forKey: "mic")) }
            DispatchQueue.main.async { self.show(l) }
            guard let cam = found.cams.first(where: { $0.uniqueID == camS?.id }) else {
                DispatchQueue.main.async { self.ready = false; self.issue = { T("Адаптер не найден, подключите его по USB") } }; return
            }
            let mic = found.mics.first { $0.uniqueID == micS?.id }
            do {
                session.beginConfiguration()
                session.inputs.forEach(session.removeInput); session.outputs.forEach(session.removeOutput)
                let vo = AVCaptureVideoDataOutput(), ao = AVCaptureAudioDataOutput()
                vo.alwaysDiscardsLateVideoFrames = false
                vo.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
                ao.audioSettings = Engine.pcm
                vo.setSampleBufferDelegate(self, queue: q); ao.setSampleBufferDelegate(self, queue: q)
                defer { session.commitConfiguration() }
                session.addInput(try AVCaptureDeviceInput(device: cam))
                if let mic { session.addInput(try AVCaptureDeviceInput(device: mic)) }
                for o in [vo, ao, speaker] as [AVCaptureOutput] where session.canAddOutput(o) { session.addOutput(o) }
            } catch {
                DispatchQueue.main.async { self.ready = false; self.issue = { T("Адаптер не открылся: \(error.localizedDescription)") } }; return
            }
            if (try? cam.lockForConfiguration()) != nil {
                if let r = cam.activeFormat.videoSupportedFrameRateRanges.max(by: { $0.maxFrameRate < $1.maxFrameRate }) {
                    cam.activeVideoMinFrameDuration = r.minFrameDuration
                }
            }
            session.startRunning(); cam.unlockForConfiguration()
            let clk = session.synchronizationClock
            q.async { self.clock = clk; self.signal = .waiting; self.shift = 0; self.lags = [] }
            DispatchQueue.main.async {
                self.linkNo += 1; let no = self.linkNo
                self.camUID = cam.uniqueID; self.micUID = mic?.uniqueID ?? ""
                // чужой микрофон молча записал бы комнату вместо кассеты, поэтому без звука адаптера запись не разрешаем
                guard mic != nil else { self.ready = false; self.issue = { T("Выберите, откуда брать звук") }; return }
                self.issue = { clk == nil ? T("Захват не запустился") : T("Настраиваю звук…") }
                // запись разрешаем, когда заминка адаптера уже позади и сдвиг измерен
                if clk != nil { DispatchQueue.main.asyncAfter(deadline: .now() + 4) { if self.linkNo == no, self.session.isRunning { self.ready = true; self.issue = { "" } } } }
                self.volume = self.volume; self.applyGain()
            }
        }
    }
    private func applyGain() {
        guard !micUID.isEmpty else { return }
        var g = Float32(gain), uid = micUID as CFString, id = AudioObjectID(0), n = UInt32(4)
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
        let e = withUnsafeMutablePointer(to: &uid) { AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, UInt32(MemoryLayout<CFString>.size), $0, &n, &id) }
        var v = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeDecibels, mScope: kAudioDevicePropertyScopeInput, mElement: 1)
        if e != noErr || id == 0 || AudioObjectSetPropertyData(id, &v, 0, nil, 4, &g) != noErr { say(T("Усиление звука не выставилось"), error: true) }
    }

    // MARK: поток кадров
    func captureOutput(_ o: AVCaptureOutput, didOutput b: CMSampleBuffer, from c: AVCaptureConnection) {
        guard let clock else { return }
        let t = CMSampleBufferGetPresentationTimeStamp(b)
        if abs((CMClockGetTime(clock) - t).seconds) > 2 { return } // адаптер при включении отдаёт кадр со старой меткой
        if o is AVCaptureVideoDataOutput {
            frameNo += 1
            if frameNo % 6 == 0, let p = CMSampleBufferGetImageBuffer(b) { look(p) }
            take?.video(b, t)
        } else {
            var len = 0; var p: UnsafeMutablePointer<CChar>?
            if let d = CMSampleBufferGetDataBuffer(b),
               CMBlockBufferGetDataPointer(d, atOffset: 0, lengthAtOffsetOut: &len, totalLengthOut: nil, dataPointerOut: &p) == noErr, let p {
                p.withMemoryRebound(to: Int16.self, capacity: len / 2) { s in for i in 0..<(len / 2) { peak = max(peak, abs(Int(s[i]))) } }
            }
            fixShift(CMClockGetTime(clock).seconds, t.seconds + Double(CMSampleBufferGetNumSamples(b)) / 48000)
            guard let take else { return }
            if shift == 0 { return take.audio(b, t) }
            var tm = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48000), presentationTimeStamp: t + CMTime(seconds: shift, preferredTimescale: 48000), decodeTimeStamp: .invalid)
            var moved: CMSampleBuffer?
            if CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: b, sampleTimingEntryCount: 1, sampleTimingArray: &tm, sampleBufferOut: &moved) == noErr, let moved {
                take.audio(moved, tm.presentationTimeStamp)
            } else { take.lost += 1 }
        }
    }
    /// Адаптер через секунду-две после включения один раз замолкает на 0,8 с, а macOS считает звук непрерывным
    /// и ставит ему слишком ранние метки. Настоящий сдвиг виден по тому, насколько позже меток приходят данные.
    /// Берём минимум за полторы секунды: разовая заминка компьютера его не меняет
    private func fixShift(_ now: Double, _ end: Double) {
        lags.append((now, now - end)); lags.removeAll { now - $0.at > 1.5 }
        guard lags.count > 3, now - lags[0].at > 1.2, let m = lags.map(\.lag).min() else { return }
        let real = m < 0.05 ? 0 : m
        if abs(real - shift) > 0.03 { shift = real; if debug { print("сдвиг звука →", real, "буферов за 1,5 с:", lags.count) } }
    }
    var audioShift: Double { q.sync { shift } }
    func captureOutput(_ o: AVCaptureOutput, didDrop b: CMSampleBuffer, from c: AVCaptureConnection) { take?.lost += 1 }
    /// Ровный синий кадр без шума адаптер рисует сам, когда видеосигнала нет
    private func look(_ p: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(p, .readOnly); defer { CVPixelBufferUnlockBaseAddress(p, .readOnly) }
        guard CVPixelBufferGetPlaneCount(p) == 2, let y = CVPixelBufferGetBaseAddressOfPlane(p, 0)?.assumingMemoryBound(to: UInt8.self),
              let uv = CVPixelBufferGetBaseAddressOfPlane(p, 1)?.assumingMemoryBound(to: UInt8.self) else { return }
        let ys = CVPixelBufferGetBytesPerRowOfPlane(p, 0), us = CVPixelBufferGetBytesPerRowOfPlane(p, 1)
        let w = CVPixelBufferGetWidth(p), h = CVPixelBufferGetHeight(p)
        var lo = 255, hi = 0, u = 0, n = 0
        for r in stride(from: 20, to: h - 20, by: 20) { for c in stride(from: 20, to: w - 20, by: 20) {
            let v = Int(y[r * ys + c]); lo = min(lo, v); hi = max(hi, v); u += Int(uv[(r / 2) * us + (c / 2) * 2]); n += 1 } }
        signal = hi - lo < 6 && u / max(n, 1) > 200 ? .blue : .ok
    }

    // MARK: запись
    private func file(_ n: String, _ ext: String) -> URL { folder.appendingPathComponent(n + "." + ext) }
    private func taken(_ n: String) -> Bool { ["mov", "mp4"].contains { FileManager.default.fileExists(atPath: file(n, $0).path) } }
    private func freeName() -> String { var i = 1; while taken(T("Кассета \(i)")) { i += 1 }; return T("Кассета \(i)") }
    func start() {
        guard ready, !recording, !finishing else { return }
        let n = clean(name)
        if n.isEmpty || n.hasPrefix(".") { return say(T("Введите название кассеты"), error: true) }
        var dir: ObjCBool = false
        if !FileManager.default.fileExists(atPath: folder.path, isDirectory: &dir) || !dir.boolValue { return say(T("Папка недоступна, проверьте диск или выберите другую"), error: true) }
        if taken(n) { return say(T("Файл «\(n)» уже есть, выберите другое название"), error: true) }
        refreshSpace()
        if freeGB < 5 { return say(T("На диске меньше 5 ГБ, освободите место"), error: true) }
        do {
            let t = try Take(file(n, "mov"))
            q.async { self.take = t }
            recording = true; stats = Stats(); toast = nil
            awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: T("Запись кассеты"))
        } catch { say(T("Файл не создаётся: \(error.localizedDescription)"), error: true) }
    }
    func stop(_ why: String? = nil, error: Bool = false) {
        guard recording, !finishing else { return }
        finishing = true
        q.async { [self] in
            guard let t = take else { return }
            take = nil
            guard t.start != nil, t.writer.status == .writing else {
                let e = t.writer.error?.localizedDescription ?? T("от адаптера не пришло ни одного кадра")
                if t.start == nil { t.writer.cancelWriting() }
                DispatchQueue.main.async { self.done(nil, T("Запись не сохранилась: \(e)"), true) }; return
            }
            t.vIn.markAsFinished(); t.aIn.markAsFinished()
            t.writer.finishWriting {
                let ok = t.writer.status == .completed, e = t.writer.error?.localizedDescription ?? "?"
                DispatchQueue.main.async { ok ? self.done(t.url, why ?? T("Сохранено: \(t.url.lastPathComponent)"), error) : self.done(nil, T("Файл не закрылся: \(e)"), true) }
            }
        }
    }
    private func done(_ url: URL?, _ text: String, _ error: Bool) {
        recording = false; finishing = false
        if let a = awake { ProcessInfo.processInfo.endActivity(a); awake = nil }
        say(text, error: error); name = freeName(); refreshSpace()
        if let url {
            let i = form.final(); form.reset(); infoOpen = false; Memory.add(i)
            if i.filled > 0, let d = try? JSONEncoder().encode(i) { store.set(d, forKey: "info:" + url.path) } // до готовности MP4
            lastFile = url; if makeMP4 { queue.append(whole(url, stats.elapsed)); convertNext() } }
        quitIfIdle()
    }
    private func tick() {
        tickNo += 1
        if tickNo % 50 == 0 { refreshSpace() }
        q.async { [self] in
            var s = Stats(); s.signal = signal
            s.peak = 20 * log10(Double(max(peak, 1)) / 32768); peak = 0
            var failed: String?
            if let t = take { s.elapsed = t.elapsed; s.lost = t.lost; s.gaps = t.gaps
                if t.writer.status == .failed { failed = t.writer.error?.localizedDescription ?? "?" } }
            let live = take != nil
            DispatchQueue.main.async {
                s.peak = max(s.peak, self.stats.peak - 2.5) // плавный спад индикатора
                if !live { s.elapsed = self.stats.elapsed; s.lost = self.stats.lost; s.gaps = self.stats.gaps }
                self.stats = s
                guard self.recording, !self.finishing, live else { return }
                if let failed { self.stop(T("Запись прервалась: \(failed)"), error: true) }
                else if self.stopAfter > 0, s.elapsed >= self.stopAfter { self.stop(T("Время вышло, запись сохранена")) }
                else if self.freeGB < 1 { self.stop(T("Место на диске закончилось, запись сохранена"), error: true) }
            }
        }
    }
    func refreshSpace() {
        let v = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityKey])
        freeGB = Double(v?.volumeAvailableCapacity ?? 0) / 1e9
        let all = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
        pending = recording || busy ? [] : all.filter { m in m.pathExtension == "mov" && !["mp4", "mkv", "avi"].contains { FileManager.default.fileExists(atPath: m.deletingPathExtension().appendingPathExtension($0).path) } }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
    func say(_ s: String, error: Bool = false) {
        let t = Toast(text: s, error: error); toast = t
        DispatchQueue.main.asyncAfter(deadline: .now() + (error ? 15 : 6)) { if self.toast?.id == t.id { self.toast = nil } }
    }

    // MARK: MP4
    var busy: Bool { converting != nil }
    var idle: Bool { !recording && !finishing && !busy }
    var left: String { // остаток по средней скорости
        guard let c = converting, c.part > 0.03 else { return T("считаю время") }
        let s = Date().timeIntervalSince(mp4Start) * (1 - c.part) / c.part
        return s < 60 ? T("осталось меньше минуты") : T("осталось около \(Int((s / 60).rounded(.up))) мин")
    }
    private func whole(_ u: URL, _ sec: Double) -> Job {
        let i = store.data(forKey: "info:" + u.path).flatMap { try? JSONDecoder().decode(Info.self, from: $0) } ?? Info()
        return Job(src: u, out: u.deletingPathExtension().appendingPathExtension("mp4"), from: nil, sec: sec, info: i)
    }
    // Сведения о готовых записях
    func openInfo() {
        guard !recording, !finishing else { return }
        guard tools() else { return }
        let ready = readyFiles()
        guard !ready.isEmpty else { return say(T("В папке пока нет готовых записей"), error: true) }
        toast = nil; editor = InfoEditor(ready, volume: Float(volume))
        sessionQ.async { self.speaker.volume = 0 } // чтобы магнитофон не мешал слушать запись
    }
    func closeInfo() { editor?.stop(); editor = nil; volume = volume; Media.clearView() }
    func saveInfo() {
        guard let ed = editor else { return }
        let new = ed.form.final(), old = Info.read(ed.file)
        guard new.filled > 0 || old.filled > 0 else { return say(T("Заполните хотя бы одно поле")) }
        guard !busyNames.contains(ed.file.path), !jobs.contains(where: { $0.replaces == ed.file }) else { return say(T("Этот файл уже обрабатывается, подождите"), error: true) }
        refreshSpace()
        if freeGB < Double((try? ed.file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) / 1e9 + 1 { return say(T("На диске не хватает места"), error: true) }
        Memory.add(new); ed.base = new
        queue.append(Job(src: ed.file, out: ed.file, from: nil, sec: Media.whole(ed.file).length, info: new, old: old)); convertNext()
    }
    /// Показываем сведения там, где их видит Finder: теги, дата, поиск и поле «Комментарии»
    private func showInFinder(_ u: URL, old: Info, new: Info) {
        Info.mark(u, old: old, new: new); Info.spotlight(u, new)
        guard new.filled > 0 || old.filled > 0 else { return }
        if debug { print("комментарий Finder:", new.comment.replacingOccurrences(of: "\n", with: " | ")); return }
        // поле «Комментарии» заполняет только сам Finder, поэтому просим его
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", "on run argv", "-e", "tell application \"Finder\" to set comment of ((POSIX file (item 1 of argv)) as alias) to (item 2 of argv)", "-e", "end run", u.path, new.comment]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        p.terminationHandler = { p in
            guard p.terminationStatus != 0 else { return }
            DispatchQueue.main.async {
                if self.finderWarned { return }
                self.finderWarned = true
                self.say(T("Комментарий в свойствах Finder не записан. Разрешите «Кассетам» управлять Finder: Системные настройки → Конфиденциальность и безопасность → Автоматизация"), error: true)
            }
        }
        try? p.run()
    }
    // Смена формата
    func openFormat() {
        guard !recording, !finishing else { return }
        guard tools() else { return }
        let ready = readyFiles()
        guard !ready.isEmpty else { return say(T("В папке пока нет готовых записей"), error: true) }
        toast = nil; formatter = FormatModel(ready)
    }
    private var jobs: [Job] { queue + [jobNow].compactMap { $0 } }
    /// Возвращает текст ошибки или nil, если работа поставлена в очередь
    func startFormat() -> String? {
        guard let m = formatter else { return nil }
        let f = m.format, q = m.quality, file = m.file, dir = file.deletingLastPathComponent(), fm = FileManager.default, was = m.facts
        if m.off(f) { return T("Запись уже в этом формате") }
        if jobs.contains(where: { $0.replaces == file || $0.out == file }) || (m.replace && jobs.contains { $0.src == file }) { return T("Эта запись уже обрабатывается, подождите") }
        let sec = was.length
        guard sec > 0 else { return T("Файл не читается") }
        refreshSpace()
        if freeGB < Double(was.bytes) / 1e9 * 2.2 + 1 { return T("На диске не хватает места") }
        let copy = m.copies(f), full = file.deletingPathExtension().lastPathComponent
        var out = dir.appendingPathComponent(full + "." + f.ext)
        if m.replace {
            if out != file, fm.fileExists(atPath: out.path) || busyNames.contains(out.path) { return T("Файл «\(out.lastPathComponent)» уже есть") }
        } else {
            var name = full
            for s in Quality.allCases.map(\.suffix) + [" H.264", " H.265"] where !s.isEmpty && name.hasSuffix(s) { name = String(name.dropLast(s.count)) }
            // сначала то же имя с новым расширением или пометкой качества, потом с пометкой формата
            let mark = copy ? "" : q.suffix, long = name + (f == m.current ? "" : f.suffix) + mark
            let tries = (f.ext != was.ext || f == m.current ? [name + mark] : []) + [long] + (2...99).map { long + " \($0)" }
            func free(_ n: String) -> Bool { let u = dir.appendingPathComponent(n + "." + f.ext); return !fm.fileExists(atPath: u.path) && !busyNames.contains(u.path) }
            out = dir.appendingPathComponent((tries.first(where: free) ?? name + " " + UUID().uuidString) + "." + f.ext)
        }
        let src = m.source(f), info = Info.read(file), hevc = was.video == "hevc", old = m.replace ? file : nil
        let go = { (out: URL) in
            self.queue.append(Job(src: src, out: out, from: nil, sec: sec, info: info, copy: copy, hevc: hevc, quality: q, format: f, replaces: old))
            self.say(T("Меняю формат, новый файл: «\(out.lastPathComponent)»")); self.convertNext()
        }
        if m.replace { go(out) } else { askName(T("Название копии"), out, go) }
        return nil
    }
    /// В Корзину, чтобы ошибку можно было исправить
    private static func toTrash(_ u: URL) -> Bool {
        if debug { // при самопроверке настоящую Корзину не трогаем
            let d = u.deletingLastPathComponent().appendingPathComponent(".trash-test"); try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
            return (try? FileManager.default.moveItem(at: u, to: d.appendingPathComponent(u.lastPathComponent))) != nil
        }
        return (try? FileManager.default.trashItem(at: u, resultingItemURL: nil)) != nil
    }
    private func readyFiles() -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? [])
            .filter(Media.ready)
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }
    // Обрезка
    /// Сначала спрашиваем, какую запись резать
    func openTrim() {
        guard !recording, !finishing else { return }
        guard tools() else { return }
        toast = nil; pick = PickModel(newest(in: folder))
    }
    private func newest(in dir: URL) -> [URL] {
        let all = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey], options: .skipsHiddenFiles)) ?? []
        func date(_ u: URL) -> Date { (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast }
        return all.filter(Media.ready).sorted { date($0) > date($1) }
    }
    func startTrim(_ u: URL) {
        var list = newest(in: u.deletingLastPathComponent())
        if !list.contains(where: { $0.path == u.path }) { list.insert(u, at: 0) }
        pick = nil; toast = nil; trim = TrimModel(list, file: list.first { $0.path == u.path }, volume: Float(volume))
        sessionQ.async { self.speaker.volume = 0 } // чтобы магнитофон не мешал слушать запись
    }
    /// Запись из любой другой папки
    func openOther() {
        let p = NSOpenPanel(); p.canChooseFiles = true; p.canChooseDirectories = false; p.allowedFileTypes = ["mp4", "m4v", "mov", "mkv", "avi"]
        p.directoryURL = folder; p.prompt = T("Обрезать"); p.message = T("Выберите видео, которое нужно обрезать")
        if p.runModal() == .OK, let u = p.url { startTrim(u) }
    }
    func closeTrim() { trim?.stop(); trim = nil; volume = volume; Media.clearView() }
    // Склейка
    func openMerge() {
        guard !recording, !finishing else { return }
        guard tools() else { return }
        let ready = readyFiles()
        guard ready.count > 1 else { return say(T("Для склейки нужны хотя бы две готовые записи в папке"), error: true) }
        var i = 1; while taken(T("Склейка \(i)")) || busyNames.contains(file(T("Склейка \(i)"), "mp4").path) { i += 1 }
        toast = nil; merge = MergeModel(ready, name: T("Склейка \(i)"))
    }
    /// Возвращает текст ошибки или nil, если склейка началась
    func saveMerge() -> String? {
        guard let m = merge, m.chosen.count > 1 else { return T("Выберите хотя бы две записи") }
        let n = clean(m.name)
        if n.isEmpty || n.hasPrefix(".") { return T("Введите название") }
        let out = file(n, "mp4")
        if taken(n) || busyNames.contains(out.path) { return T("Файл «\(n)» уже есть, выберите другое название") }
        let info = m.chosen.map(ClipInfo.init)
        if let bad = info.first(where: { !$0.ok }) { return T("«\(bad.url.lastPathComponent)» не подходит: нужны и видео, и звук") }
        refreshSpace()
        if freeGB < Double(info.map(\.bytes).reduce(0, +)) / 1e9 * 1.3 + 1 { return T("На диске не хватает места") }
        let same = info.allSatisfy { $0.key == info[0].key }
        queue.append(Job(src: m.chosen[0], out: out, from: nil, sec: info.map(\.length).reduce(0, +), parts: m.chosen, lengths: info.map(\.video), same: same, size: info[0].size, info: Info.join(m.chosen.map(Info.read))))
        merge = nil; say(T("Склеиваю записи: \(info.count), файл «\(out.lastPathComponent)»")); convertNext()
        return nil
    }
    private var busyNames: Set<String> { Set((queue + [jobNow].compactMap { $0 }).map(\.out.path)) }
    private func clean(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-") }
    func saveTrim() {
        guard let t = trim, t.left >= 1 else { return }
        let keep = t.kept, file = t.file, left = t.left
        let base = file.deletingPathExtension(), mov = base.appendingPathExtension("mov")
        var i = 1, out: URL
        repeat {
            out = base.deletingLastPathComponent().appendingPathComponent(base.lastPathComponent + (i == 1 ? T(" обрезано") : T(" обрезано \(i)")) + ".mp4"); i += 1
        } while FileManager.default.fileExists(atPath: out.path) || busyNames.contains(out.path)
        askName(T("Название обрезанной записи"), out) { out in
            // режем из исходной записи, если она есть: так качество не падает от второго сжатия
            let src = FileManager.default.fileExists(atPath: mov.path) ? mov : file
            self.queue.append(Job(src: src, out: out, from: keep[0].lowerBound, sec: left, keep: keep.count > 1 ? keep : [], info: Info.read(file)))
            self.closeTrim(); self.say(T("Сохраняю \(clockText(left)) в «\(out.lastPathComponent)»")); self.convertNext()
        }
    }
    /// Кусок под белой линией сохраняем отдельным видео; обрезка остаётся открытой
    func savePiece() {
        guard let t = trim, t.gone.count > 1 else { return }
        let i = t.current, p = t.piece(i), len = p.upperBound - p.lowerBound, file = t.file
        guard len >= 0.2 else { return }
        t.pause()
        let base = file.deletingPathExtension(), mov = base.appendingPathExtension("mov")
        var n = 1, out: URL
        repeat {
            out = base.deletingLastPathComponent().appendingPathComponent(base.lastPathComponent + T(" кусок \(n).mp4")); n += 1
        } while FileManager.default.fileExists(atPath: out.path) || busyNames.contains(out.path)
        askName(T("Название отдельного видео"), out) { out in
            guard self.trim === t, t.file == file else { return }
            let src = FileManager.default.fileExists(atPath: mov.path) ? mov : file
            self.queue.append(Job(src: src, out: out, from: p.lowerBound, sec: len, info: Info.read(file)))
            t.saved.append(p); self.say(T("Сохраняю кусок \(spanText(len)) в «\(out.lastPathComponent)»")); self.convertNext()
        }
    }
    func makePending() {
        queue += pending.map { whole($0, AVURLAsset(url: $0).duration.seconds) }; pending = []; convertNext()
    }
    /// Можно ли выйти прямо сейчас. Если нет, доделываем работу и выходим сами
    func mayQuit() -> Bool {
        if force { return true }
        if leaving != nil { return false } // вопрос уже на экране
        if unsaved != nil {
            leave { self.closeTrim(); self.closeInfo(); self.merge = nil; NSApp.terminate(nil) }
            return false
        }
        if idle { return true }
        closing = true
        if recording { stop() }
        return false
    }
    func quitNow() {
        guard !recording, !finishing else { return }
        force = true; queue = []
        if let f = ff, f.isRunning, let part = f.arguments?.last { f.terminate(); f.waitUntilExit(); try? FileManager.default.removeItem(atPath: part) }
        NSApp.terminate(nil)
    }
    private func quitIfIdle() { if closing, idle, queue.isEmpty { NSApp.terminate(nil) } }
    private func convertNext() {
        guard converting == nil, !queue.isEmpty else { return }
        let job = queue.removeFirst(), src = job.src, out = job.out, base = out.deletingPathExtension(), ext = out.pathExtension
        let part = out.deletingLastPathComponent().appendingPathComponent(base.lastPathComponent + ".part." + ext)
        guard FileManager.default.isExecutableFile(atPath: Engine.ffmpeg) else { return say(T("Не найден ffmpeg, работа не выполнена"), error: true) }
        let total = max(job.sec, 1), p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: Engine.ffmpeg); p.qualityOfService = .utility
        let list = FileManager.default.temporaryDirectory.appendingPathComponent("kassety-\(UUID().uuidString).txt")
        if job.same, !job.parts.isEmpty {
            let text = zip(job.parts, job.lengths).map { "file '" + $0.path.replacingOccurrences(of: "'", with: "'\\''") + "'\nduration " + String(format: "%.6f", $1) + "\n" }.joined()
            do { try text.write(to: list, atomically: true, encoding: .utf8) } catch { say(T("Склейка не началась: \(error.localizedDescription)"), error: true); return convertNext() }
        }
        var a = ["-v", "error", "-nostdin", "-y", "-progress", "pipe:1"]
        a += job.args(list); a += job.info.args(base.lastPathComponent, ext)
        if ext == "mp4" { a += ["-movflags", "+faststart"] }
        p.arguments = a + [part.path]
        p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
        converting = (job.label, 0); ff = p; jobNow = job; mp4Start = Date()
        pipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            guard let l = String(data: d, encoding: .utf8)?.split(separator: "\n").last(where: { $0.hasPrefix("out_time_us=") }),
                  let us = Double(l.dropFirst(12)) else { return }
            DispatchQueue.main.async { if self.converting != nil { self.converting?.part = min(us / 1e6 / total, 1) } }
        }
        p.terminationHandler = { p in
            var ok = p.terminationStatus == 0, note = "", keepPart = false
            if ok, job.old != nil { // подменяем готовый файл, только убедившись, что копия полная
                let new = Media.whole(part), was = Media.whole(out)
                ok = abs(new.length - was.length) < 0.1 && new.tracks == was.tracks
                    && (try? FileManager.default.replaceItemAt(out, withItemAt: part)) != nil
            } else if ok, let gone = job.replaces { // исходный файл убираем в Корзину, только убедившись, что новый целый
                if let d = Engine.duration(part), abs(d - job.sec) < 2 {
                    if Engine.toTrash(gone) {
                        ok = (try? FileManager.default.moveItem(at: part, to: out)) != nil
                        if !ok { keepPart = true; note = T("Старый файл в Корзине, новый остался под именем «\(part.lastPathComponent)»") }
                    } else { ok = false; note = T("Старый файл не убирается в Корзину, замена отменена") }
                } else { ok = false; note = T("Новый файл не прошёл проверку, старый оставлен") }
            } else if ok { ok = (try? FileManager.default.moveItem(at: part, to: out)) != nil }
            if ok, job.from == nil, job.parts.isEmpty, job.format == nil { store.removeObject(forKey: "info:" + src.path) }
            if !ok, !keepPart { try? FileManager.default.removeItem(at: part) }
            try? FileManager.default.removeItem(at: list)
            DispatchQueue.main.async {
                self.converting = nil; self.ff = nil; self.jobNow = nil
                if ok { self.showInFinder(out, old: job.old ?? Info(), new: job.info); self.lastFile = out; self.say(job.done) }
                else { self.say(note.isEmpty ? T("Не получилось, исходные записи целы") : note, error: true) }
                if let m = self.formatter { let now = self.readyFiles(); if now.isEmpty { self.formatter = nil } else { m.update(now, changed: out) } }
                self.convertNext(); self.refreshSpace(); self.quitIfIdle()
            }
        }
        do { try p.run() } catch { converting = nil; ff = nil; jobNow = nil; say(T("Работа не запустилась: \(error.localizedDescription)"), error: true); quitIfIdle() }
    }
}

// MARK: окно
struct Preview: NSViewRepresentable {
    let session: AVCaptureSession
    final class V: NSView {
        let l: AVCaptureVideoPreviewLayer
        init(_ s: AVCaptureSession) { l = .init(session: s); super.init(frame: .zero); l.videoGravity = .resizeAspect; layer = l; wantsLayer = true }
        required init?(coder: NSCoder) { nil }
    }
    func makeNSView(context: Context) -> V { V(session) }
    func updateNSView(_ v: V, context: Context) {}
}
/// Где лежит папка, цепочкой от диска или домашней папки: «Диск › VHS», «Домашняя папка › Фильмы › VHS»
func placeText(_ u: URL) -> String {
    let fm = FileManager.default, home = fm.homeDirectoryForCurrentUser.standardizedFileURL.path, path = u.standardizedFileURL.path
    var parts = fm.componentsToDisplay(forPath: path) ?? u.pathComponents.filter { $0 != "/" }
    if path == home || path.hasPrefix(home + "/") {
        let inside = path == home ? 0 : path.dropFirst(home.count + 1).split(separator: "/").count
        parts = [T("Домашняя папка")] + parts.suffix(inside)
    }
    return parts.joined(separator: " › ")
}
func clockText(_ s: Double) -> String { let i = Int(s); return String(format: "%d:%02d:%02d", i / 3600, i / 60 % 60, i % 60) }

struct Meter: View {
    let peak: Double
    private var part: Double { min(max((peak + 50) / 50, 0), 1) }
    private var note: (String, Color) {
        peak > -1.5 ? (T("Слишком громко, убавьте усиление"), .red) : peak < -30 ? (T("Почти тишина"), .secondary) : (T("Уровень хороший"), .green)
    }
    var body: some View {
        HStack(spacing: 12) {
            Label(T("Звук"), systemImage: "waveform").frame(width: 76, alignment: .leading)
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.12))
                    LinearGradient(stops: [.init(color: .green, location: 0), .init(color: .green, location: 0.7), .init(color: .yellow, location: 0.88), .init(color: .red, location: 1)],
                                   startPoint: .leading, endPoint: .trailing)
                        .mask(alignment: .leading) { Capsule().frame(width: g.size.width * part) }
                }
            }.frame(height: 10)
            Text(note.0).font(.callout).foregroundStyle(note.1).frame(width: 240, alignment: .leading)
        }
        .accessibilityElement(children: .ignore).accessibilityLabel(T("Уровень звука: \(note.0)"))
    }
}

/// Вопрос о названии нового файла
final class NameAsk: ObservableObject {
    let title: String, dir: URL, ext: String, action: (URL) -> Void
    @Published var name: String
    @Published var problem = ""
    init(title: String, dir: URL, ext: String, name: String, action: @escaping (URL) -> Void) { self.title = title; self.dir = dir; self.ext = ext; self.name = name; self.action = action }
}
/// Записи, из которых выбирают, что обрезать
final class PickModel: ObservableObject {
    let files: [URL], thumbs: Thumbs
    init(_ f: [URL]) { files = f; thumbs = Thumbs(f) }
}
/// Обрезка: запись режут на куски и отмечают лишние
final class TrimModel: ObservableObject {
    let files: [URL]
    let player = AVPlayer()
    @Published var file: URL { didSet { load() } }
    @Published var length = 0.0
    @Published var now = 0.0
    @Published var playing = false
    struct Tile: Hashable { let level: Int, index: Int } // кадр ленты: на уровне n запись поделена на 10·2ⁿ кадров
    @Published var tiles: [Tile: CGImage] = [:]
    @Published var zoom = 1.0 { didSet { askTiles() } }   // во сколько раз растянута лента
    @Published var origin = 0.0 { didSet { askTiles() } } // с какой секунды начинается видимая часть
    @Published var saved: [ClosedRange<Double>] = []      // куски, сохранённые отдельными видео
    @Published var marks: [Double] = []   // места разрезов по порядку
    @Published var gone: [Bool] = [false] // куски между разрезами: убран ли кусок
    @Published var canUndo = false
    @Published var preparing = false      // готовится файл для просмотра MKV или AVI
    @Published var failed = false
    static let shotCount = 10
    private var history: [(marks: [Double], gone: [Bool])] = []
    var bounds: [Double] { [0] + marks + [length] }
    func piece(_ i: Int) -> ClosedRange<Double> { let b = bounds; return b[i]...max(b[i + 1], b[i]) }
    /// Соседние куски с одной судьбой сливаем
    private func runs(_ off: Bool) -> [ClosedRange<Double>] {
        var out: [ClosedRange<Double>] = []
        for i in gone.indices where gone[i] == off {
            let p = piece(i)
            if let l = out.last, abs(l.upperBound - p.lowerBound) < 0.001 { out[out.count - 1] = l.lowerBound...p.upperBound } else { out.append(p) }
        }
        return out
    }
    /// Что останется, по порядку
    var kept: [ClosedRange<Double>] { runs(false).filter { $0.upperBound - $0.lowerBound >= 0.2 } }
    var cuts: [ClosedRange<Double>] { runs(true) }
    var start: Double { kept.first?.lowerBound ?? 0 }
    var end: Double { kept.last?.upperBound ?? length }
    var left: Double { kept.reduce(0) { $0 + $1.upperBound - $1.lowerBound } }
    var canSplit: Bool { length > 0 && !bounds.contains { abs($0 - now) < 0.2 } }
    // Масштаб ленты
    var span: Double { length / zoom }
    var maxZoom: Double { max(1, length / 8) } // на ленте помещается не меньше восьми секунд
    var level: Int { max(0, Int(log2(zoom + 0.0001))) }
    func tileLength(_ l: Int) -> Double { length / Double(Self.shotCount << l) }
    var visibleTiles: [Tile] {
        guard length > 0 else { return [] }
        let l = level, d = tileLength(l), last = (Self.shotCount << l) - 1
        let a = min(max(Int(origin / d), 0), last), b = min(max(Int((origin + span - 0.0001) / d), a), last)
        return (a...b).map { Tile(level: l, index: $0) }
    }
    /// Кадр для места на ленте; пока точного нет, годится кадр с более мелкого масштаба
    func image(_ t: Tile) -> CGImage? {
        var t = t
        while true { if let i = tiles[t] { return i }; if t.level == 0 { return nil }; t = Tile(level: t.level - 1, index: t.index / 2) }
    }
    /// Меняем масштаб так, чтобы место под курсором (или белая линия) осталось на месте
    func setZoom(_ z: Double, around t: Double? = nil) {
        guard length > 0 else { return }
        let a = t ?? ((origin...origin + span).contains(now) ? now : origin + span / 2), f = (a - origin) / span
        zoom = min(max(z, 1), maxZoom); pan(to: a - f * span)
    }
    func pan(to o: Double) { origin = min(max(o, 0), max(length - span, 0)) }
    /// Белая линия ушла за край видимой части: подвигаем ленту
    func reveal(_ t: Double, playing: Bool = false) {
        guard zoom > 1.001 else { return }
        if t < origin - 0.0001 { pan(to: t - span * 0.1) } else if t > origin + span + 0.0001 { pan(to: t - span * (playing ? 0.05 : 0.9)) }
    }
    var pinchBase: Double?
    func pinch(_ v: Double) { if pinchBase == nil { pinchBase = zoom }; setZoom((pinchBase ?? 1) * v) }
    /// Колесо мыши и два пальца: вверх и вниз меняют масштаб, вбок двигают ленту. x: место курсора на ленте
    func wheel(dx: Double, dy: Double, x: Double?, width w: Double, precise: Bool) {
        guard length > 0, w > 0 else { return }
        if abs(dx) > abs(dy) { return pan(to: origin - dx * (precise ? 1 : 10) / w * span) }
        guard dy != 0 else { return }
        let step = precise ? dy * 0.01 : (dy > 0 ? 1 : -1) * 0.2 * min(max(abs(dy), 1), 4)
        setZoom(zoom * exp(step), around: x.map { origin + $0 / w * span })
    }
    // Кусок, на котором стоит белая линия: с ним работают кнопки «Оставить», «Убрать», «Сохранить отдельным видео»
    var current: Int { min(max((bounds.lastIndex { $0 <= now + 0.0005 } ?? 0), 0), gone.count - 1) }
    func select(_ i: Int) { guard gone.indices.contains(i) else { return }; pause(); if current != i { go(piece(i).lowerBound) } else { reveal(now) } }
    func set(_ i: Int, gone off: Bool) { guard gone.indices.contains(i), gone.count > 1, gone[i] != off else { return }; remember(); gone[i] = off }
    func isSaved(_ i: Int) -> Bool { let p = piece(i); return saved.contains { abs($0.lowerBound - p.lowerBound) < 0.05 && abs($0.upperBound - p.upperBound) < 0.05 } }
    private func remember() { history.append((marks, gone)); if history.count > 50 { history.removeFirst() }; canUndo = true }
    private func cut(at t: Double) {
        guard let i = bounds.firstIndex(where: { $0 > t }), i > 0, !bounds.contains(where: { abs($0 - t) < 0.2 }) else { return }
        marks.insert(t, at: i - 1); gone.insert(gone[i - 1], at: i - 1) // обе половины наследуют судьбу куска
    }
    /// Разрез на текущем месте
    func split() { guard canSplit else { return }; pause(); remember(); cut(at: now) }
    /// Убрать кусок или вернуть его
    func flip(_ i: Int) { guard gone.indices.contains(i), gone.count > 1 else { return }; remember(); gone[i].toggle() }
    func undo() { guard let h = history.popLast() else { return }; marks = h.marks; gone = h.gone; canUndo = !history.isEmpty }
    /// Убрать промежуток целиком: разрезы по его краям и всё между ними
    func remove(_ r: ClosedRange<Double>) {
        remember(); cut(at: r.lowerBound); cut(at: r.upperBound)
        for i in gone.indices { let p = piece(i); if p.lowerBound >= r.lowerBound - 0.001, p.upperBound <= r.upperBound + 0.001 { gone[i] = true } }
    }
    func setStart(_ s: Double) { if s >= 0.2 { remove(0...min(s, length)) } }
    func setEnd(_ s: Double) { if s <= length - 0.2 { remove(max(s, 0)...length) } }
    enum Grip { case head, mark(Int) }
    var grip: Grip?
    private var watch: Any?, gen: AVAssetImageGenerator?, seeking = false, want: Double?, stopAtEnd = false, skipCuts = false
    init(_ f: [URL], file: URL? = nil, volume: Float) {
        files = f; self.file = file ?? f[0]; player.volume = volume
        watch = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 20), queue: .main) { [weak self] t in
            guard let self, self.playing, !self.seeking else { return }
            self.now = min(t.seconds, self.length); self.reveal(self.now, playing: true)
            if self.skipCuts, let c = self.cuts.first(where: { $0.lowerBound <= self.now && self.now < $0.upperBound - 0.05 }) { self.go(min(c.upperBound, self.end)) }
            if self.stopAtEnd, self.now >= self.end { self.pause(); self.go(self.end) } else if self.now >= self.length - 0.05 { self.pause() }
        }
        load()
    }
    private func clear() { now = 0; marks = []; gone = [false]; history = []; canUndo = false; saved = []; zoom = 1; origin = 0 }
    private func load() {
        pause(); gen?.cancelAllCGImageGeneration(); gen = nil; tiles = [:]; preparing = false; failed = false
        let src = file
        if Media.native(src) { return show(AVURLAsset(url: src), src) }
        player.replaceCurrentItem(with: nil)
        length = Media.facts(src).length; clear(); preparing = true
        Media.playable(src) { [weak self] u in
            guard let self, self.file == src else { return }
            self.preparing = false
            if let u { self.show(AVURLAsset(url: u), src) } else { self.failed = true }
        }
    }
    private func show(_ a: AVURLAsset, _ src: URL) {
        let d = a.duration.seconds
        length = d.isFinite ? d : 0; clear()
        player.replaceCurrentItem(with: AVPlayerItem(asset: a))
        guard length > 0 else { return }
        let g = AVAssetImageGenerator(asset: a); gen = g
        g.maximumSize = CGSize(width: 240, height: 180)
        fetchTiles()
    }
    private var tileWork: DispatchWorkItem?
    /// Кадры просим не на каждое движение колеса, а когда лента остановилась
    private func askTiles() {
        tileWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.fetchTiles() }
        tileWork = w; DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: w)
    }
    private func fetchTiles() {
        guard let g = gen, length > 0 else { return }
        let src = file, l = level, d = tileLength(l)
        // кадры общего вида нужны всегда: ими закрыты места, для которых крупный кадр ещё не готов
        let base = l == 0 ? [] : (0..<Self.shotCount).map { Tile(level: 0, index: $0) }
        let need = (base + visibleTiles).filter { tiles[$0] == nil }
        guard !need.isEmpty else { return }
        g.cancelAllCGImageGeneration()
        if tiles.count > 600 { tiles = tiles.filter { $0.key.level == 0 || $0.key.level == l } }
        let tol = CMTime(seconds: min(d / 4, 1), preferredTimescale: 600)
        g.requestedTimeToleranceBefore = tol; g.requestedTimeToleranceAfter = tol
        var map: [CMTimeValue: Tile] = [:]
        for t in need { map[CMTime(seconds: (Double(t.index) + 0.5) * tileLength(t.level), preferredTimescale: 600).value] = t }
        let ask = map
        g.generateCGImagesAsynchronously(forTimes: ask.keys.sorted().map { NSValue(time: CMTime(value: $0, timescale: 600)) }) { [weak self] t, img, _, _, _ in
            guard let img, let tile = ask[t.value] else { return }
            DispatchQueue.main.async { if self?.file == src { self?.tiles[tile] = img } }
        }
    }
    func stop() { pause(); tileWork?.cancel(); gen?.cancelAllCGImageGeneration(); if let w = watch { player.removeTimeObserver(w); watch = nil } }
    func pause() { player.pause(); playing = false }
    func toggle() {
        if playing { return pause() }
        if now >= length - 0.1 { go(start) }
        stopAtEnd = false; skipCuts = false; playing = true; player.play()
    }
    /// Показать то, что останется: убранные куски перепрыгиваем
    func playPart() { pause(); go(kept.first?.lowerBound ?? start); stopAtEnd = true; skipCuts = true; playing = true; player.play() }
    /// Точный переход; пока идёт один, запоминаем только последний запрос
    func go(_ s: Double) {
        now = min(max(s, 0), length)
        if grip == nil { reveal(now) }
        if seeking { want = now; return }
        seeking = true
        player.seek(to: CMTime(seconds: now, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            DispatchQueue.main.async { guard let self else { return }; self.seeking = false; if let w = self.want { self.want = nil; self.go(w) } }
        }
    }
    /// Тянем по ленте: рядом с разрезом двигаем его, иначе переходим по записи
    func drag(_ x: CGFloat, _ w: CGFloat) {
        guard length > 0, w > 0 else { return }
        let s = origin + Double(min(max(x / w, 0), 1)) * span
        if grip == nil {
            pause()
            if let i = marks.indices.min(by: { abs(marks[$0] - s) < abs(marks[$1] - s) }), abs(CGFloat((marks[i] - origin) / span) * w - x) <= 8 { remember(); grip = .mark(i) } else { grip = .head }
        }
        if case .mark(let i)? = grip {
            let b = bounds, t = min(max(s, b[i] + 0.2), b[i + 2] - 0.2)
            marks[i] = t; go(t)
        } else { go(s) }
    }
}
/// Что происходит с просмотром MKV и AVI
struct PlayerNote: View {
    let preparing: Bool, failed: Bool
    var body: some View {
        if preparing { HStack(spacing: 10) { ProgressView().controlSize(.small); Text(T("Готовлю просмотр")) }.foregroundStyle(.white) }
        else if failed { Text(T("Просмотр этой записи не получился")).foregroundStyle(.secondary) }
    }
}
/// Название, длина, размер и формат записи для списков
struct FileLines: View {
    let url: URL, facts: Media.Facts?
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(url.deletingPathExtension().lastPathComponent).lineLimit(2)
            Group {
                Text(facts.map { clockText($0.length) + " · " + $0.sizeText } ?? "…").monospacedDigit()
                if let f = facts { ViewThatFits(in: .horizontal) { Text(f.line); Text(f.label) } } else { Text(url.pathExtension.uppercased()) } // в узкой колонке остаётся формат
            }.font(.callout).foregroundStyle(.secondary).lineLimit(1)
        }
    }
}
struct PlayerBox: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> NSView { let v = NSView(), l = AVPlayerLayer(player: player); l.videoGravity = .resizeAspect; v.layer = l; v.wantsLayer = true; return v }
    func updateNSView(_ v: NSView, context: Context) {}
}
func fine(_ s: Double) -> String { clockText(s) + String(format: ".%d", Int(s * 10) % 10).localDecimal }
/// Уведомление справа внизу
struct ToastBox: View {
    @ObservedObject var e: Engine
    let t: Toast
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: t.error ? "exclamationmark.triangle.fill" : "checkmark.circle.fill").foregroundStyle(t.error ? .orange : .green)
            Text(t.text).fixedSize(horizontal: false, vertical: true)
            Button { e.toast = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain).accessibilityLabel(T("Закрыть"))
        }.padding(14).frame(maxWidth: 380).background(Color(white: 0.2), in: RoundedRectangle(cornerRadius: 12)).shadow(radius: 12).padding(18)
    }
}
/// Длина куска: короткие в секундах с десятыми, длинные часами и минутами
func spanText(_ s: Double) -> String { s < 60 ? String(format: T("%.1f с"), s).localDecimal : clockText(s) }
/// Ловит колесо мыши и прокрутку двумя пальцами, пока открыт экран; x отдаёт, когда курсор над лентой
struct WheelCatcher: NSViewRepresentable {
    let on: (_ dx: Double, _ dy: Double, _ x: Double?, _ width: Double, _ precise: Bool) -> Void
    final class V: NSView {
        var on: ((Double, Double, Double?, Double, Bool) -> Void)?
        private var monitor: Any?
        override func hitTest(_ point: NSPoint) -> NSView? { nil } // нажатия оставляем ленте
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] ev in
                // в самопроверке событие собрано вручную и окна не знает
                guard let self, let w = self.window, ev.window === w || (ev.window == nil && ProcessInfo.processInfo.environment["VHS_SELFTEST"] != nil) else { return ev }
                let p = self.convert(ev.locationInWindow, from: nil), up = abs(ev.scrollingDeltaY) >= abs(ev.scrollingDeltaX)
                if up, !ev.momentumPhase.isEmpty { return nil } // масштаб не должен ехать по инерции
                self.on?(Double(ev.scrollingDeltaX), Double(ev.scrollingDeltaY), self.bounds.insetBy(dx: 0, dy: -44).contains(p) ? Double(p.x) : nil, Double(self.bounds.width), ev.hasPreciseScrollingDeltas)
                return nil
            }
        }
        deinit { if let m = monitor { NSEvent.removeMonitor(m) } }
    }
    func makeNSView(context: Context) -> V { let v = V(); v.on = on; return v }
    func updateNSView(_ v: V, context: Context) { v.on = on }
}

struct TrimView: View {
    @ObservedObject var e: Engine
    @ObservedObject var t: TrimModel
    let yellow = Color(red: 1, green: 0.8, blue: 0.2), red = Color(red: 0.72, green: 0.17, blue: 0.15), green = Color(red: 0.3, green: 0.78, blue: 0.48), blue = Color(red: 0.35, green: 0.62, blue: 1)
    var body: some View {
        VStack(spacing: 0) {
            PlayerBox(player: t.player).frame(maxWidth: .infinity, maxHeight: .infinity).background(.black).overlay { PlayerNote(preparing: t.preparing, failed: t.failed) }
                .overlay(alignment: .bottomTrailing) { if let x = e.toast { ToastBox(e: e, t: x) } }
            VStack(spacing: 12) {
                HStack(spacing: 12) {
                    Picker(T("Запись"), selection: Binding(get: { t.file }, set: { new in if new != t.file { e.leave(T("Перейти без сохранения")) { t.file = new } } })) { ForEach(t.files, id: \.self) { Text($0.deletingPathExtension().lastPathComponent + " · " + $0.pathExtension.uppercased()).tag($0) } }.frame(maxWidth: 380)
                    Spacer()
                    Text(T("Исходная запись останется целой")).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    Text(fine(t.now)).font(.title3.weight(.semibold)).monospacedDigit()
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 14) { steps; Spacer(minLength: 8); scale }
                    VStack(spacing: 8) { HStack(spacing: 14) { steps; Spacer(minLength: 0) }; HStack { Spacer(minLength: 0); scale } }
                }
                VStack(spacing: 5) { strip.frame(height: 62); pieces.frame(height: 30); map.frame(height: 9) }
                choice
                HStack(spacing: 10) {
                    Button { t.split() } label: {
                        Label(T("Разрезать здесь"), systemImage: "scissors").fontWeight(.semibold).foregroundStyle(.black).padding(.horizontal, 14).frame(height: 34).background(yellow, in: RoundedRectangle(cornerRadius: 9))
                    }.buttonStyle(.plain).disabled(!t.canSplit).opacity(t.canSplit ? 1 : 0.4).help(T("Разрезать запись на месте белой линии"))
                    Spacer()
                    Button { t.pause(); t.go(t.now - 1) } label: { Label(T("1 с"), systemImage: "backward.fill") }.keyboardShortcut(.leftArrow, modifiers: [])
                    Button { t.toggle() } label: { Label(t.playing ? T("Пауза") : T("Смотреть"), systemImage: t.playing ? "pause.fill" : "play.fill").frame(width: 100) }.keyboardShortcut(.space, modifiers: [])
                    Button { t.pause(); t.go(t.now + 1) } label: { Label(T("1 с"), systemImage: "forward.fill") }.keyboardShortcut(.rightArrow, modifiers: [])
                    Spacer()
                    Button { t.undo() } label: { Label(T("Отменить"), systemImage: "arrow.uturn.backward") }.disabled(!t.canUndo).keyboardShortcut("z", modifiers: .command)
                }.controlSize(.large)
                HStack(spacing: 12) {
                    Text(T("Останется \(clockText(t.left)) из \(clockText(t.length))")).fontWeight(.semibold).foregroundStyle(yellow).monospacedDigit()
                    if let c = e.converting { Text("\(c.name): \(Int(c.part * 100)) %").font(.callout).foregroundStyle(.secondary).monospacedDigit().lineLimit(1).truncationMode(.middle) }
                    Spacer()
                    Button(T("Проверить результат")) { t.playPart() }.controlSize(.large).disabled(!t.gone.contains(true))
                    Button(T("Отмена")) { e.leave { e.closeTrim() } }.controlSize(.large).keyboardShortcut(.cancelAction)
                    Button { e.saveTrim() } label: {
                        Text(T("Сохранить")).font(.title3.weight(.semibold)).foregroundStyle(.black).frame(width: 150, height: 42).background(yellow, in: RoundedRectangle(cornerRadius: 11))
                    }.buttonStyle(.plain).disabled(t.left < 1).opacity(t.left < 1 ? 0.4 : 1)
                }
            }.padding(20)
        }
    }
    /// Подсказка: шаг, который сейчас уместен, подсвечен
    func step(_ n: Int, _ text: String, _ on: Bool) -> some View {
        HStack(spacing: 6) {
            Text("\(n)").font(.caption.weight(.bold)).foregroundStyle(on ? .black : .white).frame(width: 18, height: 18).background(on ? yellow : Color(white: 0.3), in: Circle())
            Text(text).font(.callout).foregroundStyle(on ? .white : .secondary).lineLimit(1).minimumScaleFactor(0.8)
        }
    }
    @ViewBuilder var steps: some View {
        let fresh = !t.gone.contains(true) && t.saved.isEmpty
        step(1, T("Встаньте на место разреза"), t.marks.isEmpty)
        step(2, T("Нажмите «Разрезать здесь»"), t.marks.isEmpty)
        step(3, T("Выберите кусок и что с ним сделать"), !t.marks.isEmpty && fresh)
    }
    /// Масштаб ленты: колесо мыши, кнопки и ползунок делают одно и то же
    var scale: some View {
        let zoomed = t.zoom > 1.001
        return HStack(spacing: 8) {
            Text(zoomed ? T("На ленте \(clockText(t.origin)) – \(clockText(t.origin + t.span))") : T("Колесо мыши над лентой меняет масштаб")).font(.callout).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
            Button { t.setZoom(t.zoom / 2) } label: { Image(systemName: "minus.magnifyingglass") }.disabled(!zoomed).keyboardShortcut("-", modifiers: .command).help(T("Мельче")).accessibilityLabel(T("Мельче"))
            Slider(value: Binding(get: { t.maxZoom > 1 ? log(t.zoom) / log(t.maxZoom) : 0 }, set: { t.setZoom(pow(t.maxZoom, $0)) })).frame(width: 130).disabled(t.maxZoom <= 1).accessibilityLabel(T("Масштаб ленты"))
            Button { t.setZoom(t.zoom * 2) } label: { Image(systemName: "plus.magnifyingglass") }.disabled(t.zoom >= t.maxZoom - 0.001).keyboardShortcut("=", modifiers: .command).help(T("Крупнее")).accessibilityLabel(T("Крупнее"))
            Button(T("Вся запись")) { t.setZoom(1) }.disabled(!zoomed).keyboardShortcut("0", modifiers: .command).help(T("Показать на ленте всю запись"))
        }.fixedSize()
    }
    /// Лента кадров: убранное затемнено, разрезы жёлтые, белая линия показывает текущее место
    var strip: some View {
        GeometryReader { g in
            let w = g.size.width, h = g.size.height, o = t.origin, end = t.origin + t.span
            let k: CGFloat = t.span > 0 ? w / t.span : 0
            ZStack(alignment: .topLeading) {
                frames(w, h, k).frame(width: w, height: h, alignment: .topLeading).clipShape(RoundedRectangle(cornerRadius: 5))
                ForEach(Array(t.marks.enumerated()), id: \.offset) { _, m in
                    if m >= o - 0.0001, m <= end + 0.0001 {
                        Rectangle().fill(yellow).frame(width: 3, height: h + 6).overlay(alignment: .top) { Circle().fill(yellow).frame(width: 11, height: 11).offset(y: -5) }.offset(x: (m - o) * k - 1.5, y: -3)
                    }
                }
                if t.now >= o - 0.0001, t.now <= end + 0.0001 {
                    Rectangle().fill(.white).frame(width: 2, height: h + 10).offset(x: min(max((t.now - o) * k - 1, 0), w - 2), y: -5).shadow(radius: 2)
                }
            }
            .frame(width: w, height: h, alignment: .topLeading)
            .background(WheelCatcher { dx, dy, x, width, precise in if e.naming == nil { t.wheel(dx: dx, dy: dy, x: x, width: width, precise: precise) } })
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { t.drag($0.location.x, w) }.onEnded { _ in t.grip = nil })
            .simultaneousGesture(MagnificationGesture().onChanged { t.pinch(Double($0)) }.onEnded { _ in t.pinchBase = nil })
        }.accessibilityLabel(T("Лента записи, разрезов: \(t.marks.count)"))
    }
    func frames(_ w: CGFloat, _ h: CGFloat, _ k: CGFloat) -> some View {
        let o = t.origin, end = t.origin + t.span, d = t.tileLength(t.level)
        return ZStack(alignment: .topLeading) {
            Color(white: 0.2)
            ForEach(t.visibleTiles, id: \.self) { tile in
                ZStack { Color(white: 0.2); if let s = t.image(tile) { Image(decorative: s, scale: 1).resizable().scaledToFill() } }
                    .frame(width: max(d * k, 1), height: h).clipped().offset(x: (Double(tile.index) * d - o) * k)
            }
            ForEach(t.cuts, id: \.lowerBound) { c in
                let a = max(c.lowerBound, o), b = min(c.upperBound, end)
                if b > a { ZStack { Color.black.opacity(0.72); red.opacity(0.35) }.frame(width: max((b - a) * k, 2), height: h).offset(x: (a - o) * k) }
            }
        }
    }
    /// Куски под лентой: нажатие выбирает кусок, белая рамка показывает выбранный
    var pieces: some View {
        GeometryReader { g in
            let o = t.origin, end = t.origin + t.span, one = t.gone.count == 1, cur = t.current
            let k: CGFloat = t.span > 0 ? g.size.width / t.span : 0
            ZStack(alignment: .topLeading) {
                ForEach(Array(t.gone.enumerated()), id: \.offset) { i, off in
                    let p = t.piece(i), a = max(p.lowerBound, o), b = min(p.upperBound, end)
                    if b > a {
                        pieceButton(i, off, one: one, chosen: !one && i == cur, width: max((b - a) * k - 2, 3), height: g.size.height).offset(x: (a - o) * k + 1)
                    }
                }
            }
        }
    }
    func pieceButton(_ i: Int, _ off: Bool, one: Bool, chosen: Bool, width: CGFloat, height: CGFloat) -> some View {
        let p = t.piece(i), kept = t.isSaved(i), icon = kept ? "square.and.arrow.down" : off ? "xmark" : "checkmark"
        let text = one ? T("Вся запись") : (off ? T("Убрано") : T("Оставляем")) + (kept ? T(", сохранён отдельно") : "")
        return Button { t.select(i) } label: {
            ZStack {
                RoundedRectangle(cornerRadius: 6).fill(off ? red : green.opacity(one ? 0.5 : 1))
                ViewThatFits(in: .horizontal) {
                    Label(text, systemImage: icon)
                    Label(off ? T("Убрано") : T("Оставляем"), systemImage: icon)
                    Image(systemName: icon)
                    Color.clear.frame(width: 1, height: 1)
                }.font(.callout.weight(.semibold)).foregroundStyle(off ? .white : .black).lineLimit(1).padding(.horizontal, 3)
                if chosen { RoundedRectangle(cornerRadius: 6).strokeBorder(.white, lineWidth: 2.5) }
            }.frame(width: width, height: height).contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(one)
            .help(T("Нажмите, чтобы выбрать этот кусок"))
            .accessibilityLabel(T("Кусок \(i + 1), с \(fine(p.lowerBound)) до \(fine(p.upperBound)), \(off ? T("убран") : T("остаётся"))\(kept ? T(", сохранён отдельно") : "")"))
    }
    /// Вся запись одной полоской: видно, какая часть сейчас на ленте; полоску можно тянуть
    var map: some View {
        GeometryReader { g in
            let w = g.size.width, h = g.size.height
            let k: CGFloat = t.length > 0 ? w / t.length : 0
            ZStack(alignment: .topLeading) {
                green.opacity(0.4)
                ForEach(t.cuts, id: \.lowerBound) { c in red.frame(width: max((c.upperBound - c.lowerBound) * k, 1), height: h).offset(x: c.lowerBound * k) }
                Rectangle().fill(.white).frame(width: 1.5, height: h).offset(x: min(max(t.now * k, 0), w - 1.5))
                if t.zoom > 1.001 {
                    RoundedRectangle(cornerRadius: 3).fill(.white.opacity(0.3)).overlay { RoundedRectangle(cornerRadius: 3).strokeBorder(.white, lineWidth: 1.5) }
                        .frame(width: max(t.span * k, 8), height: h).offset(x: min(t.origin * k, w - 8))
                }
            }
            .frame(width: w, height: h, alignment: .topLeading).clipShape(RoundedRectangle(cornerRadius: 3)).contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { v in if t.zoom > 1.001, w > 0 { t.pan(to: Double(v.location.x / w) * t.length - t.span / 2) } })
        }.help(T("Вся запись. Светлая рамка показывает часть, которая сейчас на ленте")).accessibilityHidden(true)
    }
    /// Что сделать с куском, на котором стоит белая линия
    var choice: some View {
        let i = t.current, p = t.piece(i), one = t.gone.count == 1, off = t.gone[i], last = t.gone.count - 1
        return HStack(spacing: 10) {
            if one {
                Text(T("Разрежьте запись, и здесь появится выбор для каждого куска")).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
                Spacer(minLength: 0)
            } else {
                Button { t.select(i - 1) } label: { Image(systemName: "chevron.left") }.disabled(i == 0).help(T("Предыдущий кусок")).accessibilityLabel(T("Предыдущий кусок"))
                VStack(alignment: .leading, spacing: 1) {
                    Text(T("Кусок \(i + 1) из \(last + 1)")).fontWeight(.semibold)
                    Text("\(fine(p.lowerBound)) – \(fine(p.upperBound)) · \(spanText(p.upperBound - p.lowerBound))").font(.callout).foregroundStyle(.secondary)
                }.monospacedDigit().lineLimit(1).fixedSize()
                Button { t.select(i + 1) } label: { Image(systemName: "chevron.right") }.disabled(i == last).help(T("Следующий кусок")).accessibilityLabel(T("Следующий кусок"))
                Spacer(minLength: 4)
                plaque(T("Оставить"), "checkmark", on: !off, green, dark: true) { t.set(i, gone: false) }
                plaque(T("Убрать"), "xmark", on: off, red, dark: false) { t.set(i, gone: true) }
                Button { e.savePiece() } label: {
                    ViewThatFits(in: .horizontal) { Label(T("Сохранить отдельным видео"), systemImage: "square.and.arrow.down"); Label(T("Отдельным видео"), systemImage: "square.and.arrow.down") }
                        .fontWeight(.semibold).lineLimit(1).foregroundStyle(.white).padding(.horizontal, 14).frame(height: 34)
                        .background(blue.opacity(0.22), in: RoundedRectangle(cornerRadius: 9)).overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(blue, lineWidth: 1.5) }.contentShape(Rectangle())
                }.buttonStyle(.plain).help(T("Сохранить этот кусок отдельным файлом и продолжить обрезку"))
            }
        }.controlSize(.large).frame(height: 38)
    }
    /// Плашка выбора: выбранная залита цветом
    func plaque(_ text: String, _ icon: String, on: Bool, _ c: Color, dark: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(text, systemImage: icon).fontWeight(.semibold).lineLimit(1).fixedSize().foregroundStyle(on ? (dark ? .black : .white) : .white).padding(.horizontal, 14).frame(height: 34)
                .background(on ? c : c.opacity(0.14), in: RoundedRectangle(cornerRadius: 9)).overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(c, lineWidth: 1.5) }.contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(on ? .isSelected : [])
    }
}
/// Выбор записи перед обрезкой
struct PickView: View {
    @ObservedObject var e: Engine
    let p: PickModel
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(T("Какую запись обрезать")).font(.title2.weight(.semibold))
            Text(p.files.isEmpty ? T("В папке «\(placeText(e.folder))» пока нет готовых записей") : T("Записи из папки «\(placeText(e.folder))», новые сверху. Нажмите на нужную")).lineLimit(2).foregroundStyle(.secondary)
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 12)], spacing: 12) { ForEach(p.files, id: \.self) { u in PickCard(u: u, thumbs: p.thumbs) { e.startTrim(u) } } }.padding(12)
            }.frame(maxWidth: .infinity, maxHeight: .infinity).background(.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
            HStack(spacing: 12) {
                Text(T("Запись лежит в другой папке?")).font(.callout).foregroundStyle(.secondary)
                Button { e.openOther() } label: { Label(T("Открыть другое видео"), systemImage: "folder") }.controlSize(.large)
                Spacer()
                Button(T("Отмена")) { e.pick = nil }.controlSize(.large).keyboardShortcut(.cancelAction)
            }
        }.padding(20)
    }
}
struct PickCard: View {
    let u: URL
    @ObservedObject var thumbs: Thumbs
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                Color(white: 0.25).aspectRatio(4 / 3, contentMode: .fit).overlay { if let s = thumbs.shot[u] { Image(decorative: s, scale: 1).resizable().scaledToFill() } }.clipShape(RoundedRectangle(cornerRadius: 8))
                FileLines(url: u, facts: thumbs.facts[u])
            }.padding(10).frame(maxWidth: .infinity, alignment: .leading).background(Color(white: 0.17), in: RoundedRectangle(cornerRadius: 12)).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(T("Обрезать «\(u.deletingPathExtension().lastPathComponent)»"))
    }
}
/// Окно с предложенным названием нового файла
/// Вопрос перед тем, как бросить несохранённую работу
struct LeaveSheet: View {
    @ObservedObject var e: Engine
    let l: Engine.Leave
    var body: some View {
        ZStack {
            Color.black.opacity(0.6)
            VStack(alignment: .leading, spacing: 14) {
                Label(l.title, systemImage: "exclamationmark.triangle.fill").font(.title3.weight(.semibold)).symbolRenderingMode(.multicolor)
                Text(l.text).foregroundStyle(.white.opacity(0.85)).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 12) {
                    Spacer()
                    Button(l.button) { e.confirmLeave() }.controlSize(.large)
                    Button { e.leaving = nil } label: {
                        Text(T("Вернуться")).font(.title3.weight(.semibold)).foregroundStyle(.black).frame(width: 150, height: 42).background(Color(red: 1, green: 0.8, blue: 0.2), in: RoundedRectangle(cornerRadius: 11))
                    }.buttonStyle(.plain).keyboardShortcut(.defaultAction)
                }.padding(.top, 4)
            }.padding(22).frame(width: 470).background(Color(white: 0.15), in: RoundedRectangle(cornerRadius: 16)).overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(.white.opacity(0.12)) }
        }
    }
}
/// Откуда записывать: устройство картинки и устройство звука. Всё видно сразу, выбранное залито цветом
struct SourceSheet: View {
    @ObservedObject var e: Engine
    static let yellow = Color(red: 1, green: 0.8, blue: 0.2)
    var body: some View {
        ZStack {
            Color.black.opacity(0.6)
            VStack(alignment: .leading, spacing: 16) {
                Label(T("Откуда записывать"), systemImage: "cable.connector").font(.title3.weight(.semibold))
                list(T("Картинка"), "video", e.cams, e.camMark, T("Устройств захвата не видно, подключите адаптер по USB")) { e.pick(cam: $0) }
                list(T("Звук"), "waveform", e.mics, e.micMark, T("Источников звука не видно")) { e.pick(mic: $0) }
                Text(T("Выбор запоминается. Звук берите у того же адаптера, что и картинку")).font(.callout).foregroundStyle(.white.opacity(0.6)).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 12) {
                    if !e.ready, !e.cams.isEmpty { Text(e.problem).font(.callout).foregroundStyle(.orange).lineLimit(2) }
                    Spacer()
                    Button { e.sourceOpen = false } label: {
                        Text(T("Готово")).font(.title3.weight(.semibold)).foregroundStyle(.black).frame(width: 150, height: 42).background(SourceSheet.yellow, in: RoundedRectangle(cornerRadius: 11))
                    }.buttonStyle(.plain).keyboardShortcut(.defaultAction)
                }
            }.foregroundStyle(.white).padding(22).frame(width: 500).background(Color(white: 0.15), in: RoundedRectangle(cornerRadius: 16)).overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(.white.opacity(0.12)) }
        }.onExitCommand { e.sourceOpen = false }
    }
    func list(_ title: String, _ icon: String, _ items: [Source], _ now: String, _ empty: String, _ pick: @escaping (String) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: icon).font(.headline)
            if items.isEmpty { Text(empty).foregroundStyle(.white.opacity(0.75)).fixedSize(horizontal: false, vertical: true) } else {
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(items) { s in
                            let on = s.id == now
                            Button { pick(s.id) } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: on ? "checkmark.circle.fill" : "circle")
                                    Text(verbatim: s.name).fontWeight(on ? .semibold : .regular).lineLimit(1)
                                    Spacer()
                                }.foregroundStyle(on ? Color.black : Color.white).padding(.horizontal, 12).frame(height: 34)
                                    .background(on ? SourceSheet.yellow : Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 9)).contentShape(Rectangle())
                            }.buttonStyle(.plain).accessibilityAddTraits(on ? .isSelected : [])
                        }
                    }
                }.frame(height: min(CGFloat(items.count) * 40 - 6, 194))
            }
        }
    }
}
struct NameSheet: View {
    @ObservedObject var e: Engine
    @ObservedObject var a: NameAsk
    @FocusState private var focus: Bool
    var body: some View {
        ZStack {
            Color.black.opacity(0.6)
            VStack(alignment: .leading, spacing: 14) {
                Text(a.title).font(.title3.weight(.semibold))
                HStack(spacing: 8) {
                    TextField(T("Название"), text: $a.name).textFieldStyle(.roundedBorder).controlSize(.large).focused($focus).onSubmit { _ = e.confirmName() }
                    Text("." + a.ext).foregroundStyle(.secondary)
                }
                Text(T("Сохранится в папку «\(placeText(a.dir))»")).lineLimit(2).font(.callout).foregroundStyle(.secondary)
                if !a.problem.isEmpty { Label(a.problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
                HStack(spacing: 12) {
                    Spacer()
                    Button(T("Отмена")) { e.naming = nil }.controlSize(.large).keyboardShortcut(.cancelAction)
                    Button { _ = e.confirmName() } label: {
                        Text(T("Сохранить")).font(.title3.weight(.semibold)).foregroundStyle(.black).frame(width: 150, height: 42).background(Color(red: 1, green: 0.8, blue: 0.2), in: RoundedRectangle(cornerRadius: 11))
                    }.buttonStyle(.plain).keyboardShortcut(.defaultAction)
                }
            }.padding(22).frame(width: 470).background(Color(white: 0.15), in: RoundedRectangle(cornerRadius: 16)).overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(.white.opacity(0.12)) }
        }.onAppear { focus = true }
    }
}

/// Свойства ролика: одинаковые ролики склеиваются без повторного сжатия
struct ClipInfo {
    let url: URL
    var length = 0.0, video = 0.0, size = CGSize.zero, bytes = 0, key = "", ok = false
    init(_ u: URL) {
        url = u
        let a = AVURLAsset(url: u), d = a.duration.seconds
        length = d.isFinite ? d : 0; bytes = (try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        if !Media.native(u) { // только через сжатие
            let f = Media.facts(u); length = f.length; video = f.length; size = f.size; key = UUID().uuidString; ok = length > 0 && !f.video.isEmpty && !f.audio.isEmpty
            return
        }
        guard length > 0, let v = a.tracks(withMediaType: .video).first, let s = a.tracks(withMediaType: .audio).first,
              let vf = v.formatDescriptions.first.map({ $0 as! CMFormatDescription }), let sf = s.formatDescriptions.first.map({ $0 as! CMFormatDescription }),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(sf)?.pointee else { return }
        let r = v.naturalSize.applying(v.preferredTransform); size = CGSize(width: abs(r.width), height: abs(r.height)); video = v.timeRange.duration.seconds; ok = true
        let atoms = CMFormatDescriptionGetExtension(vf, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any]
        let codec = (atoms?["avcC"] as? Data)?.base64EncodedString() ?? UUID().uuidString // не H.264: только через сжатие
        key = "\(codec) \(v.naturalSize) \(v.preferredTransform) \(v.naturalTimeScale) \(v.nominalFrameRate.rounded()) \(asbd.mFormatID) \(asbd.mSampleRate) \(asbd.mChannelsPerFrame)"
    }
}
final class MergeModel: ObservableObject {
    let files: [URL]
    @Published var chosen: [URL] = []
    @Published var name: String
    @Published var problem = ""
    @Published var length: [URL: Double] = [:]
    @Published var shot: [URL: CGImage] = [:]
    @Published var facts: [URL: Media.Facts] = [:]
    init(_ f: [URL], name: String) {
        files = f; self.name = name
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            for u in f {
                guard self != nil else { return }
                let f = Media.facts(u), img = Media.shot(u, at: f.length * 0.2)
                DispatchQueue.main.async { self?.length[u] = f.length; self?.facts[u] = f; if let img { self?.shot[u] = img } }
            }
        }
    }
    var total: Double { chosen.reduce(0) { $0 + (length[$1] ?? 0) } }
    func add(_ u: URL) { problem = ""; if !chosen.contains(u) { chosen.append(u) } }
    func remove(_ u: URL) { problem = ""; chosen.removeAll { $0 == u } }
    func shift(_ u: URL, _ by: Int) { if let i = chosen.firstIndex(of: u), chosen.indices.contains(i + by) { chosen.swapAt(i, i + by) } }
}
struct MergeView: View {
    @ObservedObject var e: Engine
    @ObservedObject var m: MergeModel
    var body: some View {
        VStack(spacing: 16) {
            HStack(alignment: .top, spacing: 18) {
                column(T("Записи в папке"), T("Нажмите на запись, чтобы добавить её")) {
                    ForEach(m.files, id: \.self) { u in
                        let used = m.chosen.contains(u)
                        Button { m.add(u) } label: { row(u) { Image(systemName: used ? "checkmark.circle.fill" : "plus.circle.fill").font(.title2).foregroundStyle(used ? .green : .white) }.opacity(used ? 0.5 : 1) }
                            .buttonStyle(.plain).disabled(used).accessibilityLabel(T("Добавить \(title(u))"))
                    }
                }
                column(T("Порядок в готовом видео"), T("Стрелки меняют порядок")) {
                    if m.chosen.isEmpty { Text(T("Здесь появятся выбранные записи")).foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.top, 60) }
                    ForEach(Array(m.chosen.enumerated()), id: \.element) { i, u in
                        HStack(spacing: 8) {
                            Text("\(i + 1)").font(.title3.weight(.semibold)).monospacedDigit().frame(width: 24)
                            row(u) {
                                HStack(spacing: 4) {
                                    icon("chevron.up", T("Выше")) { m.shift(u, -1) }.disabled(i == 0)
                                    icon("chevron.down", T("Ниже")) { m.shift(u, 1) }.disabled(i == m.chosen.count - 1)
                                    icon("xmark", T("Убрать")) { m.remove(u) }
                                }
                            }
                        }
                    }
                }
            }
            if !m.problem.isEmpty { Label(m.problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).frame(maxWidth: .infinity, alignment: .trailing) }
            HStack(alignment: .bottom, spacing: 14) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(T("Название нового видео")).font(.callout).foregroundStyle(.secondary)
                    TextField(T("Название"), text: $m.name).textFieldStyle(.roundedBorder).controlSize(.large).labelsHidden()
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text(T("Общая длина")).font(.callout).foregroundStyle(.secondary)
                    Text(clockText(m.total)).font(.title2.weight(.semibold)).monospacedDigit().frame(height: 28)
                }.frame(width: 110, alignment: .leading)
                Button(T("Отмена")) { e.leave { e.merge = nil } }.controlSize(.large).keyboardShortcut(.cancelAction)
                Button { m.problem = e.saveMerge() ?? "" } label: {
                    Text(T("Склеить")).font(.title3.weight(.semibold)).foregroundStyle(.black).frame(width: 150, height: 42)
                        .background(Color(red: 1, green: 0.8, blue: 0.2), in: RoundedRectangle(cornerRadius: 11))
                }.buttonStyle(.plain).disabled(m.chosen.count < 2).opacity(m.chosen.count < 2 ? 0.4 : 1)
            }
            Text(T("Исходные записи останутся целыми")).font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
        }.padding(20)
    }
    func title(_ u: URL) -> String { u.deletingPathExtension().lastPathComponent }
    func column<C: View>(_ t: String, _ sub: String, @ViewBuilder _ c: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(t).font(.title3.weight(.semibold)); Text(sub).font(.callout).foregroundStyle(.secondary)
            ScrollView { VStack(spacing: 8) { c() }.padding(10) }.frame(maxWidth: .infinity, maxHeight: .infinity).background(.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
        }
    }
    func row<C: View>(_ u: URL, @ViewBuilder _ tail: () -> C) -> some View {
        HStack(spacing: 10) {
            ZStack { Color(white: 0.25); if let s = m.shot[u] { Image(decorative: s, scale: 1).resizable().scaledToFill() } }.frame(width: 72, height: 54).clipShape(RoundedRectangle(cornerRadius: 6))
            FileLines(url: u, facts: m.facts[u])
            Spacer(minLength: 4); tail()
        }.padding(8).background(Color(white: 0.17), in: RoundedRectangle(cornerRadius: 10)).contentShape(Rectangle())
    }
    func icon(_ n: String, _ t: String, _ f: @escaping () -> Void) -> some View { Button(action: f) { Image(systemName: n).frame(width: 18, height: 20) }.help(t).accessibilityLabel(t) }
}

final class InfoForm: ObservableObject {
    @Published var info = Info()
    @Published var newTag = ""
    func final() -> Info { addTag(); return info.trimmed() }
    func reset() { info = Info(); newTag = "" }
    func addTag() { for t in Info.split(newTag) where !info.tags.contains(t) { info.tags.append(t) }; newTag = "" }
    func flip(_ t: String) { if info.tags.contains(t) { info.tags.removeAll { $0 == t } } else { info.tags.append(t) } }
    var allTags: [String] { var a = Memory.presets; for t in Memory.list("tags") + info.tags where !a.contains(t) { a.append(t) }; return a }
}
/// Кадр и длина каждой записи для списков
final class Thumbs: ObservableObject {
    @Published var shot: [URL: CGImage] = [:]
    @Published var length: [URL: Double] = [:]
    @Published var facts: [URL: Media.Facts] = [:]
    private var asked = Set<URL>()
    init(_ f: [URL]) { load(f) }
    func forget(_ u: URL) { asked.remove(u) }
    func load(_ f: [URL]) {
        let need = f.filter { !asked.contains($0) }; asked.formUnion(need)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            for u in need {
                guard self != nil else { return }
                let f = Media.facts(u), img = Media.shot(u, at: f.length * 0.2)
                DispatchQueue.main.async { self?.length[u] = f.length; self?.facts[u] = f; if let img { self?.shot[u] = img } }
            }
        }
    }
}
struct FileList: View {
    let files: [URL]
    @ObservedObject var thumbs: Thumbs
    @Binding var selection: URL
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(T("Готовые записи")).font(.title3.weight(.semibold))
            ScrollView {
                VStack(spacing: 4) {
                    ForEach(files, id: \.self) { u in
                        let on = selection == u
                        Button { selection = u } label: {
                            HStack(spacing: 10) {
                                ZStack { Color(white: 0.25); if let s = thumbs.shot[u] { Image(decorative: s, scale: 1).resizable().scaledToFill() } }.frame(width: 64, height: 48).clipShape(RoundedRectangle(cornerRadius: 6))
                                FileLines(url: u, facts: thumbs.facts[u])
                                Spacer(minLength: 0)
                            }.padding(8).background(on ? Color(white: 0.32) : .clear, in: RoundedRectangle(cornerRadius: 8)).contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityAddTraits(on ? .isSelected : [])
                    }
                }.padding(8)
            }.frame(maxHeight: .infinity).background(.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
        }
    }
}
final class InfoEditor: ObservableObject {
    let files: [URL], form = InfoForm(), thumbs: Thumbs, player = AVPlayer()
    @Published var file: URL { didSet { form.reset(); form.info = Info.read(file); base = form.info; show() } }
    var base = Info() // сведения, которые уже лежат в файле или отправлены на запись
    var changed: Bool { form.info.trimmed() != base.trimmed() || !form.newTag.trimmingCharacters(in: .whitespaces).isEmpty }
    @Published var now = 0.0
    @Published var length = 0.0
    @Published var playing = false
    @Published var preparing = false
    @Published var failed = false
    private var watch: Any?
    init(_ f: [URL], volume: Float) {
        files = f; file = f[0]; thumbs = Thumbs(f); form.info = Info.read(f[0]); base = form.info; player.volume = volume
        watch = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 10), queue: .main) { [weak self] t in
            guard let self, self.playing else { return }
            self.now = min(t.seconds, self.length)
            if self.now >= self.length - 0.05 { self.pause() }
        }
        show()
    }
    private func show() {
        pause(); preparing = false; failed = false; now = 0
        let src = file
        if Media.native(src) {
            let a = AVURLAsset(url: src), d = a.duration.seconds
            length = d.isFinite ? d : 0; player.replaceCurrentItem(with: AVPlayerItem(asset: a)); return
        }
        player.replaceCurrentItem(with: nil); length = Media.facts(src).length; preparing = true
        Media.playable(src) { [weak self] u in
            guard let self, self.file == src else { return }
            self.preparing = false
            if let u { self.player.replaceCurrentItem(with: AVPlayerItem(asset: AVURLAsset(url: u))) } else { self.failed = true }
        }
    }
    func pause() { player.pause(); playing = false }
    func toggle() { if playing { return pause() }; if now >= length - 0.1 { go(0) }; playing = true; player.play() }
    func go(_ s: Double) {
        now = min(max(s, 0), length)
        player.seek(to: CMTime(seconds: now, preferredTimescale: 600), toleranceBefore: CMTime(value: 1, timescale: 4), toleranceAfter: CMTime(value: 1, timescale: 4))
    }
    func stop() { pause(); if let w = watch { player.removeTimeObserver(w); watch = nil } }
}
final class FormatModel: ObservableObject {
    @Published var files: [URL]
    let thumbs: Thumbs
    @Published var file: URL { didSet { refresh() } }
    @Published var format = VideoFormat.h265
    @Published var quality = Quality.high { didSet { problem = ""; fix(); probe() } }
    @Published var replace = false
    @Published var problem = ""
    @Published var current: VideoFormat? // формат выбранной записи
    @Published var about = ""
    @Published var sizes: [String: Double] = [:] // примерный размер по пробе; −1, если проба не получилась
    private(set) var facts = Media.Facts()
    private(set) var raw: URL? // исходная запись с адаптера, если она есть: сжимаем из неё
    private var round = 0
    private static let probeQ = DispatchQueue(label: "kassety.probe", qos: .utility)
    init(_ f: [URL]) { files = f; file = f[0]; thumbs = Thumbs(f); refresh() }
    /// После работы список мог измениться: появилась копия или запись заменена
    func update(_ f: [URL], changed: URL) { files = f; thumbs.forget(changed); thumbs.load(f); if f.contains(file) { refresh() } else { file = f[0] } }
    func refresh() {
        problem = ""
        let f = Media.facts(file); facts = f
        current = f.ext == "mkv" ? .mkv : f.ext == "avi" ? .avi : f.video == "hevc" ? .h265 : f.video == "h264" ? .h264 : nil
        about = [f.label, f.sizeText, clockText(f.length), f.rate].filter { !$0.isEmpty }.joined(separator: " · ")
        let mov = file.deletingPathExtension().appendingPathExtension("mov")
        raw = FileManager.default.fileExists(atPath: mov.path) && abs((Engine.duration(mov) ?? -9) - f.length) < 1 ? mov : nil
        fix(); probe()
    }
    /// Тот же формат в том же качестве выбирать незачем
    func off(_ t: VideoFormat) -> Bool { t == current && (quality == .high || t == .mkv) }
    private func fix() { if off(format) { format = current == .h265 ? .h264 : .h265 } }
    /// Меняется только упаковка: в MKV всегда, из MKV в MP4 при том же сжатии и высоком качестве
    func copies(_ t: VideoFormat) -> Bool {
        t == .mkv || (quality == .high && facts.ext == "mkv" && facts.audio == "aac" && ((t == .h264 && facts.video == "h264") || (t == .h265 && facts.video == "hevc")))
    }
    func source(_ t: VideoFormat) -> URL { copies(t) ? file : raw ?? file }
    private func key(_ t: VideoFormat) -> String { "\(file.path)|\(facts.bytes)|\(t.rawValue)|\(quality.rawValue)" }
    /// Считаем размеры для всех вариантов, выбранный первым. Ответы на прежний выбор отбрасываем
    func probe() {
        round += 1
        let mine = round, f = facts, q = quality, src = file
        let todo = ([format] + VideoFormat.allCases.filter { $0 != format }).filter { !off($0) && !copies($0) && sizes[key($0)] == nil }
        let work = todo.map { (key($0), $0.args(source($0), hevc: f.video == "hevc", quality: q), $0.ext) }
        guard f.length > 0, !work.isEmpty else { return }
        FormatModel.probeQ.async { [weak self] in
            func alive() -> Bool { DispatchQueue.main.sync { self?.round == mine } }
            for (k, a, ext) in work {
                guard alive() else { return }
                let size = Media.sample(a, ext: ext, length: f.length, now: src, bytes: f.bytes, alive: alive)
                guard size != nil || alive() else { return }
                DispatchQueue.main.async { self?.sizes[k] = size ?? -1 }
            }
        }
    }
    /// Примерный размер после смены формата и во сколько раз он отличается от нынешнего
    func estimate(_ t: VideoFormat) -> String {
        guard !off(t), facts.bytes > 0 else { return "" }
        let now = Double(facts.bytes)
        guard let size = copies(t) ? now : sizes[key(t)] else { return T("считаю") }
        if size < 0 { return "" }
        let k = size / now, r = (max(k, 1 / k) * 10).rounded() / 10, small = k < 1
        let whole = r == r.rounded(), times = whole ? "\(Int(r))" : String(format: "%.1f", r).localDecimal
        let pct = max(Int((abs(1 - k) * 20).rounded()) * 5, 5), few = !(whole && r >= 5)
        let rel = r < 1.1 ? T("как сейчас") : r < 1.5 ? (small ? T("на \(pct) % меньше") : T("на \(pct) % больше"))
            : small ? (few ? T("в \(times) раза меньше") : T("в \(times) раз меньше")) : (few ? T("в \(times) раза больше") : T("в \(times) раз больше"))
        return "≈ " + Media.sizeText(size) + "\n" + rel
    }
}
struct FormatView: View {
    @ObservedObject var e: Engine
    @ObservedObject var m: FormatModel
    let yellow = Color(red: 1, green: 0.8, blue: 0.2)
    var body: some View {
        VStack(spacing: 16) {
            HStack(alignment: .top, spacing: 20) {
                FileList(files: m.files, thumbs: m.thumbs, selection: $m.file).frame(width: 290)
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(m.file.deletingPathExtension().lastPathComponent).font(.title3.weight(.semibold)).lineLimit(1)
                        Text(T("Сейчас: \(m.about)")).foregroundStyle(.secondary)
                        Text(T("Новый формат")).font(.callout).foregroundStyle(.secondary).padding(.top, 6)
                        ForEach(VideoFormat.allCases) { option($0) }
                        Text(T("Качество картинки")).font(.callout).foregroundStyle(.secondary).padding(.top, 6)
                        Picker(T("Качество картинки"), selection: $m.quality) { ForEach(Quality.allCases) { Text($0.title).tag($0) } }
                            .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 400).disabled(m.format == .mkv)
                        Text(m.format == .mkv ? T("MKV переносит запись как есть, качество остаётся прежним") : m.quality.about).font(.callout).foregroundStyle(.secondary)
                        Text(T("Что сделать со старым файлом")).font(.callout).foregroundStyle(.secondary).padding(.top, 6)
                        Picker(T("Что сделать со старым файлом"), selection: $m.replace) {
                            Text(T("Оставить, новый сохранить рядом")).tag(false)
                            Text(T("Заменить новым")).tag(true)
                        }.pickerStyle(.radioGroup).labelsHidden()
                        Text(m.replace ? T("Старый файл уйдёт в Корзину после проверки нового") : T("Старый файл останется на месте")).font(.callout).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.trailing, 10)
                }
            }
            HStack(spacing: 12) {
                if !m.problem.isEmpty { Label(m.problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).lineLimit(2) }
                else if let c = e.converting { ProgressView(value: c.part).frame(width: 140); Text("\(c.name): \(Int(c.part * 100)) %, \(e.left)").font(.callout).lineLimit(1) }
                else { Text(T("Размер оценивается по пробному сжатию кусков этой записи")).font(.callout).foregroundStyle(.secondary) }
                Spacer()
                Button(T("Готово")) { e.formatter = nil }.controlSize(.large).keyboardShortcut(.cancelAction)
                Button { m.problem = e.startFormat() ?? "" } label: {
                    Text(T("Изменить формат")).font(.title3.weight(.semibold)).foregroundStyle(.black).frame(width: 190, height: 42).background(yellow, in: RoundedRectangle(cornerRadius: 11))
                }.buttonStyle(.plain)
            }
        }.padding(20)
    }
    func option(_ f: VideoFormat) -> some View {
        let on = m.format == f, off = m.off(f), size = m.estimate(f), wait = size == T("считаю")
        return Button { m.format = f; m.problem = "" } label: {
            HStack(spacing: 12) {
                Image(systemName: on ? "largecircle.fill.circle" : "circle").font(.title3).foregroundStyle(on ? yellow : .secondary)
                VStack(alignment: .leading, spacing: 3) {
                    Text(f.title + (m.current == f ? T(", запись сейчас в нём") : "")).fontWeight(.semibold)
                    Text(f.about).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Text(size).font(.callout.weight(wait ? .regular : .semibold)).monospacedDigit().foregroundStyle(wait ? Color.secondary : on ? yellow : .white).multilineTextAlignment(.trailing).fixedSize()
            }.padding(12).background(Color(white: on ? 0.22 : 0.15), in: RoundedRectangle(cornerRadius: 10))
                .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(on ? yellow : .clear, lineWidth: 1.5) }.contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(off).opacity(off ? 0.5 : 1).accessibilityAddTraits(on ? .isSelected : [])
    }
}
struct InfoFields: View {
    @ObservedObject var f: InfoForm
    let yellow = Color(red: 1, green: 0.8, blue: 0.2)
    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            field(T("Дата съёмки")) { TextField(T("1998, 05.1998 или 24.05.1998"), text: $f.info.date) }
            field(T("Город или место")) { TextField(T("Можно несколько через запятую"), text: $f.info.place) }
            past("place", $f.info.place)
            field(T("Кто в кадре")) { TextField(T("Имена через запятую"), text: $f.info.people) }
            past("people", $f.info.people)
            VStack(alignment: .leading, spacing: 6) {
                Text(T("Теги")).font(.callout).foregroundStyle(.secondary)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 112), spacing: 6)], spacing: 6) {
                    ForEach(f.allTags, id: \.self) { t in
                        let on = f.info.tags.contains(t)
                        Button { f.flip(t) } label: {
                            Text(t).lineLimit(1).font(.callout.weight(on ? .semibold : .regular)).foregroundStyle(on ? .black : .white).padding(.horizontal, 8).frame(maxWidth: .infinity, minHeight: 28)
                                .background(on ? yellow : Color(white: 0.26), in: Capsule())
                        }.buttonStyle(.plain).accessibilityAddTraits(on ? .isSelected : [])
                    }
                }
                HStack { TextField(T("Свой тег"), text: $f.newTag).textFieldStyle(.roundedBorder).onSubmit { f.addTag() }; Button(T("Добавить")) { f.addTag() }.disabled(f.newTag.isEmpty) }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(T("Описание")).font(.callout).foregroundStyle(.secondary)
                TextField(T("Что происходит на записи"), text: $f.info.note, axis: .vertical).lineLimit(3...6).textFieldStyle(.roundedBorder)
            }
        }.controlSize(.large)
    }
    func field<C: View>(_ t: String, @ViewBuilder _ c: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 6) { Text(t).font(.callout).foregroundStyle(.secondary); HStack { c() }.textFieldStyle(.roundedBorder) }
    }
    /// То, что уже вводили в это поле: плашка добавляет значение в поле или убирает его
    @ViewBuilder func past(_ k: String, _ v: Binding<String>) -> some View {
        let l = Array(Memory.list(k).prefix(12)), now = Info.split(v.wrappedValue)
        if !l.isEmpty {
            HStack(alignment: .top, spacing: 10) {
                Text(T("Вводили раньше")).font(.callout).foregroundStyle(.secondary).fixedSize().frame(height: 28)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 108), spacing: 6)], alignment: .leading, spacing: 6) {
                    ForEach(l, id: \.self) { w in
                        let on = now.contains(w)
                        Button { v.wrappedValue = (on ? now.filter { $0 != w } : now + [w]).joined(separator: ", ") } label: {
                            Label(w, systemImage: on ? "checkmark" : "plus").lineLimit(1).font(.callout.weight(on ? .semibold : .regular)).foregroundStyle(on ? .black : .white)
                                .padding(.horizontal, 10).frame(maxWidth: .infinity, minHeight: 28).background(on ? yellow : Color(white: 0.26), in: Capsule())
                        }.buttonStyle(.plain).help(on ? T("Убрать из поля") : T("Добавить в поле")).accessibilityAddTraits(on ? .isSelected : [])
                    }
                }
            }.padding(.top, -6)
        }
    }
}
struct InfoView: View {
    @ObservedObject var e: Engine
    @ObservedObject var ed: InfoEditor
    var body: some View {
        VStack(spacing: 16) {
            HStack(alignment: .top, spacing: 20) {
                FileList(files: ed.files, thumbs: ed.thumbs, selection: Binding(get: { ed.file }, set: { new in if new != ed.file { e.leave(T("Перейти без сохранения")) { ed.file = new } } })).frame(width: 290)
                VStack(alignment: .leading, spacing: 8) {
                    Text(ed.file.deletingPathExtension().lastPathComponent).font(.title3.weight(.semibold)).lineLimit(1)
                    GeometryReader { g in // просмотр занимает всё место, что осталось под полями
                        ScrollView { VStack(alignment: .leading, spacing: 12) { InfoFields(f: ed.form); preview(max(150, min(480, g.size.height - 585))) }.padding(.trailing, 10) }
                    }
                }
            }
            HStack(spacing: 12) {
                if let c = e.converting { ProgressView(value: c.part).frame(width: 140); Text(c.name).font(.callout).lineLimit(1) } else { Text(T("Заполняйте только то, что нужно")).font(.callout).foregroundStyle(.secondary) }
                Spacer()
                Button(T("Готово")) { e.leave { e.closeInfo() } }.controlSize(.large).keyboardShortcut(.cancelAction)
                Button { e.saveInfo() } label: {
                    Text(T("Сохранить")).font(.title3.weight(.semibold)).foregroundStyle(.black).frame(width: 150, height: 42).background(Color(red: 1, green: 0.8, blue: 0.2), in: RoundedRectangle(cornerRadius: 11))
                }.buttonStyle(.plain)
            }
        }.padding(20)
    }
    /// Просмотр выбранной записи, чтобы вспомнить, что на ней
    func preview(_ h: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text(T("Просмотр")).font(.callout).foregroundStyle(.secondary).fixedSize()
                Button { ed.toggle() } label: { Image(systemName: ed.playing ? "pause.fill" : "play.fill").frame(width: 22, height: 20) }.accessibilityLabel(ed.playing ? T("Пауза") : T("Смотреть")).disabled(ed.preparing || ed.failed)
                Slider(value: Binding(get: { ed.now }, set: { ed.go($0) }), in: 0...max(ed.length, 1)) { Text(T("Место в записи")) }.labelsHidden()
                Text(T("\(clockText(ed.now)) из \(clockText(ed.length))")).font(.callout).monospacedDigit().foregroundStyle(.secondary).fixedSize()
            }.controlSize(.large)
            PlayerBox(player: ed.player).frame(maxWidth: .infinity).frame(height: h).background(.black).clipShape(RoundedRectangle(cornerRadius: 10)).overlay { PlayerNote(preparing: ed.preparing, failed: ed.failed) }
        }
    }
}

struct Main: View {
    @ObservedObject var e: Engine
    var body: some View {
        ZStack {
            // Экран записи всегда на месте: если убрать живую картинку, macOS перезапускает адаптер, а он после каждого запуска сбивает звук
            capture.opacity(other ? 0 : 1).disabled(other).accessibilityHidden(other)
            Group { if let p = e.pick { PickView(e: e, p: p) } else if let t = e.trim { TrimView(e: e, t: t) } else if let m = e.merge { MergeView(e: e, m: m) } else if let ed = e.editor { InfoView(e: e, ed: ed) } else if let m = e.formatter { FormatView(e: e, m: m) } }
                .frame(maxWidth: .infinity, maxHeight: .infinity).background(Color(red: 0.09, green: 0.09, blue: 0.11)).id(e.lang)
        }
        .disabled(e.naming != nil || e.leaving != nil || e.sourceOpen)
        .frame(minWidth: 780, minHeight: 700)
        .background(Color(red: 0.09, green: 0.09, blue: 0.11))
        .overlay { if let a = e.naming { NameSheet(e: e, a: a) } }
        .overlay(alignment: .bottomTrailing) { if other, e.trim == nil, let t = e.toast { toast(t).padding(.bottom, 66) } } // в обрезке уведомление рисует сам экран: внизу там кнопки
        .overlay { if e.sourceOpen { SourceSheet(e: e) } }
        .overlay { if let l = e.leaving { LeaveSheet(e: e, l: l) } }
        .overlay { if e.closing { closingView } }
        .preferredColorScheme(.dark)
    }
    var other: Bool { e.screenOpen }
    /// Заставка вместо синего экрана, пока с магнитофона ничего не идёт
    static let splash = Bundle.main.url(forResource: "splash", withExtension: "jpg").flatMap { NSImage(contentsOf: $0) }
    var capture: some View {
        VStack(spacing: 0) {
            ZStack {
                Color.black
                Preview(session: e.session)
                // во время записи показываем то, что пишется, даже если это синий экран
                if !e.recording, !e.ready || e.stats.signal == .blue, let s = Main.splash { Color.black.overlay { Image(nsImage: s).resizable().scaledToFill() }.clipped() }
                // поверх заставки подпись узкой полосой внизу, чтобы не закрывать картинку
                let low = Main.splash != nil && !e.recording
                Group {
                    if !e.ready { notice("cable.connector", e.problem, "", low, !e.camUID.isEmpty && e.micUID.isEmpty ? T("Выбрать устройство") : "") { e.openSource() } }
                    else if e.stats.signal == .blue { notice("play.slash", T("Нет сигнала с магнитофона"), T("Нажмите Play и проверьте жёлтый кабель"), low) }
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: low ? .bottomLeading : .center) // слева: справа внизу появляются уведомления
            }
            .aspectRatio(4 / 3, contentMode: .fit).frame(maxWidth: .infinity, maxHeight: .infinity).background(.black)
            .overlay(alignment: .topLeading) { if e.recording { badge } }
            .overlay(alignment: .bottomTrailing) { if let t = e.toast { toast(t) } }
            controls
        }
    }
    var closingView: some View {
        ZStack {
            Color.black.opacity(0.8)
            VStack(spacing: 14) {
                Label(T("Работа ещё идёт"), systemImage: "exclamationmark.triangle.fill").font(.title2.weight(.semibold)).symbolRenderingMode(.multicolor)
                Text(e.converting?.name ?? T("Сохраняю запись")).font(.title3).multilineTextAlignment(.center).frame(maxWidth: 420)
                if let c = e.converting {
                    ProgressView(value: c.part).frame(width: 340)
                    Text("\(Int(c.part * 100)) %, \(e.left)" + (e.waiting > 0 ? T(", в очереди ещё \(e.waiting)") : "")).monospacedDigit()
                } else { ProgressView().controlSize(.small) }
                Text(T("Приложение закроется само, когда закончит")).foregroundStyle(.white.opacity(0.8))
                Text(T("Если прервать, недоделанный файл пропадёт, исходные записи останутся")).font(.callout).foregroundStyle(.white.opacity(0.6))
                HStack(spacing: 12) {
                    Button(T("Остаться в приложении")) { e.closing = false }.keyboardShortcut(.cancelAction)
                    Button(T("Прервать и закрыть")) { e.quitNow() }.disabled(e.converting == nil)
                }.controlSize(.large).padding(.top, 8)
            }.foregroundStyle(.white).padding(34).background(Color(white: 0.16), in: RoundedRectangle(cornerRadius: 18))
        }
    }
    var badge: some View {
        HStack(spacing: 8) { Circle().fill(.red).frame(width: 11, height: 11); Text(clockText(e.stats.elapsed)).font(.system(size: 20, weight: .semibold)).monospacedDigit() }
            .padding(.horizontal, 14).padding(.vertical, 8).background(.black.opacity(0.7), in: Capsule()).padding(16)
    }
    @ViewBuilder func notice(_ icon: String, _ title: String, _ sub: String, _ low: Bool = false, _ button: String = "", _ action: @escaping () -> Void = {}) -> some View {
        if low {
            HStack(spacing: 12) {
                Image(systemName: icon).font(.title2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline)
                    if !sub.isEmpty { Text(sub).font(.callout).foregroundStyle(.white.opacity(0.8)) }
                }
                if !button.isEmpty { Button(button, action: action).controlSize(.large).padding(.leading, 6) }
            }.foregroundStyle(.white).padding(.horizontal, 18).padding(.vertical, 12).background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 14)).padding(18)
        } else {
            VStack(spacing: 10) {
                Image(systemName: icon).font(.system(size: 38)); Text(title).font(.title2.weight(.semibold))
                if !sub.isEmpty { Text(sub).foregroundStyle(.white.opacity(0.8)) }
                if !button.isEmpty { Button(button, action: action).controlSize(.large) }
            }.multilineTextAlignment(.center).foregroundStyle(.white).padding(28).background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 16)).padding(30)
        }
    }
    func toast(_ t: Toast) -> some View { ToastBox(e: e, t: t) }
    var status: String {
        if e.recording {
            let left = e.stopAfter > 0 ? T(", остановится через \(clockText(max(e.stopAfter - e.stats.elapsed, 0)))") : ""
            return (e.stats.lost + e.stats.gaps == 0 ? T("Запись идёт без потерь") : T("Потеряно фрагментов: \(e.stats.lost), разрывов: \(e.stats.gaps)")) + left
        }
        if e.stopChoice < 0 { return e.stopAfter > 0 ? T("Запись остановится сама через \(clockText(e.stopAfter))") : T("Автостоп: введите часы или минуты") }
        return T("Свободно \(Int(e.freeGB)) ГБ, около \(Int(e.freeGB / 4)) ч")
    }
    var controls: some View {
        VStack(spacing: 16) {
            Meter(peak: e.ready ? e.stats.peak : -90)
            HStack(alignment: .bottom, spacing: 14) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(T("Название кассеты")).font(.callout).foregroundStyle(.secondary)
                    TextField(T("Название кассеты"), text: $e.name).textFieldStyle(.roundedBorder).controlSize(.large).labelsHidden()
                }.disabled(e.recording)
                Button { e.infoOpen.toggle() } label: { Label(e.form.info.filled > 0 ? T("Сведения: \(e.form.info.filled)") : T("Сведения"), systemImage: "tag") }.controlSize(.large)
                    .popover(isPresented: Binding(get: { e.infoOpen }, set: { e.infoOpen = $0 }), arrowEdge: .top) {
                        VStack(alignment: .leading, spacing: 14) {
                            Text(e.recording ? T("Сведения об этой записи") : T("Сведения о следующей записи")).font(.title3.weight(.semibold))
                            InfoFields(f: e.form)
                        }.padding(20).frame(width: 460)
                    }
                VStack(alignment: .leading, spacing: 5) {
                    Text(T("Автостоп")).font(.callout).foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        Picker(T("Автостоп"), selection: $e.stopChoice) {
                            Text(T("Выключен")).tag(0.0)
                            ForEach([0.5, 1, 1.5, 2, 3, 4], id: \.self) { h in Text(T("Через \(h.formatted(.number.locale(Locale(identifier: "ru")))) ч")).tag(h * 3600) }
                            Divider()
                            Text(T("Своё время")).tag(-1.0)
                        }.labelsHidden().frame(width: 140)
                        if e.stopChoice < 0 {
                            TextField("0", text: $e.stopHours).frame(width: 40).multilineTextAlignment(.trailing).accessibilityLabel(T("Часы до остановки"))
                            Text(T("ч")).fixedSize()
                            TextField("0", text: $e.stopMinutes).frame(width: 46).multilineTextAlignment(.trailing).accessibilityLabel(T("Минуты до остановки"))
                            Text(T("мин")).fixedSize()
                        }
                    }.textFieldStyle(.roundedBorder).controlSize(.large)
                }
                Button { e.recording ? e.stop() : e.start() } label: {
                    Label(e.finishing ? T("Сохраняю…") : e.recording ? T("Остановить") : T("Записать"), systemImage: e.recording ? "stop.fill" : "record.circle")
                        .font(.title3.weight(.semibold)).foregroundStyle(.white).frame(width: 170, height: 46)
                        .background(e.recording ? Color(white: 0.32) : Color(red: 0.80, green: 0.13, blue: 0.13), in: RoundedRectangle(cornerRadius: 11))
                }.buttonStyle(.plain).keyboardShortcut("r").disabled(!e.ready && !e.recording || e.finishing).opacity(e.ready || e.recording ? 1 : 0.45)
            }
            HStack(spacing: 22) {
                slider(T("Колонки"), "speaker.wave.2", $e.volume, 0...1, "\(Int(e.volume * 100)) %")
                slider(T("Усиление"), "dial.medium", $e.gain, 2...44, T("\(Int(e.gain)) дБ"))
                Toggle(T("Сразу делать MP4"), isOn: $e.makeMP4).toggleStyle(.checkbox).fixedSize()
            }
            if let c = e.converting {
                HStack(spacing: 12) {
                    Text(c.name).lineLimit(1)
                    ProgressView(value: c.part)
                    Text("\(Int(c.part * 100)) %, \(e.left)").monospacedDigit().fixedSize()
                }.font(.callout.weight(.medium))
            }
            if e.noTools {
                HStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.title3).foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(T("Не установлен ffmpeg")).fontWeight(.semibold)
                        Text(T("Запись работает. MP4, обрезка, склейка и смена формата ждут установки: в Терминале brew install ffmpeg")).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    Button(T("Скопировать команду")) { e.copyInstall() }
                    Button(T("Проверить снова")) { e.checkTools(loud: true) }
                }.padding(12).background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            }
            HStack(spacing: 10) {
                Text(T("Готовые записи")).foregroundStyle(.secondary)
                Button { e.openTrim() } label: { Label(T("Обрезать"), systemImage: "scissors") }.disabled(e.recording || e.finishing)
                Button { e.openMerge() } label: { Label(T("Склеить"), systemImage: "rectangle.stack.badge.plus") }.disabled(e.recording || e.finishing)
                Button { e.openInfo() } label: { Label(T("Изменить сведения"), systemImage: "tag") }.disabled(e.recording || e.finishing)
                Button { e.openFormat() } label: { Label(T("Формат"), systemImage: "arrow.triangle.2.circlepath") }.disabled(e.recording || e.finishing)
                Spacer()
                Button { e.openSource() } label: { Label(T("Устройство записи"), systemImage: "cable.connector") }.disabled(e.recording || e.finishing)
            }.font(.callout)
            HStack(spacing: 12) {
                Text(status).lineLimit(1).fixedSize().foregroundStyle(e.recording && e.stats.lost + e.stats.gaps > 0 ? .orange : .secondary)
                if !e.pending.isEmpty, !e.recording { Button(T("Доделать MP4: \(e.pending.count)")) { e.makePending() } }
                Spacer()
                Picker("", selection: $e.lang) { ForEach(Lang.allCases, id: \.self) { l in Text(verbatim: l.title).tag(l) } }.pickerStyle(.segmented).labelsHidden().fixedSize().help(T("Язык интерфейса"))
                Button { NSWorkspace.shared.open(e.folder) } label: { Label(placeText(e.folder), systemImage: "folder").lineLimit(1).truncationMode(.middle) }
                    .buttonStyle(.plain).foregroundStyle(.secondary).help(T("Папка для записей. Нажмите, чтобы открыть её в Finder; сменить папку можно в меню «Файл»")).accessibilityLabel(T("Папка для записей: \(placeText(e.folder))"))
            }.font(.callout)
        }.padding(20).id(e.lang) // при смене языка подписи перерисовываются, живая картинка остаётся на месте
    }
    func slider(_ t: String, _ icon: String, _ v: Binding<Double>, _ r: ClosedRange<Double>, _ text: String) -> some View {
        HStack(spacing: 8) { Label(t, systemImage: icon).fixedSize(); Slider(value: v, in: r) { Text(t) }.labelsHidden(); Text(text).monospacedDigit().foregroundStyle(.secondary).frame(width: 46, alignment: .trailing) }
    }
}

final class Delegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuItemValidation {
    let engine = Engine()
    // Меню «Файл»
    @objc func chooseFolder(_ s: Any?) { engine.chooseFolder() }
    @objc func showFiles(_ s: Any?) { engine.showFiles() }
    @objc func menuSource(_ s: Any?) { engine.openSource() }
    @objc func pickLang(_ i: NSMenuItem) { if let r = i.representedObject as? String, let l = Lang(rawValue: r) { engine.lang = l } }
    /// Меню строится заново при смене языка
    func buildMenu() {
        let bar = NSMenu(), app = NSMenuItem(), edit = NSMenuItem(), m = NSMenu(), em = NSMenu(title: T("Правка"))
        m.addItem(withTitle: T("Завершить «Кассеты»"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        for (t, s, k) in [(T("Вырезать"), "cut:", "x"), (T("Копировать"), "copy:", "c"), (T("Вставить"), "paste:", "v"), (T("Выбрать всё"), "selectAll:", "a")] { em.addItem(withTitle: t, action: Selector((s)), keyEquivalent: k) }
        let file = NSMenuItem(), fm = NSMenu(title: T("Файл"))
        func add(_ t: String, _ s: Selector, _ k: String, shift: Bool = false) {
            let i = fm.addItem(withTitle: t, action: s, keyEquivalent: k); i.target = self
            if shift { i.keyEquivalentModifierMask = [.command, .shift] }
        }
        add(T("Папка для записей…"), #selector(Delegate.chooseFolder(_:)), "o")
        add(T("Показать записи в Finder"), #selector(Delegate.showFiles(_:)), "r", shift: true)
        add(T("Устройство записи…"), #selector(Delegate.menuSource(_:)), "d")
        fm.addItem(.separator())
        add(T("Обрезать запись…"), #selector(Delegate.menuTrim(_:)), "t")
        add(T("Склеить записи…"), #selector(Delegate.menuMerge(_:)), "j")
        add(T("Изменить сведения…"), #selector(Delegate.menuInfo(_:)), "i")
        add(T("Сменить формат…"), #selector(Delegate.menuFormat(_:)), "e")
        file.submenu = fm
        app.submenu = m; edit.submenu = em; bar.addItem(app); bar.addItem(file); bar.addItem(edit)
        let lang = NSMenuItem(), lm = NSMenu(title: T("Язык"))
        for l in Lang.allCases {
            let i = lm.addItem(withTitle: l.title, action: #selector(Delegate.pickLang(_:)), keyEquivalent: ""); i.target = self; i.representedObject = l.rawValue; i.state = l == Lang.current ? .on : .off
        }
        lang.submenu = lm; bar.addItem(lang); NSApp.mainMenu = bar
    }
    @objc func menuTrim(_ s: Any?) { engine.openTrim() }
    @objc func menuMerge(_ s: Any?) { engine.openMerge() }
    @objc func menuInfo(_ s: Any?) { engine.openInfo() }
    @objc func menuFormat(_ s: Any?) { engine.openFormat() }
    func validateMenuItem(_ i: NSMenuItem) -> Bool {
        i.action == #selector(showFiles(_:)) || i.action == #selector(pickLang(_:)) || (!engine.recording && !engine.finishing && !engine.screenOpen && engine.naming == nil && engine.leaving == nil && !engine.sourceOpen)
    }
    var window: NSWindow!
    func applicationWillTerminate(_ n: Notification) { Media.clearView(wait: true) }
    func applicationDidFinishLaunching(_ n: Notification) {
        Media.clearView(wait: true)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 850), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = T("Кассеты"); window.isReleasedWhenClosed = false; window.delegate = self
        engine.onLang = { [weak self] in self?.buildMenu(); self?.window.title = T("Кассеты") }
        window.contentView = NSHostingView(rootView: Main(e: engine))
        if let s = NSScreen.main { window.setContentSize(NSSize(width: 860, height: min(850, s.visibleFrame.height - 40))) }
        window.center(); window.makeKeyAndOrderFront(nil); window.makeFirstResponder(nil); NSApp.activate()
        if ProcessInfo.processInfo.environment["VHS_SELFTEST"] != nil { selftest() }
    }
    // Окно закрывается только вместе с приложением, поэтому потеряться не может
    func windowShouldClose(_ w: NSWindow) -> Bool { NSApp.terminate(nil); return false }
    func applicationShouldHandleReopen(_ a: NSApplication, hasVisibleWindows: Bool) -> Bool { window.deminiaturize(nil); window.makeKeyAndOrderFront(nil); return false }
    func applicationShouldTerminate(_ a: NSApplication) -> NSApplication.TerminateReply {
        if engine.mayQuit() { return .terminateNow }
        window.deminiaturize(nil); window.makeKeyAndOrderFront(nil); NSApp.activate() // вопрос должен оказаться перед глазами, даже если выходили из Dock
        return .terminateCancel
    }
    /// Проверка без рук: VHS_SELFTEST=<папка> пишет 10 секунд, делает MP4 и выходит
    func selftest() {
        func at(_ s: Double, _ f: @escaping () -> Void) { DispatchQueue.main.asyncAfter(deadline: .now() + s, execute: f) }
        print("window", window.windowNumber); fflush(stdout)
        func snap(_ n: String) { // интерфейс без живой картинки: её рисует система
            guard let v = self.window.contentView, let b = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
            v.cacheDisplay(in: v.bounds, to: b)
            try? b.representation(using: .png, properties: [:])?.write(to: self.engine.folder.appendingPathComponent(n + ".png"))
        }
        func whenReady(_ f: @escaping () -> Void) { if engine.ready { f() } else { at(0.2) { whenReady(f) } } }
        switch ProcessInfo.processInfo.environment["VHS_SELFTEST_QUIT"] {
        case "stop": // своё время автостопа: 0 ч и 0,1 мин
            whenReady {
                self.engine.makeMP4 = false; self.engine.stopChoice = -1; self.engine.stopHours = "0"; self.engine.stopMinutes = "0,1"
                at(0.5) { snap("ui-before"); self.engine.start() }
                at(3.5) { snap("ui-rec"); print("идёт", self.engine.recording, "автостоп", self.engine.stopAfter) }
                at(8.5) { print("идёт", self.engine.recording, "прошло", self.engine.stats.elapsed, "сообщение", self.engine.toast?.text ?? "-")
                    self.engine.stopMinutes = "45"; self.engine.stopHours = "1"; print("1 ч 45 мин =", self.engine.stopAfter); self.engine.stopMinutes = "абв"; self.engine.stopHours = ""; print("мусор =", self.engine.stopAfter)
                    snap("ui-after"); fflush(stdout); exit(0) }
            }; return
        case "rec": // крестик посреди записи
            whenReady { self.engine.start(); self.window.perform(#selector(NSWindow.performClose(_:)), with: nil, afterDelay: 6) }; return
        case "info":
            at(1) { self.engine.openInfo(); let f = self.engine.editor!.form
                f.info = Info(date: "24.5.1998", place: "Тестоград, Дача", people: "Аня, Боря", tags: ["Семья"], note: "Первая строка\nвторая = строка; 'кавычки'"); f.newTag = "Рыбалка" }
            at(1.3) { self.engine.editor!.go(4); self.engine.editor!.toggle() }
            at(2) { let ed = self.engine.editor!; print("превью: длина", ed.length, "играет", ed.playing, "плеер на", ed.player.currentTime().seconds, "кадров в списке", ed.thumbs.shot.count)
                snap("ui-info"); self.engine.saveInfo() }
            at(6) { let f = self.engine.editor!.files[0]; print("прочитано", Info.read(f)); self.engine.closeInfo()
                for d in ["Май 2005", "24 мая 1998", "1998-05-24", "05.1998", "лето 1999", "сент. 2001", "May 2005", "24 Sep 1998", "вчера"] { print(" дата «\(d)» →", Info(date: d).when.map { "\($0.y)-\($0.m ?? 0)-\($0.d ?? 0)" } ?? "нет") } }
            at(7) { fflush(stdout); if !self.engine.ready { print("адаптер не подключён, запись со сведениями не проверяется"); fflush(stdout); exit(0) }; whenReady {
                self.engine.form.info = Info(date: "лето 1999", place: "Тестоград", tags: ["Школа"]); print("сдвиг звука", self.engine.audioShift); self.engine.start()
                at(1) { snap("ui-main") }
                self.window.perform(#selector(NSWindow.performClose(_:)), with: nil, afterDelay: 6); fflush(stdout) } }
            return
        case "mp4": // крестик дважды во время обработки
            at(2) { self.engine.makePending() }
            at(3.5) { snap("ui-mp4") }
            for t in [4.0, 5.0] { window.perform(#selector(NSWindow.performClose(_:)), with: nil, afterDelay: t) }
            at(5.5) { snap("ui-closing"); print("visible", self.window.isVisible, "closing", self.engine.closing); fflush(stdout) }; return
        case "cut": // убрать два куска из середины и подрезать края: разрезы и нажатия на куски
            at(1.5) { self.engine.openTrim(); self.engine.startTrim(self.engine.pick!.files[0]); let t = self.engine.trim!; t.setStart(5); t.setEnd(50)
                for s in [30.0, 35, 20, 10] { t.go(s); t.split() }
                t.set(2, gone: true); t.set(4, gone: true); t.go(42); t.split(); print("с лишним разрезом кусков", t.gone.count); t.undo() }
            at(3) { snap("ui-cut"); let t = self.engine.trim!; print("разрезы", t.marks, "убрано", t.cuts, "останется", t.left, "куски", t.kept); t.go(9); t.playPart() }
            at(3.3) { self.engine.trim!.go(9.5) }
            at(5.5) { let t = self.engine.trim!; print("после куска 10–20 плеер на", t.now, "играет", t.playing); self.engine.saveTrim(); self.engine.confirmName(); fflush(stdout)
                NSApp.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0.5) }
            return
        case "kinds": // MKV и AVI во всех списках: сведения, просмотр, обрезка, склейка, смена формата обратно
            func wait(_ f: @escaping () -> Void) { if self.engine.busy { at(0.3) { wait(f) } } else { f() } }
            func until(_ c: @escaping () -> Bool, _ f: @escaping () -> Void) { if c() { f() } else { at(0.2) { until(c, f) } } }
            func named(_ l: [URL], _ n: String) -> URL { l.first { $0.lastPathComponent == n }! }
            func step4() {
                self.engine.openFormat(); let m = self.engine.formatter!
                m.file = named(m.files, "а.mkv"); print("mkv сейчас:", m.about, "| оценки:", VideoFormat.allCases.map { m.estimate($0) })
                m.format = .h264; print("mkv → MP4 H.264:", self.engine.startFormat() ?? self.engine.confirmName() ?? "начато")
                m.file = named(m.files, "б.avi"); print("avi сейчас:", m.about, "| оценки:", VideoFormat.allCases.map { m.estimate($0) })
                m.format = .h265; m.replace = true; print("avi → H.265 с заменой:", self.engine.startFormat() ?? self.engine.confirmName() ?? "начато")
                at(1) { snap("ui-kinds-format") }
                at(1.5) { wait { print("итог:", self.engine.formatter?.files.map(\.lastPathComponent) ?? [], "сообщение:", self.engine.toast?.text ?? "-"); fflush(stdout); exit(0) } }
            }
            func step3() {
                self.engine.openMerge(); let m = self.engine.merge!
                for n in ["б.avi", "а.mkv", "г.mp4"] { m.add(named(m.files, n)) }
                m.name = "всё вместе"
                at(1.2) { snap("ui-kinds-merge"); print("склейка:", self.engine.saveMerge() ?? "начата"); at(0.5) { wait { step4() } } }
            }
            func step2() {
                self.engine.openTrim(); self.engine.startTrim(self.engine.pick!.files[0]); let t = self.engine.trim!
                t.file = named(t.files, "а.mkv")
                until({ !t.preparing }) { at(1.5) {
                    print("обрезка mkv: не получился", t.failed, "длина", t.length, "кадров ленты", t.tiles.count); snap("ui-kinds-trim")
                    t.setEnd(15); t.setStart(5); self.engine.saveTrim(); self.engine.confirmName()
                    at(0.5) { wait { step3() } } } }
            }
            at(1) { self.engine.openInfo(); let ed = self.engine.editor!
                print("в списке:", ed.files.map(\.lastPathComponent))
                ed.file = named(ed.files, "б.avi")
                until({ !ed.preparing }) {
                    print("просмотр avi: не получился", ed.failed, "длина", ed.length, "дорожек", ed.player.currentItem?.asset.tracks.count ?? -1)
                    ed.go(3); ed.toggle()
                    at(1.2) {
                        print("плеер на", ed.player.currentTime().seconds, "кадров в списке", ed.thumbs.shot.count)
                        for u in ed.files { print("  ", u.lastPathComponent, "→", ed.thumbs.facts[u].map { clockText($0.length) + " · " + $0.sizeText + " | " + $0.line } ?? "нет") }
                        snap("ui-kinds-info")
                        ed.form.info = Info(date: "Май 2005", place: "Омск", people: "Аня", tags: ["Школа"], note: "строка 1\nстрока 2"); self.engine.saveInfo()
                        at(0.5) { wait {
                            print("avi прочитано:", Info.read(ed.file)); ed.file = named(ed.files, "а.mkv")
                            ed.form.info = Info(date: "24.05.1998", place: "Дача", tags: ["Семья"], note: "mkv"); self.engine.saveInfo()
                            at(0.5) { wait { print("mkv прочитано:", Info.read(ed.file)); self.engine.closeInfo(); step2() } } } }
                    } } }
            return
        case "quality": // снижение качества: оценка по пробе против настоящего размера
            func wait(_ f: @escaping () -> Void) { if self.engine.busy { at(0.3) { wait(f) } } else { f() } }
            func until(_ c: @escaping () -> Bool, _ f: @escaping () -> Void) { if c() { f() } else { at(0.2) { until(c, f) } } }
            at(1) { self.engine.openFormat(); let m = self.engine.formatter!, t0 = Date()
                m.file = m.files.first { $0.lastPathComponent == "а.mp4" }!
                func ready() -> Bool { !VideoFormat.allCases.contains { m.estimate($0) == "считаю" } }
                func show(_ t: String) { print(t, String(format: "(%.1f с)", Date().timeIntervalSince(t0)), VideoFormat.allCases.map { $0.rawValue + ": " + m.estimate($0).replacingOccurrences(of: "\n", with: ", ") }) }
                print("сейчас:", m.about, "| исходник:", m.raw?.lastPathComponent ?? "нет")
                at(0.3) { snap("ui-quality-wait") }
                until(ready) { show("высокое")
                    m.quality = .medium
                    until(ready) { show("среднее"); m.format = .h265; print("H.265 среднее:", self.engine.startFormat() ?? self.engine.confirmName() ?? "начато")
                        m.quality = .low
                        until(ready) { show("экономное"); snap("ui-quality")
                            m.format = .h264; print("H.264 экономное:", self.engine.startFormat() ?? self.engine.confirmName() ?? "начато")
                            m.format = .avi; print("AVI экономное:", self.engine.startFormat() ?? self.engine.confirmName() ?? "начато")
                            at(0.5) { wait {
                                for u in self.engine.formatter!.files { print("  ", u.lastPathComponent, Media.sizeText(Double(Media.facts(u).bytes))) }
                                fflush(stdout); exit(0) } } } } } }
            return
        case "format": // копия в H.265, копия в MKV, замена на AVI
            func wait(_ f: @escaping () -> Void) { if self.engine.busy { at(0.3) { wait(f) } } else { f() } }
            at(1) { self.engine.openFormat(); let m = self.engine.formatter!
                print("сейчас:", m.about, "| выбран", m.format.title); print("H.265 копия:", self.engine.startFormat() ?? self.engine.confirmName() ?? "начато")
                m.format = .mkv; print("MKV копия:", self.engine.startFormat() ?? self.engine.confirmName() ?? "начато")
                m.format = .h264; print("тот же формат:", self.engine.startFormat() ?? self.engine.confirmName() ?? "начато") }
            at(1.6) { snap("ui-format") }
            at(2) { wait { let m = self.engine.formatter!
                print("после копий в списке:", m.files.map(\.lastPathComponent))
                m.file = m.files.first { $0.lastPathComponent.hasPrefix("б") }!; m.format = .avi; m.replace = true; print("AVI с заменой:", self.engine.startFormat() ?? self.engine.confirmName() ?? "начато")
                at(0.5) { wait { print("после замены в списке:", self.engine.formatter?.files.map(\.lastPathComponent) ?? [], "сообщение:", self.engine.toast?.text ?? "-"); fflush(stdout); exit(0) } } } }
            return
        case "name": // окно с названием копии: занятое имя, своё имя
            func wait(_ f: @escaping () -> Void) { if self.engine.busy { at(0.3) { wait(f) } } else { f() } }
            at(1) { self.engine.openFormat(); let m = self.engine.formatter!; m.format = .mkv
                print("запуск:", self.engine.startFormat() ?? "ждём название", "| предложено:", self.engine.naming?.name ?? "-", self.engine.naming?.ext ?? "-", "| в очереди работа:", self.engine.busy)
                at(0.5) { snap("ui-name")
                    self.engine.naming!.name = "занято"; print("занятое имя:", self.engine.confirmName() ?? "принято")
                    at(0.3) { snap("ui-name-busy")
                        self.engine.naming!.name = "  моя копия.MKV "; print("своё имя:", self.engine.confirmName() ?? "принято", "| окно закрыто:", self.engine.naming == nil)
                        at(0.5) { wait { print("файлы:", ((try? FileManager.default.contentsOfDirectory(atPath: self.engine.folder.path)) ?? []).filter { !$0.hasPrefix(".") && !$0.hasSuffix(".png") }.sorted()); fflush(stdout); exit(0) } } } } }
            return
        case "shots": // экраны для README: печатает «shot имя», окно в этот момент снимает app/shots.sh
            let e = engine, ru = Lang.current == .ru
            func shot(_ n: String) { print("shot", n); fflush(stdout) }
            func until(_ c: @escaping () -> Bool, _ f: @escaping () -> Void) { if c() { f() } else { at(0.2) { until(c, f) } } }
            func file(_ n: Int, _ list: [URL]) -> URL { list.first { $0.deletingPathExtension().lastPathComponent == T("Кассета \(n)") } ?? list[0] }
            // подсказки «Вводили раньше» в проверочных настройках: вместо следов прежних проверок демо-значения
            store.set(ru ? ["Дача", "Сочи", "Школа"] : ["Country house", "Seaside", "School"], forKey: "memory.place")
            store.set(ru ? ["Мама", "Папа", "Бабушка", "Дедушка"] : ["Mom", "Dad", "Grandma", "Grandpa"], forKey: "memory.people"); store.removeObject(forKey: "memory.tags")
            at(2) { e.stageIdle() }
            at(2.8) { shot("main") }
            at(3.6) { e.openSource() }
            at(4.6) { e.cams = [Source(id: "c", name: "USB2.0 PC CAMERA")]; e.mics = [Source(id: "m0", name: ru ? "Микрофон MacBook Pro" : "MacBook Pro Microphone"), Source(id: "m", name: "USB2.0 MIC")]; e.camMark = "c"; e.micMark = "m" }
            at(5.1) { shot("source") }
            at(5.8) { e.sourceOpen = false; e.openTrim(); e.startTrim(file(1, e.pick!.files)) }
            at(7.6) { let t = e.trim!; for s in [12.0, 40, 52, 80] { t.go(s); t.split() }; t.set(2, gone: true); t.set(4, gone: true); t.go(31) }
            at(9.8) { shot("trim") }
            at(10.6) { e.closeTrim(); e.openInfo(); let ed = e.editor!; ed.file = file(1, ed.files)
                ed.form.info = ru ? Info(date: "Лето 1998", place: "Дача", people: "Мама, папа, бабушка", tags: ["Семья", "Отпуск"], note: "Первая кассета из коробки")
                    : Info(date: "Summer 1998", place: "Country house", people: "Mom, Dad, Grandma", tags: ["Family", "Vacation"], note: "The first tape from the box")
                ed.go(24) }
            at(12.8) { shot("info") }
            at(13.6) { e.closeInfo(); e.openMerge(); let m = e.merge!; for n in [2, 1] { m.add(file(n, m.files)) }; m.name = ru ? "Обе кассеты" : "Both tapes" }
            at(15.4) { shot("merge") }
            at(16.2) { e.merge = nil; e.openFormat(); let m = e.formatter!; m.file = file(1, m.files); m.quality = .medium
                at(1) { until({ !VideoFormat.allCases.contains { m.estimate($0) == T("считаю") } }) { at(0.8) { shot("format"); at(1.2) { exit(0) } } } } }
            return
        case "source": // выбор устройства: подбор звука к картинке, окно выбора, запоминание, полоса про ffmpeg
            let a = Source(id: "c1", name: "USB2.0 PC CAMERA"), b = Source(id: "c2", name: "AV TO USB2.0", linked: ["m3"]), c = Source(id: "c3", name: "USB Video")
            let mics = [Source(id: "m0", name: "Микрофон MacBook Pro"), Source(id: "m1", name: "Plugable Audio"), Source(id: "m2", name: "USB2.0 MIC"), Source(id: "m3", name: "Digital Audio"), Source(id: "m4", name: "USB Audio Device")]
            func n(_ s: Source?) -> String { s?.name ?? "нет" }
            print("картинка: без выбора →", n(Sources.cam([c, a, b], saved: nil)), "| выбрана c2 →", n(Sources.cam([c, a, b], saved: "c2")), "| выбранной нет →", n(Sources.cam([c, b], saved: "zz")), "| пусто →", n(Sources.cam([], saved: nil)))
            print("звук: к знакомому адаптеру →", n(Sources.mic(mics, for: a, saved: nil)), "| по связи →", n(Sources.mic(mics, for: b, saved: nil)), "| по слову →", n(Sources.mic(mics, for: c, saved: nil)),
                  "| выбран вручную →", n(Sources.mic(mics, for: a, saved: "m1")), "| только чужие →", n(Sources.mic(Array(mics.prefix(2)), for: a, saved: nil)), "| два похожих →", n(Sources.mic(mics + [Source(id: "m5", name: "USB Audio 2")], for: c, saved: nil)))
            at(2) { print("ffmpeg:", Engine.ffmpeg, "| нет инструментов:", self.engine.noTools, "| готов:", self.engine.ready, "|", self.engine.problem, "| настоящие устройства:", self.engine.cams.map(\.name), self.engine.mics.map(\.name))
                snap("ui-source-main"); self.engine.openTrim(); print("обрезка:", self.engine.pick == nil ? "не открылась, «\(self.engine.toast?.text ?? "-")»" : "открылась"); self.engine.pick = nil; self.engine.toast = nil
                self.engine.openSource() }
            at(2.6) { snap("ui-source-real"); if let m = self.engine.mics.last { self.engine.pick(mic: m.id); print("звук без адаптера:", m.name, "| отмечен:", self.engine.micMark == m.id, "| запомнен:", store.string(forKey: "mic") == m.id) } }
            at(2.9) { print("после поиска отметка на месте:", !self.engine.micMark.isEmpty, "|", self.engine.problem); snap("ui-source-picked"); store.removeObject(forKey: "mic")
                self.engine.cams = [a, b]; self.engine.mics = mics; self.engine.camMark = "c1"; self.engine.micMark = "m2" }
            at(3.2) { snap("ui-source"); self.engine.pick(mic: "m1"); print("выбран звук:", store.string(forKey: "cam") ?? "-", store.string(forKey: "mic") ?? "-", "|", self.engine.problem)
                self.engine.pick(cam: "c2"); print("выбрана картинка:", store.string(forKey: "cam") ?? "-", store.string(forKey: "mic") ?? "-") }
            at(4.5) { print("после поиска:", self.engine.problem, "| готов:", self.engine.ready); self.engine.sourceOpen = false; self.engine.camUID = "c1"; self.engine.micUID = "" ; self.engine.issue = { T("Выберите, откуда брать звук") } }
            at(5) { snap("ui-source-nosound"); store.removeObject(forKey: "cam"); store.removeObject(forKey: "mic"); fflush(stdout); exit(0) }
            return
        case "lang": // переключение языка на ходу: главный экран, обрезка, формат, меню
            func menu() -> String { (NSApp.mainMenu?.items ?? []).compactMap { $0.submenu?.title }.joined(separator: " | ") + " → " + (NSApp.mainMenu?.items.dropFirst().first?.submenu?.items.map(\.title).filter { !$0.isEmpty }.joined(separator: ", ") ?? "") }
            at(1.5) { print("язык", Lang.current.rawValue, "| таблицы:", Lang.tables.mapValues(\.count), "| меню:", menu()); snap("ui-lang-0") }
            at(2) { self.engine.lang = .en }
            at(2.6) { print("en | окно:", self.window.title, "| меню:", menu(), "| имя новой кассеты:", T("Кассета \(3)"), "| размер:", Media.sizeText(1.5e9), "| длина:", spanText(2.5)); snap("ui-lang-en")
                self.engine.openTrim(); self.engine.startTrim(self.engine.pick!.files[0]) }
            at(4) { let t = self.engine.trim!; t.go(20); t.split(); t.go(40); t.split(); t.set(1, gone: true); t.select(1) }
            at(4.6) { snap("ui-lang-en-trim"); self.engine.lang = .zh }
            at(5.2) { snap("ui-lang-zh-trim"); self.engine.leave { self.engine.closeTrim() } }
            at(5.6) { snap("ui-lang-zh-leave"); self.engine.confirmLeave(); self.engine.openFormat() }
            at(8.5) { snap("ui-lang-zh-format"); print("zh | окно:", self.window.title, "| меню:", menu(), "| размер:", Media.sizeText(1.5e9)); self.engine.formatter = nil; self.engine.lang = .ru }
            at(9) { print("ru | окно:", self.window.title, "| размер:", Media.sizeText(1.5e9), "| длина:", spanText(2.5)); fflush(stdout); exit(0) }
            return
        case "leave": // несохранённая работа: вопрос при «Отмена», смене записи и выходе
            func q() -> String { self.engine.leaving.map { "«\($0.title)» / \($0.text) / [\($0.button)]" } ?? "вопроса нет" }
            at(1.5) { self.engine.openTrim(); self.engine.startTrim(self.engine.pick!.files[0]); self.engine.leave { self.engine.closeTrim() }
                print("обрезка без разрезов, «Отмена»:", q(), "| закрыта:", self.engine.trim == nil)
                self.engine.openTrim(); self.engine.startTrim(self.engine.pick!.files[0]) }
            at(3) { let t = self.engine.trim!; t.go(20); t.split(); t.set(1, gone: true)
                self.engine.leave { self.engine.closeTrim() }; print("с разрезом, «Отмена»:", q(), "| закрыта:", self.engine.trim == nil) }
            at(3.5) { snap("ui-leave"); self.engine.leaving = nil; print("«Вернуться»: обрезка открыта", self.engine.trim != nil, "разрезов", self.engine.trim!.marks.count)
                NSApp.terminate(nil) }
            at(4) { print("выход из программы:", q(), "| окно видно:", self.window.isVisible); self.engine.leaving = nil; NSApp.terminate(nil); NSApp.terminate(nil); print("выход дважды:", q()) ; self.engine.leaving = nil
                self.engine.leave { self.engine.closeTrim() }; self.engine.confirmLeave(); print("«Закрыть без сохранения»: закрыта", self.engine.trim == nil)
                self.engine.openInfo(); let ed = self.engine.editor!
                self.engine.leave { self.engine.closeInfo() }; print("сведения без правок, «Готово»:", q(), "| закрыты:", self.engine.editor == nil)
                self.engine.openInfo(); self.engine.editor!.form.info.place = "Тестоград"
                self.engine.leave { self.engine.closeInfo() }; print("сведения с правкой, «Готово»:", q()); _ = ed
                self.engine.leaving = nil; self.engine.saveInfo(); print("после «Сохранить» правок нет:", !self.engine.editor!.changed, "| работа идёт:", self.engine.busy)
                self.engine.leave { self.engine.closeInfo() }; print("закрыты после сохранения:", self.engine.editor == nil) }
            at(4.3) { NSApp.terminate(nil) }
            at(4.6) { print("выход во время записи сведений: closing", self.engine.closing, "вопрос:", q()); snap("ui-leave-busy"); fflush(stdout) }
            at(40) { print("не вышло само"); fflush(stdout); exit(3) }
            return
        case "quit": // выход посреди работы: из главного окна и из открытой обрезки
            at(1.5) { self.engine.openTrim(); self.engine.startTrim(self.engine.pick!.files[0]) }
            at(3) { let t = self.engine.trim!; t.go(5); t.split(); t.go(50); t.split(); t.select(1); self.engine.savePiece(); self.engine.confirmName()
                print("работа идёт:", self.engine.busy, "| обрезка открыта:", self.engine.trim != nil) }
            at(3.6) { NSApp.terminate(nil) }
            at(4.2) { print("после выхода: вопрос «\(self.engine.leaving?.title ?? "-")» / \(self.engine.leaving?.text ?? "-") | closing", self.engine.closing); self.engine.confirmLeave() }
            at(4.6) { print("после «Закрыть без сохранения»: окно видно", self.window.isVisible, "| closing", self.engine.closing, "| работа идёт", self.engine.busy, "| обрезка открыта", self.engine.trim != nil); snap("ui-quit"); fflush(stdout) }
            at(40) { print("не вышло само"); fflush(stdout); exit(3) }
            return
        case "zoom": // масштаб ленты, выбор куска и сохранение куска отдельным видео при открытой обрезке
            func wait(_ f: @escaping () -> Void) { if self.engine.busy { at(0.3) { wait(f) } } else { f() } }
            func state(_ n: String) { let t = self.engine.trim!; print(n, "масштаб", String(format: "%.2f", t.zoom), "на ленте", String(format: "%.2f–%.2f", t.origin, t.origin + t.span), "уровень", t.level, "мест", t.visibleTiles.count, "кадров готово", t.visibleTiles.filter { t.tiles[$0] != nil }.count, "всего", t.tiles.count); fflush(stdout) }
            at(1.5) { self.engine.openTrim(); self.engine.startTrim(self.engine.pick!.files[0]) }
            at(3) { let t = self.engine.trim!; let far = t.length * 0.62
                print("длина", t.length, "предел масштаба", t.maxZoom); state("сначала:")
                for s in [far, far + 1.5, far + 4] { t.go(s); t.split() }
                t.go(far + 0.7); print("кусок под линией", t.current + 1, "из", t.gone.count)
                t.setZoom(t.maxZoom / 2); state("крупно у линии:")
                let x = (t.now - t.origin) / t.span * 800; t.wheel(dx: 0, dy: 3, x: x, width: 800, precise: false); state("колесо вперёд:")
                print("место под курсором осталось:", abs((t.now - t.origin) / t.span * 800 - x) < 0.5)
                t.wheel(dx: -200, dy: 0, x: x, width: 800, precise: true); state("вбок:"); t.wheel(dx: 200, dy: 0, x: x, width: 800, precise: true) }
            at(4.4) { // событие колеса проходит тем же путём, что и от настоящей мыши: очередь программы, перехватчик, лента
                let t = self.engine.trim!, f = self.window.frame, top = NSScreen.screens[0].frame.height, was = (t.zoom, t.origin)
                for (dy, dx) in [(-2, 0), (0, 3)] {
                    guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: Int32(dy), wheel2: Int32(dx), wheel3: 0) else { continue }
                    cg.location = CGPoint(x: f.midX, y: top - (f.minY + 400))
                    cg.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(self.window.windowNumber))
                    cg.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(self.window.windowNumber))
                    if let ev = NSEvent(cgEvent: cg) { print("событие колеса: окно наше", ev.window === self.window, "dy", ev.scrollingDeltaY, "dx", ev.scrollingDeltaX, "место", ev.locationInWindow); NSApp.postEvent(ev, atStart: false) }
                }
                at(0.5) { print("после событий колеса: масштаб", String(format: "%.2f → %.2f", was.0, t.zoom), "начало ленты", String(format: "%.2f → %.2f", was.1, t.origin)); t.setZoom(was.0); t.pan(to: was.1) } }
            at(6) { state("через 3 с:"); snap("ui-zoom"); let t = self.engine.trim!
                t.select(2); print("выбран кусок", t.current + 1, "линия на", t.now, "кусок", t.piece(t.current))
                self.engine.savePiece(); print("предложено:", self.engine.naming?.name ?? "-"); self.engine.naming?.name = "отдельный кусочек"
                print("имя:", self.engine.confirmName() ?? "принято", "| обрезка открыта:", self.engine.trim != nil, "| отмечен сохранённым:", t.isSaved(2), "| сообщение:", self.engine.toast?.text ?? "-")
                t.set(2, gone: true); t.set(1, gone: true); t.set(1, gone: false); print("убрано", t.cuts, "останется", t.left)
                at(0.6) { snap("ui-zoom-piece") }
                at(1) { wait { let f = self.engine.folder.appendingPathComponent("отдельный кусочек.mp4")
                    print("кусок готов:", FileManager.default.fileExists(atPath: f.path), "длина", Engine.duration(f) ?? -1, "| обрезка открыта:", self.engine.trim != nil, "| разрезы на месте:", t.marks.count)
                    t.setZoom(1); t.go(t.length - 1); t.setZoom(t.maxZoom); t.go(1); state("переход к началу:"); print("линия видна:", t.now >= t.origin && t.now <= t.origin + t.span)
                    if t.length > 300 { fflush(stdout); exit(0) } // длинную запись целиком не пересохраняем: это минуты
                    t.setZoom(1); self.engine.saveTrim(); print("имя обрезанной:", self.engine.naming?.name ?? "-"); self.engine.confirmName()
                    at(0.5) { wait { print("файлы:", ((try? FileManager.default.contentsOfDirectory(atPath: self.engine.folder.path)) ?? []).filter { $0.hasSuffix(".mp4") }.sorted(), "сообщение:", self.engine.toast?.text ?? "-"); fflush(stdout); exit(0) } } } } }
            return
        case "trim":
            at(0.8) { self.engine.openTrim() }
            at(1.3) { print("на выбор:", self.engine.pick?.files.map(\.lastPathComponent) ?? []); snap("ui-pick") }
            at(1.5) { self.engine.openTrim(); self.engine.startTrim(self.engine.pick!.files[0]); let t = self.engine.trim!; t.setStart(10); t.setEnd(25.4); t.go(14) }
            at(4) { snap("ui-trim"); let t = self.engine.trim!; print("длина", t.length, "кадров на ленте", t.tiles.count, "плеер на", t.player.currentTime().seconds, "готов", t.player.currentItem?.status == .readyToPlay)
                t.playPart() }
            at(6) { let t = self.engine.trim!; print("играет", t.playing, "позиция", t.now); self.engine.saveTrim(); self.engine.confirmName(); NSApp.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0.5); fflush(stdout) }
            at(6.3) { snap("ui-main") }
            return
        case "merge":
            func go(_ names: [String], _ out: String) {
                self.engine.openMerge(); let m = self.engine.merge!; names.forEach { n in m.files.first { $0.lastPathComponent == n }.map(m.add) }
                m.name = out
            }
            at(1.5) { go(["а.mp4", "б 'два'.mp4", "в.mp4", "г.mp4"], "быстрая"); self.engine.merge!.shift(self.engine.merge!.chosen[1], -1) }
            at(3) { snap("ui-merge"); print("порядок", self.engine.merge!.chosen.map(\.lastPathComponent), "ошибка", self.engine.saveMerge() ?? "нет") }
            at(9) { go(["а.mp4", "другая.mp4"], "быстрая"); print("имя занято:", self.engine.saveMerge() ?? "нет ошибки"); self.engine.merge!.name = "разные"; print("ошибка", self.engine.saveMerge() ?? "нет"); fflush(stdout)
                NSApp.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0.5) }
            return
        default: break
        }
        whenReady { print("сдвиг звука", self.engine.audioShift) }
        at(12) { snap("ui-rec") }
        at(15.5) { snap("ui-done") }
        at(6) { print("ready", self.engine.ready, self.engine.problem); self.engine.start() }
        at(14) { let s = self.engine.stats; print("signal", s.signal, "peak", s.peak, "elapsed", s.elapsed, "lost", s.lost, "gaps", s.gaps); self.engine.stop() }
        at(24) { print("last", self.engine.lastFile?.lastPathComponent ?? "-", "toast", self.engine.toast?.text ?? "-"); fflush(stdout); exit(0) }
    }
}

@main enum App {
    static func main() {
        let a = NSApplication.shared, d = Delegate()
        a.setActivationPolicy(.regular); a.delegate = d
        d.buildMenu()
        withExtendedLifetime(d) { a.run() }
    }
}
