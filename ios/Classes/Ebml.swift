import Foundation

/// Minimal WebM/EBML muxer — Swift port of the Android Ebml.kt.
/// Video: V_MPEG4/ISO/AVC (AVCC NAL units) · Audio: A_AAC raw frames.
enum Ebml {

    static func vint(_ value: Int64, minLen: Int = 0) -> [UInt8] {
        var len = max(1, minLen)
        while len < 8 && value >= (Int64(1) << (7 * len)) - 1 { len += 1 }
        let coded = (Int64(1) << (7 * len)) | value
        var out = [UInt8](repeating: 0, count: len)
        for i in 0..<len {
            out[i] = UInt8((coded >> (8 * (len - 1 - i))) & 0xff)
        }
        return out
    }

    private static func elem(_ id: UInt32, _ payload: [UInt8]) -> [UInt8] {
        var out = [UInt8]()
        var tmp = id; var bytes = [UInt8]()
        while tmp > 0 { bytes.insert(UInt8(tmp & 0xff), at: 0); tmp >>= 8 }
        out += bytes
        out += vint(Int64(payload.count))
        out += payload
        return out
    }

    private static func uintEl(_ id: UInt32, _ v: UInt64) -> [UInt8] {
        var bytes = [UInt8](); var tmp = v
        while tmp > 0 { bytes.insert(UInt8(tmp & 0xff), at: 0); tmp >>= 8 }
        if bytes.isEmpty { bytes = [0] }
        return elem(id, bytes)
    }

    private static func strEl(_ id: UInt32, _ s: String) -> [UInt8] {
        elem(id, Array(s.utf8))
    }

    /// seq-0: EBML header + Segment(unknown size) + Info + Tracks.
    static func initSegment(width: Int, height: Int,
                            avcC: [UInt8], aacConfig: [UInt8],
                            sampleRate: Int, channels: Int) -> [UInt8] {
        var head = [UInt8]()
        head += uintEl(0x4286, 1); head += uintEl(0x42F7, 1)
        head += uintEl(0x42F2, 4); head += uintEl(0x42F3, 8)
        head += strEl(0x4282, "webm")
        head += uintEl(0x4287, 4); head += uintEl(0x4285, 2)
        let ebmlHead = elem(0x1A45DFA3, head)

        var infoB = [UInt8]()
        infoB += uintEl(0x2AD7B1, 1_000_000)
        infoB += strEl(0x4D80, "streaminfra-native")
        infoB += strEl(0x5741, "streaminfra-native")
        let info = elem(0x1549A966, infoB)

        var videoB = [UInt8]()
        videoB += uintEl(0xD7, 1); videoB += uintEl(0x73C5, 1)
        videoB += uintEl(0x83, 1); videoB += uintEl(0xB9, 0)
        videoB += strEl(0x86, "V_MPEG4/ISO/AVC")
        videoB += elem(0x63A2, avcC)
        var vb = [UInt8]()
        vb += uintEl(0xB0, UInt64(width)); vb += uintEl(0xBA, UInt64(height))
        videoB += elem(0xE0, vb)
        let video = elem(0xAE, videoB)

        var audioB = [UInt8]()
        audioB += uintEl(0xD7, 2); audioB += uintEl(0x73C5, 2)
        audioB += uintEl(0x83, 2); audioB += uintEl(0xB9, 0)
        audioB += strEl(0x86, "A_AAC")
        audioB += elem(0x63A2, aacConfig)
        var ab = [UInt8]()
        var f = Float32(sampleRate).bitPattern
        var fb = [UInt8](repeating: 0, count: 4)
        for i in 0..<4 { fb[i] = UInt8((f >> (24 - 8 * i)) & 0xff) }
        ab += elem(0xB5, fb)
        ab += uintEl(0x9F, UInt64(channels))
        audioB += elem(0xE1, ab)
        let audio = elem(0xAE, audioB)

        let tracks = elem(0x1654AE6B, video + audio)
        let segHead: [UInt8] = [0x18, 0x53, 0x80, 0x67,
                                0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]
        return ebmlHead + segHead + info + tracks
    }

    struct Block {
        let track: Int
        let tsUs: Int64
        let keyframe: Bool
        let payload: [UInt8]
    }

    private static func simpleBlock(_ track: Int, _ relTsMs: Int,
                                    _ keyframe: Bool, _ payload: [UInt8]) -> [UInt8] {
        var inner = [UInt8]()
        inner.append(UInt8(track | 0x80))
        inner.append(UInt8((relTsMs >> 8) & 0xff))
        inner.append(UInt8(relTsMs & 0xff))
        inner.append(keyframe ? 0x80 : 0x00)
        inner += payload
        var out = [UInt8(0xA3)]
        out += vint(Int64(inner.count))
        out += inner
        return out
    }

    static func cluster(_ clusterPtsMs: Int64, _ blocks: [Block]) -> [UInt8] {
        var inner = [UInt8]()
        inner += uintEl(0xE7, UInt64(clusterPtsMs))
        for b in blocks {
            let rel = Int(max(-32768, min(32767, Int(b.tsUs / 1000 - clusterPtsMs))))
            inner += simpleBlock(b.track, rel, b.keyframe, b.payload)
        }
        return elem(0x1F43B675, inner)
    }

    /// AVCDecoderConfigurationRecord from SPS/PPS.
    static func avcC(sps: [UInt8], pps: [UInt8]) -> [UInt8] {
        var out = [UInt8(1)]
        out.append(sps.count > 1 ? sps[1] : 0x42)
        out.append(sps.count > 2 ? sps[2] : 0)
        out.append(sps.count > 3 ? sps[3] : 0x28)
        out.append(0xFF)
        out.append(0xE1)
        out.append(UInt8(sps.count >> 8)); out.append(UInt8(sps.count & 0xff))
        out += sps
        out.append(1)
        out.append(UInt8(pps.count >> 8)); out.append(UInt8(pps.count & 0xff))
        out += pps
        return out
    }
}
