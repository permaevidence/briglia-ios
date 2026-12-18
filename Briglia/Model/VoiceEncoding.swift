import AVFoundation
import Foundation

/// (Media slice) Voice notes the size
/// WhatsApp's are: Opus, mono, 16 kHz, 16 kbit/s, in an Ogg file
/// (`voice.ogg`, `audio/ogg`), the format of a Telegram voice note, which
/// the computer transcribes as it is.
///
/// iOS encodes and decodes Opus (`kAudioFormatOpus`) but writes it only into
/// CAF, whose packet table makes a note larger than its sound: the Ogg pages
/// are written here (`OggOpusWriter`), and read here for playback
/// (`OggOpusReader`), as RFC 7845 sets them out.
enum VoicePolicy {
    /// The rate a voice note is recorded and encoded at (Opus "wideband").
    static let sampleRate: Double = 16_000
    /// The encoder's bit rate (variable: about this on average).
    static let bitRate = 16_000
    /// One Opus packet: 20 ms.
    static let framesPerPacket: AVAudioFrameCount = 320
    /// Packets on one Ogg page (one second).
    static let packetsPerPage = 50
    static let fileName = "voice.ogg"
    static let mimeType = "audio/ogg"
}

enum VoiceCodingError: Error, Equatable {
    case unreadable
    case encoder
    case decoder
    case notOggOpus
}

// MARK: - Ogg pages

/// The Ogg page checksum: CRC-32, polynomial 0x04C11DB7, not reflected,
/// starting at 0, over the whole page with its checksum field zeroed.
enum OggCRC {
    static let table: [UInt32] = (0..<256).map { index in
        var value = UInt32(index) << 24
        for _ in 0..<8 { value = value & 0x8000_0000 != 0 ? (value << 1) ^ 0x04C1_1DB7 : value << 1 }
        return value
    }

    static func checksum(_ bytes: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0
        for byte in bytes { crc = (crc << 8) ^ table[Int(((crc >> 24) ^ UInt32(byte)) & 0xFF)] }
        return crc
    }
}

/// Writes one Opus stream (mono) into Ogg pages: OpusHead, OpusTags, then
/// the audio, each page's granule position the 48 kHz sample count of the
/// packets it completes, the last page's trimmed to the sound's length.
struct OggOpusWriter {
    private(set) var bytes: [UInt8] = []
    private let serial: UInt32
    private var sequence: UInt32 = 0

    init(serial: UInt32 = UInt32.random(in: 1...UInt32.max)) {
        self.serial = serial
    }

    /// The whole file. `preSkip` and `granules` are in 48 kHz samples;
    /// `length` is the sound's own length (48 kHz samples), so that the last
    /// page's granule position ends playback where the sound ends.
    static func file(packets: [[UInt8]], preSkip: Int, inputRate: Int, samplesPerPacket48k: Int, length48k: Int,
                     vendor: String = "Briglia", serial: UInt32 = UInt32.random(in: 1...UInt32.max)) -> Data {
        var writer = OggOpusWriter(serial: serial)
        var head: [UInt8] = Array("OpusHead".utf8) + [1, 1]
        head += le16(UInt16(clamping: preSkip)) + le32(UInt32(inputRate)) + le16(0) + [0]
        writer.page([head], granule: 0, flags: 0x02)
        var tags: [UInt8] = Array("OpusTags".utf8)
        tags += le32(UInt32(vendor.utf8.count)) + Array(vendor.utf8) + le32(0)
        writer.page([tags], granule: 0, flags: 0)
        var done = 0
        var index = 0
        let end = Int64(preSkip + length48k)
        repeat {
            let slice = Array(packets[index..<min(index + VoicePolicy.packetsPerPage, packets.count)])
            index += slice.count
            done += slice.count
            let last = index >= packets.count
            let granule = last ? min(Int64(done * samplesPerPacket48k), end) : Int64(done * samplesPerPacket48k)
            writer.page(slice, granule: granule, flags: last ? 0x04 : 0)
        } while index < packets.count
        return Data(writer.bytes)
    }

    private mutating func page(_ packets: [[UInt8]], granule: Int64, flags: UInt8) {
        var lacing: [UInt8] = []
        var body: [UInt8] = []
        for packet in packets {
            var left = packet.count
            while left >= 255 { lacing.append(255); left -= 255 }
            lacing.append(UInt8(left))
            body += packet
        }
        precondition(lacing.count <= 255, "too many segments on one page")
        var header: [UInt8] = Array("OggS".utf8) + [0, flags]
        header += Self.le64(UInt64(bitPattern: granule)) + Self.le32(serial) + Self.le32(sequence) + Self.le32(0)
        header.append(UInt8(lacing.count))
        var page = header + lacing + body
        let crc = OggCRC.checksum(page)
        page.replaceSubrange(22..<26, with: Self.le32(crc))
        bytes += page
        sequence += 1
    }

    static func le16(_ v: UInt16) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8)] }
    static func le32(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8((v >> (8 * $0)) & 0xFF) } }
    static func le64(_ v: UInt64) -> [UInt8] { (0..<8).map { UInt8((v >> (8 * UInt64($0))) & 0xFF) } }
}

/// Reads an Ogg Opus file (one stream, mono or stereo, channel mapping 0),
/// as RFC 7845 and RFC 6716 set it out, and refuses anything else
/// (`notOggOpus`) before any arithmetic on its numbers: every page's
/// checksum, one stream, OpusHead's version, channels, mapping family and
/// gain, every packet's own duration (its TOC byte: 2.5 to 120 ms), granule
/// positions that never go back, are at least the pre-skip, and are within
/// what the packets hold, and at most `maximumSeconds` of sound.
/// (Codex round 1, R4: a granule position of 0x8000000000000000 with a valid
/// checksum made the length's subtraction trap; R8: packets longer than
/// 20 ms were not counted.)
struct OggOpusReader {
    /// The longest note the app plays (60 minutes): a longer one is refused,
    /// never decoded into memory.
    static let maximumSeconds: Int64 = 3_600

    let packets: [[UInt8]]
    /// Each packet's duration, in 48 kHz samples.
    let packetSamples48k: [Int]
    let preSkip: Int
    let channels: Int
    let inputRate: Int
    /// OpusHead's output gain (Q7.8 dB).
    let gain: Int16
    /// The last page's granule position (48 kHz samples, pre-skip included).
    let lastGranule: Int64
    /// The stream's starting position (RFC 7845 §4: a stream may begin at a
    /// position other than 0, a cropped one for instance): the first audio
    /// page's granule position less what its packets hold. (Codex round 2:
    /// a valid note starting at 48000 was refused.)
    let startGranule: Int64

    /// The sound's length in 48 kHz samples (validated: never negative).
    var length48k: Int64 { lastGranule - startGranule - Int64(preSkip) }
    /// The sound's length in seconds.
    var duration: Double { Double(length48k) / 48_000 }

    init(_ data: Data) throws {
        let bytes = [UInt8](data)
        var offset = 0
        var packets: [[UInt8]] = []
        var partial: [UInt8] = []
        var lastGranule: Int64 = -1
        var serial: UInt32?
        var pageIndex = 0
        // Each page that ends a packet: its granule position, how many
        // packets (headers included) were complete by its end, its place
        // among the pages and whether it is flagged as the stream's end.
        // (Build 3, Codex round 3 note) the page itself, not only its
        // position: two pages can carry equal positions.
        var positions: [(granule: Int64, packets: Int, page: Int, ends: Bool)] = []
        while offset < bytes.count {
            guard offset + 27 <= bytes.count, bytes[offset..<offset + 4].elementsEqual("OggS".utf8), bytes[offset + 4] == 0
            else { throw VoiceCodingError.notOggOpus }
            let count = Int(bytes[offset + 26])
            guard offset + 27 + count <= bytes.count else { throw VoiceCodingError.notOggOpus }
            let lacing = Array(bytes[offset + 27..<offset + 27 + count])
            let size = lacing.reduce(0) { $0 + Int($1) }
            let end = offset + 27 + count + size
            guard end <= bytes.count else { throw VoiceCodingError.notOggOpus }
            var page = Array(bytes[offset..<end])
            let stated = Self.u32(page, 22)
            page.replaceSubrange(22..<26, with: [0, 0, 0, 0])
            guard OggCRC.checksum(page) == stated else { throw VoiceCodingError.notOggOpus }
            let pageSerial = Self.u32(bytes, offset + 14)
            if serial == nil { serial = pageSerial }
            guard serial == pageSerial else { throw VoiceCodingError.notOggOpus }
            let granule = Int64(bitPattern: Self.u64(bytes, offset + 6))
            // -1: no packet ends on this page; any other negative value is not
            // a position. Positions never go back.
            guard granule >= -1 else { throw VoiceCodingError.notOggOpus }
            if granule != -1 {
                guard granule >= max(lastGranule, 0) else { throw VoiceCodingError.notOggOpus }
                if pageIndex < 2 { guard granule == 0 else { throw VoiceCodingError.notOggOpus } }
                lastGranule = granule
            }
            var cursor = offset + 27 + count
            for value in lacing {
                partial += bytes[cursor..<cursor + Int(value)]
                cursor += Int(value)
                if value < 255 { packets.append(partial); partial = [] }
            }
            if granule != -1 { positions.append((granule, packets.count, pageIndex, bytes[offset + 5] & 0x04 != 0)) }
            offset = end
            pageIndex += 1
        }
        // A packet left unfinished at the end, and a stream without its two
        // headers and one packet of sound, are not a note.
        guard partial.isEmpty, packets.count >= 3, packets[0].count >= 19, packets[0].starts(with: Array("OpusHead".utf8)),
              packets[1].starts(with: Array("OpusTags".utf8)) else { throw VoiceCodingError.notOggOpus }
        let head = packets[0]
        // Version 1 (any minor version, major 0); mono or stereo; mapping
        // family 0, whose header is exactly 19 bytes.
        guard head[8] & 0xF0 == 0, head[8] != 0, head[9] == 1 || head[9] == 2, head[18] == 0, head.count == 19
        else { throw VoiceCodingError.notOggOpus }
        channels = Int(head[9])
        preSkip = Int(head[10]) | Int(head[11]) << 8
        inputRate = Int(Self.u32(head, 12))
        gain = Int16(bitPattern: UInt16(head[16]) | UInt16(head[17]) << 8)
        let audio = Array(packets.dropFirst(2))
        var durations: [Int] = []
        durations.reserveCapacity(audio.count)
        var total: Int64 = 0
        for packet in audio {
            guard let samples = Self.samples48k(of: packet) else { throw VoiceCodingError.notOggOpus }
            durations.append(samples)
            total += Int64(samples)
            guard total <= (Self.maximumSeconds + 1) * 48_000 + Int64(preSkip) else { throw VoiceCodingError.notOggOpus }
        }
        // The start: the first audio page's position less what its packets
        // hold (cumulative). Below what they hold is only allowed when that
        // page is also the last (the end trimmed): the stream starts at 0.
        // (Build 3) "the last" is the stream's last page, flagged as its end
        // (RFC 3533: header type 0x04), not any page of an equal position.
        guard let first = positions.first(where: { $0.packets > 2 }) else { throw VoiceCodingError.notOggOpus }
        let held = durations.prefix(first.packets - 2).reduce(Int64(0)) { $0 + Int64($1) }
        var start = first.granule - held
        if start < 0 {
            guard first.page == pageIndex - 1, first.ends else { throw VoiceCodingError.notOggOpus }
            start = 0
        }
        // The last position: at least the start and the pre-skip, at most what
        // the packets hold from the start, at most the longest note.
        guard lastGranule - start >= Int64(preSkip), lastGranule - start <= total,
              lastGranule - start - Int64(preSkip) <= Self.maximumSeconds * 48_000 else { throw VoiceCodingError.notOggOpus }
        self.startGranule = start
        self.packets = audio
        self.packetSamples48k = durations
        self.lastGranule = lastGranule
    }

    /// A packet's duration in 48 kHz samples, from its TOC byte (RFC 6716
    /// §3.1): nil when it is not a valid Opus packet.
    static func samples48k(of packet: [UInt8]) -> Int? {
        guard let toc = packet.first else { return nil }
        let config = Int(toc >> 3)
        let frame: Int
        switch config {
        case 0...11: frame = [480, 960, 1_920, 2_880][config % 4]
        case 12...15: frame = [480, 960][config % 2]
        default: frame = [120, 240, 480, 960][config % 4]
        }
        let frames: Int
        switch toc & 3 {
        case 0: frames = 1
        case 1, 2: frames = 2
        default:
            guard packet.count >= 2 else { return nil }
            frames = Int(packet[1] & 0x3F)
        }
        let samples = frame * frames
        // RFC 6716: at least one frame, at most 120 ms.
        guard frames >= 1, samples <= 5_760 else { return nil }
        return samples
    }

    static func u32(_ b: [UInt8], _ at: Int) -> UInt32 { (0..<4).reduce(0) { $0 | UInt32(b[at + $1]) << (8 * UInt32($1)) } }
    static func u64(_ b: [UInt8], _ at: Int) -> UInt64 { (0..<8).reduce(0) { $0 | UInt64(b[at + $1]) << (8 * UInt64($1)) } }

    /// A note's length in seconds (for its bubble, before it plays): nil
    /// when the file is not a valid Ogg Opus note.
    static func duration(of data: Data) -> Double? {
        (try? OggOpusReader(data))?.duration
    }
}

// MARK: - Encoding and decoding

enum VoiceCoding {
    /// Opus's decoder delay (2.5 ms at 48 kHz), which iOS's decoder removes
    /// on its own.
    static let decoderOwnDelay48k = 120

    /// The Opus format iOS encodes and decodes at `rate`, mono.
    static func opusFormat(rate: Double = VoicePolicy.sampleRate, channels: UInt32 = 1) -> AVAudioFormat? {
        var description = AudioStreamBasicDescription(
            mSampleRate: rate, mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(rate / 50), mBytesPerFrame: 0, mChannelsPerFrame: channels, mBitsPerChannel: 0, mReserved: 0)
        return AVAudioFormat(streamDescription: &description)
    }

    /// A recording as the voice note that is sent: `voice.ogg`, `audio/ogg`.
    static func note(encoding recording: URL) -> PickedFile? {
        guard let data = try? encode(fileAt: recording), !data.isEmpty else { return nil }
        return PickedFile(data: data, name: VoicePolicy.fileName, mime: VoicePolicy.mimeType, kind: .voice)
    }

    /// A recording (any file AVAudioFile reads) as an Ogg Opus voice note.
    static func encode(fileAt url: URL, bitRate: Int = VoicePolicy.bitRate) throws -> Data {
        guard let file = try? AVAudioFile(forReading: url),
              let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(max(file.length, 1))),
              (try? file.read(into: input)) != nil else { throw VoiceCodingError.unreadable }
        return try encode(input, bitRate: bitRate)
    }

    /// Sound in memory as an Ogg Opus voice note: made mono at 16 kHz, then
    /// encoded in 20 ms packets.
    static func encode(_ input: AVAudioPCMBuffer, bitRate: Int = VoicePolicy.bitRate) throws -> Data {
        guard let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: VoicePolicy.sampleRate, channels: 1, interleaved: false),
              let opus = opusFormat() else { throw VoiceCodingError.encoder }
        let pcm = try resample(input, to: mono)
        guard let converter = AVAudioConverter(from: mono, to: opus) else { throw VoiceCodingError.encoder }
        converter.bitRate = bitRate
        let preSkip48k = Int(converter.primeInfo.leadingFrames) * 3
        var packets: [[UInt8]] = []
        var fed = false
        let capacity: AVAudioPacketCount = 64
        while true {
            let output = AVAudioCompressedBuffer(format: opus, packetCapacity: capacity, maximumPacketSize: max(converter.maximumOutputPacketSize, 1500))
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, inputStatus in
                if fed { inputStatus.pointee = .endOfStream; return nil }
                fed = true
                inputStatus.pointee = .haveData
                return pcm
            }
            if status == .error { throw VoiceCodingError.encoder }
            if let descriptions = output.packetDescriptions {
                let base = output.data.assumingMemoryBound(to: UInt8.self)
                for i in 0..<Int(output.packetCount) {
                    let d = descriptions[i]
                    packets.append(Array(UnsafeBufferPointer(start: base + Int(d.mStartOffset), count: Int(d.mDataByteSize))))
                }
            }
            if status == .endOfStream || (status == .inputRanDry && output.packetCount == 0) { break }
        }
        guard !packets.isEmpty else { throw VoiceCodingError.encoder }
        return OggOpusWriter.file(packets: packets, preSkip: preSkip48k, inputRate: Int(VoicePolicy.sampleRate),
                                  samplesPerPacket48k: Int(VoicePolicy.framesPerPacket) * 3,
                                  length48k: Int(pcm.frameLength) * 3)
    }

    /// An Ogg Opus file as sound (16 kHz, mono or stereo as it was), its
    /// pre-skip removed, its end where the last granule position says, and
    /// OpusHead's gain applied. Packets of any valid duration are decoded
    /// (each with its own frame count), in a loop until the decoder says the
    /// stream ended; a decoding that gives less than the stream's length is
    /// an error, never a shortened note (Codex round 1, R8).
    static func decode(_ data: Data) throws -> AVAudioPCMBuffer {
        let reader = try OggOpusReader(data)
        let rate = VoicePolicy.sampleRate
        let ratio = 48_000 / Int(rate)
        var description = AudioStreamBasicDescription(
            mSampleRate: rate, mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0,
            mFramesPerPacket: 0, mBytesPerFrame: 0, mChannelsPerFrame: UInt32(reader.channels), mBitsPerChannel: 0, mReserved: 0)
        guard let opus = AVAudioFormat(streamDescription: &description),
              let pcm = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: AVAudioChannelCount(reader.channels), interleaved: false),
              let converter = AVAudioConverter(from: opus, to: pcm) else { throw VoiceCodingError.decoder }
        // Trim: the pre-skip (the encoder's 4 ms of lookahead and Opus's
        // 2.5 ms of decoder delay, RFC 7845 §4.2), less those 2.5 ms, which
        // iOS's decoder already takes off itself (measured: decoding with the
        // whole pre-skip taken off started 40 samples at 16 kHz early; ffmpeg
        // decodes the same file in time with the whole pre-skip); the end is
        // the last granule position.
        let skip = max(0, reader.preSkip - VoiceCoding.decoderOwnDelay48k) / ratio
        let length = Int(reader.length48k) / ratio
        let needed = skip + length
        var channels = [[Float]](repeating: [], count: reader.channels)
        for index in channels.indices { channels[index].reserveCapacity(needed) }
        var next = 0
        let chunk: AVAudioFrameCount = 16_000
        var ended = false
        while !ended {
            guard let output = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: chunk) else { throw VoiceCodingError.decoder }
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, inputStatus in
                guard next < reader.packets.count else { inputStatus.pointee = .endOfStream; return nil }
                let batch = reader.packets[next..<min(next + 50, reader.packets.count)]
                let durations = reader.packetSamples48k[next..<next + batch.count]
                next += batch.count
                let size = batch.reduce(0) { $0 + $1.count }
                let buffer = AVAudioCompressedBuffer(format: opus, packetCapacity: AVAudioPacketCount(batch.count),
                                                     maximumPacketSize: max(batch.map(\.count).max() ?? 1, 1))
                var offset = 0
                let base = buffer.data.assumingMemoryBound(to: UInt8.self)
                for (index, (packet, samples)) in zip(batch, durations).enumerated() {
                    packet.withUnsafeBufferPointer { base.advanced(by: offset).update(from: $0.baseAddress!, count: packet.count) }
                    buffer.packetDescriptions![index] = AudioStreamPacketDescription(
                        mStartOffset: Int64(offset), mVariableFramesInPacket: UInt32(samples / ratio), mDataByteSize: UInt32(packet.count))
                    offset += packet.count
                }
                buffer.packetCount = AVAudioPacketCount(batch.count)
                buffer.byteLength = UInt32(size)
                inputStatus.pointee = .haveData
                return buffer
            }
            if status == .error { throw VoiceCodingError.decoder }
            for index in channels.indices {
                channels[index].append(contentsOf: UnsafeBufferPointer(start: output.floatChannelData![index], count: Int(output.frameLength)))
            }
            if status == .endOfStream || (status == .inputRanDry && output.frameLength == 0) { ended = true }
            // Never more than the stream holds (with room for the decoder's
            // own last frame): a decoder that runs on is an error.
            guard channels[0].count <= needed + Int(chunk) + 5_760 / ratio else { throw VoiceCodingError.decoder }
        }
        guard channels[0].count >= needed else { throw VoiceCodingError.decoder }
        guard let trimmed = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: AVAudioFrameCount(max(length, 1))) else { throw VoiceCodingError.decoder }
        // OpusHead's output gain, Q7.8 dB (RFC 7845 §5.1).
        let factor = Float(pow(10, Double(reader.gain) / (20 * 256)))
        for index in channels.indices {
            let target = trimmed.floatChannelData![index]
            channels[index].withUnsafeBufferPointer { source in
                for frame in 0..<length { target[frame] = source[skip + frame] * factor }
            }
        }
        trimmed.frameLength = AVAudioFrameCount(length)
        return trimmed
    }

    /// Sound as a WAV file in memory (16-bit), for `AVAudioPlayer(data:)`:
    /// a voice note is played from memory, never from a file of its own.
    static func wav(_ buffer: AVAudioPCMBuffer) -> Data {
        let channels = Int(buffer.format.channelCount)
        let frames = Int(buffer.frameLength)
        let rate = UInt32(buffer.format.sampleRate)
        var bytes: [UInt8] = Array("RIFF".utf8) + OggOpusWriter.le32(UInt32(36 + frames * channels * 2)) + Array("WAVEfmt ".utf8)
        bytes += OggOpusWriter.le32(16) + OggOpusWriter.le16(1) + OggOpusWriter.le16(UInt16(channels))
        bytes += OggOpusWriter.le32(rate) + OggOpusWriter.le32(rate * UInt32(channels) * 2)
        bytes += OggOpusWriter.le16(UInt16(channels * 2)) + OggOpusWriter.le16(16)
        bytes += Array("data".utf8) + OggOpusWriter.le32(UInt32(frames * channels * 2))
        bytes.reserveCapacity(bytes.count + frames * channels * 2)
        for frame in 0..<frames {
            for channel in 0..<channels {
                let value = max(-1, min(1, buffer.floatChannelData![channel][frame]))
                bytes += OggOpusWriter.le16(UInt16(bitPattern: Int16(value * 32_767)))
            }
        }
        return Data(bytes)
    }

    private static func resample(_ input: AVAudioPCMBuffer, to format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        if input.format == format { return input }
        guard let converter = AVAudioConverter(from: input.format, to: format) else { throw VoiceCodingError.encoder }
        let capacity = AVAudioFrameCount(Double(input.frameLength) * format.sampleRate / input.format.sampleRate) + 1024
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { throw VoiceCodingError.encoder }
        var fed = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if fed { inputStatus.pointee = .endOfStream; return nil }
            fed = true
            inputStatus.pointee = .haveData
            return input
        }
        guard status != .error else { throw VoiceCodingError.encoder }
        return output
    }
}

// MARK: - Keeping the display awake during capture and playback

/// The first holder saves the application's setting and the last restores it.
/// Only the newest recording owns the microphone check. Playback is independent.
@MainActor
final class VoiceIdleTimer {
    private let read: () -> Bool
    private let write: (Bool) -> Void
    private var holders = Set<UUID>()
    private var previous = false
    private var owner: UUID?
    private var recordingCheck: Timer?

    init(read: @escaping () -> Bool, write: @escaping (Bool) -> Void) {
        self.read = read
        self.write = write
    }

    private func acquire(_ id: UUID) {
        guard holders.insert(id).inserted, holders.count == 1 else { return }
        previous = read()
        if !previous { write(true) }
    }

    private func release(_ id: UUID) {
        guard holders.remove(id) != nil, holders.isEmpty else { return }
        if !previous { write(false) }
    }

    private func releaseRecording() {
        guard let owner else { return }
        recordingCheck?.invalidate()
        recordingCheck = nil
        release(owner)
    }

    private func end(_ id: UUID) {
        guard owner == id else { return }
        releaseRecording()
        owner = nil
    }

    private static func onInterruption(in notifications: NotificationCenter,
                                       end: @escaping @MainActor () -> Void) -> NSObjectProtocol {
        notifications.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { note in
            guard let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  type == AVAudioSession.InterruptionType.began.rawValue else { return }
            MainActor.assumeIsolated { end() }
        }
    }

    /// One successful play or resume. An interruption retires this hold even
    /// if the output has yet to report the pause.
    @MainActor
    final class Playback {
        private let timer: VoiceIdleTimer
        private let id = UUID()
        private let notifications: NotificationCenter
        private var interruption: NSObjectProtocol?

        init(timer: VoiceIdleTimer, notifications: NotificationCenter) {
            self.timer = timer
            self.notifications = notifications
            interruption = VoiceIdleTimer.onInterruption(in: notifications) { [weak self] in self?.end() }
        }

        func setActive(_ active: Bool) {
            guard interruption != nil else { return }
            if active { timer.acquire(id) } else { timer.release(id) }
        }

        func end() {
            guard let interruption else { return }
            notifications.removeObserver(interruption)
            self.interruption = nil
            timer.release(id)
        }

        deinit {
            guard let interruption else { return }
            notifications.removeObserver(interruption)
            DispatchQueue.main.async { [timer, id] in timer.release(id) }
        }
    }

    /// One delegate per recording. A late interruption, finish or error can
    /// only end that recording's use of the display. Audio stays with the caller.
    @MainActor
    final class Session: NSObject, AVAudioRecorderDelegate {
        private let timer: VoiceIdleTimer
        private let id = UUID()
        private let isRecording: () -> Bool
        private let notifications: NotificationCenter
        private var interruption: NSObjectProtocol?

        init?(timer: VoiceIdleTimer, notifications: NotificationCenter = .default,
              isRecording: @escaping () -> Bool) {
            guard isRecording() else { return nil }
            self.timer = timer
            self.notifications = notifications
            self.isRecording = isRecording
            super.init()
            timer.releaseRecording()
            timer.owner = id

            // An interruption need not produce a recorder finish callback.
            interruption = VoiceIdleTimer.onInterruption(in: notifications) { [weak self] in self?.end() }
        }

        func setActive(_ active: Bool) {
            guard timer.owner == id else { return }
            guard isRecording() else { end(); return }
            guard active else { timer.releaseRecording(); return }
            guard timer.recordingCheck == nil else { return }
            timer.acquire(id)
            // Catch a silent loss of input even if the scene never changes
            // and AVFoundation sends no finish, error or interruption.
            timer.recordingCheck = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.checkRecording() }
            }
        }

        func checkRecording() {
            if !isRecording() { end() }
        }

        func end() { timer.end(id) }

        nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
            DispatchQueue.main.async { [weak self] in self?.end() }
        }

        nonisolated func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
            DispatchQueue.main.async { [weak self] in self?.end() }
        }

        deinit {
            if let interruption { notifications.removeObserver(interruption) }
            DispatchQueue.main.async { [timer, id] in timer.end(id) }
        }
    }
}
