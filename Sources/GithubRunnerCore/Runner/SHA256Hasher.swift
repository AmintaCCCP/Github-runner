import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

public enum SHA256Hasher {
    public static func hexDigest(of data: Data) -> String {
        #if canImport(CryptoKit)
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
        #else
        var context = PureSwiftSHA256Context()
        context.update(data)
        return context.finalizeHex()
        #endif
    }

    /// 以固定分块大小增量计算本地文件的 SHA-256 十六进制摘要，避免大文件整包载入内存。
    public static func hexDigest(ofFileAt fileURL: URL, chunkSize: Int = 65_536) throws -> String {
        let safeChunkSize = max(4096, chunkSize)
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        #if canImport(CryptoKit)
        var hasher = SHA256()
        while true {
            guard let chunk = try handle.read(upToCount: safeChunkSize), !chunk.isEmpty else {
                break
            }
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
        #else
        var context = PureSwiftSHA256Context()
        while true {
            guard let chunk = try handle.read(upToCount: safeChunkSize), !chunk.isEmpty else {
                break
            }
            context.update(chunk)
        }
        return context.finalizeHex()
        #endif
    }

    /// 在后台低优先级上下文中以 1 MiB 固定分块增量计算本地文件 SHA-256 摘要，
    /// 避免阻塞 Swift 并发协作线程池，并在每块读取前后响应协作式任务取消。
    public static func hexDigestAsync(
        ofFileAt fileURL: URL,
        chunkSize: Int = 1_048_576
    ) async throws -> String {
        try Task.checkCancellation()
        let safeChunkSize = max(4096, chunkSize)

        let worker = Task.detached(priority: .utility) { () throws -> String in
            try Task.checkCancellation()
            let handle = try FileHandle(forReadingFrom: fileURL)
            defer { try? handle.close() }

            #if canImport(CryptoKit)
            var hasher = SHA256()
            while true {
                try Task.checkCancellation()
                var finished = false
                #if canImport(Darwin)
                try autoreleasepool {
                    if let chunk = try handle.read(upToCount: safeChunkSize), !chunk.isEmpty {
                        hasher.update(data: chunk)
                    } else {
                        finished = true
                    }
                }
                #else
                if let chunk = try handle.read(upToCount: safeChunkSize), !chunk.isEmpty {
                    hasher.update(data: chunk)
                } else {
                    finished = true
                }
                #endif
                try Task.checkCancellation()
                if finished { break }
            }
            let digest = hasher.finalize()
            return digest.map { String(format: "%02x", $0) }.joined()
            #else
            var context = PureSwiftSHA256Context()
            while true {
                try Task.checkCancellation()
                var finished = false
                #if canImport(Darwin)
                try autoreleasepool {
                    if let chunk = try handle.read(upToCount: safeChunkSize), !chunk.isEmpty {
                        context.update(chunk)
                    } else {
                        finished = true
                    }
                }
                #else
                if let chunk = try handle.read(upToCount: safeChunkSize), !chunk.isEmpty {
                    context.update(chunk)
                } else {
                    finished = true
                }
                #endif
                try Task.checkCancellation()
                if finished { break }
            }
            return context.finalizeHex()
            #endif
        }

        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    // Linux 环境下无 CryptoKit 时的纯 Swift FIPS 180-4 增量 SHA-256 实现
    private struct PureSwiftSHA256Context {
        private static let k: [UInt32] = [
            0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
            0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
            0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
            0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
            0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
            0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
            0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
            0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
        ]

        private var h: [UInt32] = [
            0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
            0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19
        ]
        private var buffer: [UInt8] = []
        private var totalByteLength: UInt64 = 0

        mutating func update(_ data: Data) {
            guard !data.isEmpty else { return }
            totalByteLength &+= UInt64(data.count)
            buffer.append(contentsOf: data)
            var offset = 0
            while buffer.count - offset >= 64 {
                compressBlock(buffer, offset: offset)
                offset += 64
            }
            if offset > 0 {
                buffer.removeFirst(offset)
            }
        }

        mutating func finalizeHex() -> String {
            let bitLength = totalByteLength &* 8
            buffer.append(0x80)
            while (buffer.count % 64) != 56 {
                buffer.append(0x00)
            }
            for shift in stride(from: 56, through: 0, by: -8) {
                buffer.append(UInt8((bitLength >> shift) & 0xff))
            }
            for chunkStart in stride(from: 0, to: buffer.count, by: 64) {
                compressBlock(buffer, offset: chunkStart)
            }
            buffer.removeAll()
            return h.map { String(format: "%08x", $0) }.joined()
        }

        private mutating func compressBlock(_ bytes: [UInt8], offset: Int) {
            func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 {
                (x >> n) | (x << (32 - n))
            }

            var w = [UInt32](repeating: 0, count: 64)
            for i in 0..<16 {
                let base = offset + i * 4
                w[i] = (UInt32(bytes[base]) << 24)
                    | (UInt32(bytes[base + 1]) << 16)
                    | (UInt32(bytes[base + 2]) << 8)
                    | UInt32(bytes[base + 3])
            }
            for i in 16..<64 {
                let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
                let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }

            var a = h[0], b = h[1], c = h[2], d = h[3]
            var e = h[4], f = h[5], g = h[6], hh = h[7]

            for i in 0..<64 {
                let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
                let ch = (e & f) ^ ((~e) & g)
                let temp1 = hh &+ s1 &+ ch &+ Self.k[i] &+ w[i]
                let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
                let maj = (a & b) ^ (a & c) ^ (b & c)
                let temp2 = s0 &+ maj

                hh = g; g = f; f = e; e = d &+ temp1
                d = c; c = b; b = a; a = temp1 &+ temp2
            }

            h[0] = h[0] &+ a; h[1] = h[1] &+ b; h[2] = h[2] &+ c; h[3] = h[3] &+ d
            h[4] = h[4] &+ e; h[5] = h[5] &+ f; h[6] = h[6] &+ g; h[7] = h[7] &+ hh
        }
    }
}
