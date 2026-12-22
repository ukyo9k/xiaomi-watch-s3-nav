// Tahap 1: protokol Xiaomi BLE V2 (FE95 005E/005F).
// Diadaptasi dari Freeband (github.com/cobanov/freeband, lisensi MIT,
// Copyright (c) 2026 Mert Cobanov) dan pola Gadgetbridge (AGPL, hanya pola).
// Auth key tidak pernah di-log dan tidak pernah keluar dari iPhone ini.
import CommonCrypto
import CryptoKit
import Foundation

// Xiaomi wearable protocol over BLE V2 (service FE95, RX 005E, TX 005F).
// Byte layouts and their Gadgetbridge citations are in findings.md, sections 4 and 5.
// Platform independent (Foundation, CryptoKit, CommonCrypto) so it can be tested on the Mac.

enum MiFrame {
    static let kindNack: UInt8 = 0
    static let kindAck: UInt8 = 1
    static let kindSessionConfig: UInt8 = 2
    static let kindData: UInt8 = 3

    struct Packet {
        let kind: UInt8
        let seq: UInt8
        let payload: Data
    }

    /// START_SESSION_REQUEST: opcode 1, then TLVs version 01.00.00, max frame 0xFC00,
    /// TX window 32, send timeout 10000 ms.
    static let startSessionPayload = Data([
        0x01,
        0x01, 0x03, 0x00, 0x01, 0x00, 0x00,
        0x02, 0x02, 0x00, 0x00, 0xFC,
        0x03, 0x02, 0x00, 0x20, 0x00,
        0x04, 0x02, 0x00, 0x10, 0x27,
    ])

    /// The TX window in startSessionPayload: data frames the device may have unacknowledged.
    static let txWindow: UInt8 = 32

    /// The seqs to resend for a NACK carrying `nack` (the seq the device expects next) when `next`
    /// is the seq about to be sent: `nack` up to `next`, across the wrap; none outside the window.
    static func resendSeqs(next: UInt8, nack: UInt8) -> [UInt8] {
        let pending = next &- nack
        guard pending > 0, pending <= txWindow else { return [] }
        return (0..<pending).map { nack &+ $0 }
    }

    /// CRC-16/ARC over the payload only.
    static func crc16arc(_ data: Data) -> UInt16 {
        var crc: UInt16 = 0
        for byte in data {
            crc ^= UInt16(byte)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xA001 : crc >> 1
            }
        }
        return crc
    }

    /// a5 a5 | type | seq | len (u16 LE) | crc16 (u16 LE) | payload
    static func encode(kind: UInt8, seq: UInt8, payload: Data) -> Data {
        let len = UInt16(payload.count)
        let crc = crc16arc(payload)
        var out = Data([0xA5, 0xA5, kind & 0x0F, seq])
        out.append(contentsOf: [UInt8(len & 0xFF), UInt8(len >> 8), UInt8(crc & 0xFF), UInt8(crc >> 8)])
        out.append(payload)
        return out
    }

    /// Removes every complete frame from the front of `buffer`. Bytes before a preamble and
    /// frames with a bad checksum are dropped; an incomplete frame stays for the next call.
    static func drain(_ buffer: inout [UInt8]) -> [Packet] {
        var packets: [Packet] = []
        while buffer.count >= 2 {
            guard buffer[0] == 0xA5, buffer[1] == 0xA5 else {
                if let next = buffer.dropFirst().firstIndex(of: 0xA5) {
                    buffer.removeFirst(next)
                } else {
                    buffer.removeAll()
                }
                continue
            }
            guard buffer.count >= 3 else { break }
            // Types are 0-3; anything else means this a5 a5 was not a real preamble.
            guard buffer[2] & 0x0F <= kindData else {
                buffer.removeFirst()
                continue
            }
            guard buffer.count >= 8 else { break }
            let len = Int(buffer[4]) | Int(buffer[5]) << 8
            guard buffer.count >= 8 + len else { break }
            let crc = UInt16(buffer[6]) | UInt16(buffer[7]) << 8
            let payload = Data(buffer[8..<(8 + len)])
            let kind = buffer[2] & 0x0F
            let seq = buffer[3]
            buffer.removeFirst(8 + len)
            if crc16arc(payload) == crc {
                packets.append(Packet(kind: kind, seq: seq, payload: payload))
            }
        }
        return packets
    }
}

/// Minimal proto2 writer: only what the commands below need.
struct PBWriter {
    private(set) var data = Data()

    mutating func varint(_ field: Int, _ value: UInt64) {
        key(field, wire: 0)
        putVarint(value)
    }

    mutating func bytes(_ field: Int, _ value: Data) {
        key(field, wire: 2)
        putVarint(UInt64(value.count))
        data.append(value)
    }

    /// sint32/sint64: zigzag-encoded varint.
    mutating func sint(_ field: Int, _ value: Int64) {
        varint(field, UInt64(bitPattern: (value << 1) ^ (value >> 63)))
    }

    /// double: wire type 1, 8 bytes little-endian.
    mutating func double(_ field: Int, _ value: Double) {
        key(field, wire: 1)
        withUnsafeBytes(of: value.bitPattern.littleEndian) { data.append(contentsOf: $0) }
    }

    /// float: wire type 5, 4 bytes little-endian.
    mutating func float(_ field: Int, _ value: Float) {
        key(field, wire: 5)
        withUnsafeBytes(of: value.bitPattern.littleEndian) { data.append(contentsOf: $0) }
    }

    mutating func bool(_ field: Int, _ value: Bool) {
        varint(field, value ? 1 : 0)
    }

    mutating func string(_ field: Int, _ value: String) {
        bytes(field, Data(value.utf8))
    }

    mutating func message(_ field: Int, _ value: PBWriter) {
        bytes(field, value.data)
    }

    private mutating func key(_ field: Int, wire: UInt64) {
        putVarint(UInt64(field) << 3 | wire)
    }

    private mutating func putVarint(_ value: UInt64) {
        var v = value
        while v >= 0x80 {
            data.append(UInt8(v & 0x7F) | 0x80)
            v >>= 7
        }
        data.append(UInt8(v))
    }
}

/// Minimal proto2 reader: keeps the last varint and the last length-delimited value per field.
struct PBMessage {
    private(set) var varints: [Int: UInt64] = [:]
    private(set) var blobs: [Int: Data] = [:]
    private(set) var blobList: [Int: [Data]] = [:]
    private(set) var fieldNumbers: [Int] = []

    init?(_ data: Data) {
        let b = [UInt8](data)
        var i = 0
        func readVarint() -> UInt64? {
            var result: UInt64 = 0
            var shift: UInt64 = 0
            while i < b.count, shift < 64 {
                let x = b[i]
                i += 1
                result |= UInt64(x & 0x7F) << shift
                if x & 0x80 == 0 { return result }
                shift += 7
            }
            return nil
        }
        while i < b.count {
            guard let key = readVarint() else { return nil }
            let field = Int(key >> 3)
            switch key & 7 {
            case 0:
                guard let v = readVarint() else { return nil }
                varints[field] = v
            case 1:
                guard b.count - i >= 8 else { return nil }
                i += 8
            case 2:
                guard let n = readVarint(), n <= UInt64(b.count - i) else { return nil }
                blobs[field] = Data(b[i..<(i + Int(n))])
                blobList[field, default: []].append(blobs[field]!)
                i += Int(n)
            case 5:
                guard b.count - i >= 4 else { return nil }
                i += 4
            default:
                return nil
            }
            fieldNumbers.append(field)
        }
    }

    func message(_ field: Int) -> PBMessage? {
        blobs[field].flatMap(PBMessage.init)
    }
}

enum MiCrypto {
    static func hmacSHA256(key: Data, _ message: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: key)))
    }

    /// HKDF-SHA256 with salt = phoneNonce ‖ watchNonce, IKM = auth key, info = "miwear-auth", 64 bytes.
    static func sessionKeyMaterial(authKey: Data, phoneNonce: Data, watchNonce: Data) -> Data {
        let okm = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: authKey),
                                         salt: phoneNonce + watchNonce,
                                         info: Data("miwear-auth".utf8),
                                         outputByteCount: 64)
        return okm.withUnsafeBytes { Data($0) }
    }

    static func aesBlock(key: Data, _ block: Data) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: 16)
        var moved = 0
        let status = key.withUnsafeBytes { k in
            block.withUnsafeBytes { b in
                CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode),
                        k.baseAddress, key.count, nil, b.baseAddress, 16, &out, 16, &moved)
            }
        }
        precondition(status == kCCSuccess, "AES block failed: \(status)")
        return out
    }

    /// AES-128-CCM (RFC 3610) with a 12-byte nonce and a 4-byte tag. Associated data is empty
    /// everywhere but in the bind result (docs/BIND.md section 3).
    /// Returns ciphertext ‖ tag. Apple frameworks have no CCM, so it is built on AES-ECB.
    static func ccmEncrypt(key: Data, nonce: Data, plaintext: Data, aad: Data = Data()) -> Data {
        precondition(nonce.count == 12)
        let p = [UInt8](plaintext)
        let tag = ccmTag(key: key, nonce: nonce, aad: [UInt8](aad), plaintext: p)
        return ccmKeystream(key: key, nonce: nonce, p) + Data(tag)
    }

    /// The reverse of ccmEncrypt: nil when the input is shorter than the tag or the tag doesn't match.
    static func ccmDecrypt(key: Data, nonce: Data, ciphertextAndTag: Data, aad: Data = Data()) -> Data? {
        precondition(nonce.count == 12)
        let c = [UInt8](ciphertextAndTag)
        guard c.count >= ccmTagLength else { return nil }
        let bodyLength = c.count - ccmTagLength
        let plaintext = ccmKeystream(key: key, nonce: nonce, Array(c[..<bodyLength]))
        let tag = ccmTag(key: key, nonce: nonce, aad: [UInt8](aad), plaintext: [UInt8](plaintext))
        var difference: UInt8 = 0
        for j in 0..<ccmTagLength { difference |= tag[j] ^ c[bodyLength + j] }
        return difference == 0 ? plaintext : nil
    }

    private static let ccmTagLength = 4
    /// Bytes of the length field: 15 minus the 12-byte nonce.
    private static let ccmLengthSize = 3

    private static func ccmCounterBlock(_ nonce: Data, _ counter: Int) -> Data {
        Data([UInt8(ccmLengthSize - 1)]) + nonce
            + Data([UInt8((counter >> 16) & 0xFF), UInt8((counter >> 8) & 0xFF), UInt8(counter & 0xFF)])
    }

    /// CBC-MAC over B0, the associated data (behind its 2-byte length) and the plaintext, each
    /// zero-padded to whole blocks, masked with counter block 0.
    private static func ccmTag(key: Data, nonce: Data, aad: [UInt8], plaintext p: [UInt8]) -> [UInt8] {
        precondition(aad.count < 0xFF00)
        var b0 = Data([UInt8((aad.isEmpty ? 0 : 0x40) | ((ccmTagLength - 2) / 2) << 3 | (ccmLengthSize - 1))]) + nonce
        b0.append(contentsOf: [UInt8((p.count >> 16) & 0xFF), UInt8((p.count >> 8) & 0xFF), UInt8(p.count & 0xFF)])
        var mac = aesBlock(key: key, b0)
        let a = aad.isEmpty ? [] : [UInt8(aad.count >> 8), UInt8(aad.count & 0xFF)] + aad
        for part in [a, p] {
            for start in stride(from: 0, to: part.count, by: 16) {
                var block = mac
                for j in 0..<min(16, part.count - start) { block[j] ^= part[start + j] }
                mac = aesBlock(key: key, Data(block))
            }
        }
        let s0 = aesBlock(key: key, ccmCounterBlock(nonce, 0))
        return (0..<ccmTagLength).map { mac[$0] ^ s0[$0] }
    }

    /// Counter blocks 1, 2, … XORed over the input: encrypts and decrypts alike.
    private static func ccmKeystream(key: Data, nonce: Data, _ input: [UInt8]) -> Data {
        var out = Data()
        for (n, start) in stride(from: 0, to: input.count, by: 16).enumerated() {
            let s = aesBlock(key: key, ccmCounterBlock(nonce, n + 1))
            for j in 0..<min(16, input.count - start) { out.append(input[start + j] ^ s[j]) }
        }
        return out
    }

    /// AES-128-CTR with the key reused as the initial counter block (the V2 channel cipher;
    /// the counter restarts for every message).
    static func ctr(key: Data, _ input: Data) -> Data {
        var cryptor: CCCryptorRef?
        let created = key.withUnsafeBytes { k in
            CCCryptorCreateWithMode(CCOperation(kCCEncrypt), CCMode(kCCModeCTR), CCAlgorithm(kCCAlgorithmAES),
                                    CCPadding(ccNoPadding), k.baseAddress, k.baseAddress, key.count,
                                    nil, 0, 0, CCModeOptions(kCCModeOptionCTR_BE), &cryptor)
        }
        precondition(created == kCCSuccess, "CTR init failed: \(created)")
        defer { CCCryptorRelease(cryptor) }
        var out = [UInt8](repeating: 0, count: input.count)
        var moved = 0
        let status = input.withUnsafeBytes { i in
            CCCryptorUpdate(cryptor, i.baseAddress, input.count, &out, out.count, &moved)
        }
        precondition(status == kCCSuccess, "CTR update failed: \(status)")
        return Data(out)
    }
}

enum MiAuth {
    static let commandTypeAuth: UInt64 = 1
    static let subtypeNonce: UInt64 = 26
    static let subtypeAuth: UInt64 = 27

    struct SessionKeys {
        let decryptionKey: Data
        let encryptionKey: Data
        let decryptionNonce: Data
        let encryptionNonce: Data
    }

    /// Step 1: Command{type 1, subtype 26, auth.appVerify{nonce}}. `appDeviceID` is the id a
    /// local bind gave the band (docs/BIND.md section 6); nil for a key from the vendor app.
    static func nonceCommand(phoneNonce: Data, appDeviceID: String? = nil) -> Data {
        var verify = PBWriter()
        verify.bytes(1, phoneNonce)
        if let appDeviceID { verify.string(2, appDeviceID) }
        var account = PBWriter()
        account.message(30, verify)
        var command = PBWriter()
        command.varint(1, commandTypeAuth)
        command.varint(2, subtypeNonce)
        command.message(3, account)
        return command.data
    }

    /// Step 3: derives the session keys, checks the watch's HMAC (nil means the auth key is
    /// wrong) and builds Command{type 1, subtype 27, auth.appConfirm{...}}.
    /// Varian identitas companion untuk diagnostik kanal rpk (0.3.2):
    /// jam mungkin membuka layanan berbeda tergantung device_type.
    enum CompanionVariant: String, CaseIterable {
        case ios = "iOS (AstroBox BLE)"
        case androidAstro = "Android (AstroBox force)"
        case androidGadgetbridge = "Android (Gadgetbridge penuh)"
    }

    static func confirmCommand(authKey: Data, phoneNonce: Data, watchNonce: Data, watchHmac: Data,
                               deviceName: String,
                               variant: CompanionVariant = .ios) -> (command: Data, keys: SessionKeys)? {
        let okm = [UInt8](MiCrypto.sessionKeyMaterial(authKey: authKey, phoneNonce: phoneNonce, watchNonce: watchNonce))
        let keys = SessionKeys(decryptionKey: Data(okm[0..<16]),
                               encryptionKey: Data(okm[16..<32]),
                               decryptionNonce: Data(okm[32..<36]),
                               encryptionNonce: Data(okm[36..<40]))

        guard MiCrypto.hmacSHA256(key: keys.decryptionKey, watchNonce + phoneNonce) == watchHmac else {
            return nil
        }

        var companion = PBWriter()
        switch variant {
        case .ios:
            // CompanionDevice as AstroBox sends it over BLE on iOS: device_type IOS (1,
            // always serialized), device_name, app_capability 0xFFFFFFFF.
            companion.varint(1, 1)
            companion.string(3, deviceName)
            companion.varint(4, 0xFFFF_FFFF)
        case .androidAstro:
            // AstroBox force_android: device_type ANDROID (0, serialized), name, capability.
            companion.varint(1, 0)
            companion.string(3, deviceName)
            companion.varint(4, 0xFFFF_FFFF)
        case .androidGadgetbridge:
            // Gadgetbridge AuthDeviceInfo persis: unknown1=0, phoneApiLevel (float),
            // phoneName, unknown3=224, region 2 huruf.
            companion.varint(1, 0)
            companion.float(2, 34)
            companion.string(3, deviceName)
            companion.varint(4, 224)
            companion.string(5, "ID")
        }

        let ccmNonce = keys.encryptionNonce + Data(count: 8)
        var confirm = PBWriter()
        confirm.bytes(1, MiCrypto.hmacSHA256(key: keys.encryptionKey, phoneNonce + watchNonce))
        confirm.bytes(2, MiCrypto.ccmEncrypt(key: keys.encryptionKey, nonce: ccmNonce, plaintext: companion.data))
        var account = PBWriter()
        account.message(32, confirm)
        var command = PBWriter()
        command.varint(1, commandTypeAuth)
        command.varint(2, subtypeAuth)
        command.message(3, account)
        return (command.data, keys)
    }

    /// Command{type 2 (System), subtype 1}: battery request.
    static func batteryCommand() -> Data {
        var command = PBWriter()
        command.varint(1, 2)
        command.varint(2, 1)
        return command.data
    }

    /// Command.system(4).power(2).battery(1).level(1)
    static func batteryLevel(_ command: PBMessage) -> UInt64? {
        guard let level = command.message(4)?.message(2)?.message(1)?.varints[1], level <= 100 else { return nil }
        return level
    }

    /// Whether the band is on its charger, from the same reply: battery(1).state(2), 1 charging,
    /// 2 or 3 not. Nil when the reply has no state.
    static func batteryCharging(_ command: PBMessage) -> Bool? {
        command.message(4)?.message(2)?.message(1)?.varints[2].map { $0 == 1 }
    }
}

extension MiAuth {
    /// Command{7, 0}: a notification shown on the band, field-for-field as Gadgetbridge
    /// sends it (XiaomiNotificationService.onNotification): package, appName (never empty,
    /// "notification is not shown otherwise"), title, unknown4 "", body, timestamp
    /// "yyyyMMdd'T'HHmmss" (local), id, key "0|<package>|<id>|null|<uid>", openOnPhone.
    /// 0.2.0 omitted key/openOnPhone and the S3 acked (7/16 icon query) but showed nothing.
    static func notificationCommand(id: UInt32, package: String = "id.rizky.s3probe",
                                    appName: String, title: String, body: String,
                                    isCall: Bool = false, date: Date = Date()) -> Data {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyyMMdd'T'HHmmss"
        var n3 = PBWriter()
        n3.string(1, package)
        n3.string(2, appName.isEmpty ? "UNKNOWN" : appName)
        n3.string(3, title)
        n3.string(4, "")
        n3.string(5, body)
        n3.string(6, format.string(from: date))
        n3.varint(7, UInt64(id))
        if isCall {
            n3.bool(8, true)   // isCall
            n3.bool(11, false) // repliesAllowed
        } else {
            n3.string(12, "0|\(package)|\(id)|null|\(Int(date.timeIntervalSince1970))")
            n3.bool(13, true)  // openOnPhone, needs key
        }
        var n2 = PBWriter()
        n2.message(1, n3)
        var notification = PBWriter()
        notification.message(3, n2)
        var command = PBWriter()
        command.varint(1, 7)
        command.varint(2, 0)
        command.message(9, notification)
        return command.data
    }

    /// Command{7, 7, notification(9).screenOnOnNotifications(7)}: wake the screen when a
    /// notification arrives (Gadgetbridge initialize + setScreenOnOnNotifications).
    static func screenOnNotificationsCommand(_ on: Bool) -> Data {
        var notification = PBWriter()
        notification.bool(7, on)
        var command = PBWriter()
        command.varint(1, 7)
        command.varint(2, 7)
        command.message(9, notification)
        return command.data
    }

    /// Command{7, 15, notification(9).notificationIconReply(14){package 1}}: answer to the
    /// watch's icon query (7/16). The watch then asks for the icon itself (7/15 request).
    static func iconReplyCommand(package: String) -> Data {
        var iconPackage = PBWriter()
        iconPackage.string(1, package)
        var notification = PBWriter()
        notification.message(14, iconPackage)
        var command = PBWriter()
        command.varint(1, 7)
        command.varint(2, 15)
        command.message(9, notification)
        return command.data
    }

    /// Command{22, 0, dataUpload(24).dataUploadRequest(1){type 1, md5sum 2, size 3}}.
    /// Type 50 = notification icon.
    static func dataUploadRequestCommand(type: UInt64, bytes: Data) -> Data {
        var request = PBWriter()
        request.varint(1, type)
        request.bytes(2, Data(Insecure.MD5.hash(data: bytes)))
        request.varint(3, UInt64(bytes.count))
        var upload = PBWriter()
        upload.message(1, request)
        var command = PBWriter()
        command.varint(1, 22)
        command.varint(2, 0)
        command.message(24, upload)
        return command.data
    }

    /// Upload payload: 0x00 | type | md5(16) | size(u32 LE) | bytes | crc32(u32 LE),
    /// split into chunks of chunkSize-4, each prefixed totalParts(u16 LE)|part(u16 LE).
    static func dataUploadChunks(type: UInt8, bytes: Data, chunkSize: Int) -> [Data] {
        var payload = Data([0x00, type])
        payload.append(Data(Insecure.MD5.hash(data: bytes)))
        let size = UInt32(bytes.count)
        payload.append(contentsOf: [UInt8(size & 0xFF), UInt8((size >> 8) & 0xFF),
                                    UInt8((size >> 16) & 0xFF), UInt8((size >> 24) & 0xFF)])
        payload.append(bytes)
        let crc = crc32(payload)
        payload.append(contentsOf: [UInt8(crc & 0xFF), UInt8((crc >> 8) & 0xFF),
                                    UInt8((crc >> 16) & 0xFF), UInt8((crc >> 24) & 0xFF)])
        let partSize = max(64, chunkSize - 4)
        let totalParts = (payload.count + partSize - 1) / partSize
        return (0..<totalParts).map { i in
            var chunk = Data()
            let total = UInt16(totalParts), part = UInt16(i + 1)
            chunk.append(contentsOf: [UInt8(total & 0xFF), UInt8(total >> 8),
                                      UInt8(part & 0xFF), UInt8(part >> 8)])
            chunk.append(payload.subdata(in: (i * partSize)..<min((i + 1) * partSize, payload.count)))
            return chunk
        }
    }

    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1 }
        }
        return crc ^ 0xFFFF_FFFF
    }

    /// Simple left-arrow icon bitmap in the pixel format the watch asked for
    /// (XiaomiBitmapUtils: 0 RGB565 LE, 1 RGB565 BE, 2 XRGB8888 LE, 3 ARGB8888 LE,
    /// 7 ARGB8565 LE, 8 ABGR8565 LE). Green arrow on dark background.
    static func arrowIconBitmap(size: Int, pixelFormat: Int) -> Data? {
        let n = max(8, min(size, 128))
        func isArrow(_ x: Int, _ y: Int) -> Bool {
            let fx = Double(x) / Double(n - 1), fy = Double(y) / Double(n - 1)
            let shaft = fy > 0.42 && fy < 0.58 && fx > 0.25 && fx < 0.9
            let head = fx < 0.45 && abs(fy - 0.5) < (fx - 0.08) * 0.9 && fx > 0.08
            return shaft || head
        }
        var out = Data()
        for y in 0..<n {
            for x in 0..<n {
                let (r, g, b): (UInt8, UInt8, UInt8) = isArrow(x, y) ? (0x2E, 0xCC, 0x71) : (0x10, 0x10, 0x18)
                let rgb565 = UInt16(r >> 3) << 11 | UInt16(g >> 2) << 5 | UInt16(b >> 3)
                switch pixelFormat {
                case 0: out.append(contentsOf: [UInt8(rgb565 & 0xFF), UInt8(rgb565 >> 8)])
                case 1: out.append(contentsOf: [UInt8(rgb565 >> 8), UInt8(rgb565 & 0xFF)])
                case 2, 3: out.append(contentsOf: [b, g, r, 0xFF])
                case 7: out.append(contentsOf: [0xFF, UInt8(rgb565 & 0xFF), UInt8(rgb565 >> 8)])
                case 8:
                    let bgr565 = UInt16(b >> 3) << 11 | UInt16(g >> 2) << 5 | UInt16(r >> 3)
                    out.append(contentsOf: [0xFF, UInt8(bgr565 & 0xFF), UInt8(bgr565 >> 8)])
                default: return nil
                }
            }
        }
        return out
    }

    // MARK: - Rpk (watch app) — Command type 20, rpk field 22 in Command.
    // Gadgetbridge XiaomiRpkService: list 20/0, install 20/1, installed 20/2,
    // launch 20/4, launched 20/6 (rpkDel = app), session end 20/7, message 20/8.
    // Install upload uses data-upload type 64 (TYPE_RPK).

    private static func rpkRef(id: String, sha: Data?) -> PBWriter {
        var ref = PBWriter()
        ref.string(1, id)
        if let sha { ref.bytes(2, sha) }
        return ref
    }

    private static func rpkCommand(subtype: UInt64, _ fill: (inout PBWriter) -> Void) -> Data {
        var rpk = PBWriter()
        fill(&rpk)
        var command = PBWriter()
        command.varint(1, 20)
        command.varint(2, subtype)
        command.message(22, rpk)
        return command.data
    }

    /// Command{20, 0}: list installed rpks (reply carries id + sha per app).
    static func rpkListCommand() -> Data {
        var command = PBWriter()
        command.varint(1, 20)
        command.varint(2, 0)
        return command.data
    }

    /// Command{type, subtype} polos untuk query kontrol diagnostik.
    static func plainCommand(type: UInt64, subtype: UInt64) -> Data {
        var command = PBWriter()
        command.varint(1, type)
        command.varint(2, subtype)
        return command.data
    }

    /// Varian 20/0 dengan field rpk(22) kosong ikut terkirim.
    static func rpkListCommandEmptyField() -> Data {
        rpkCommand(subtype: 0) { _ in }
    }

    /// Varian 20/0 dengan rpk.rpkList(1) kosong ikut terkirim.
    static func rpkListCommandEmptyList() -> Data {
        rpkCommand(subtype: 0) { rpk in rpk.message(1, PBWriter()) }
    }

    /// Command{20, 1, rpk.rpkInfo(2){id 1, unknown2=versionCode 2, size 3}}.
    /// Watch answers 20/1 rpkInstallStart.cmd, 0 = accepted, then upload type 64.
    static func rpkInstallCommand(id: String, versionCode: UInt64, size: Int) -> Data {
        rpkCommand(subtype: 1) { rpk in
            var info = PBWriter()
            info.string(1, id)
            info.varint(2, versionCode)
            info.varint(3, UInt64(size))
            rpk.message(2, info)
        }
    }

    /// Command{20, 4, rpk.rpkLaunch(6){app 1, wearPackage 2}}.
    static func rpkLaunchCommand(id: String, sha: Data?) -> Data {
        rpkCommand(subtype: 4) { rpk in
            var launch = PBWriter()
            launch.message(1, rpkRef(id: id, sha: sha))
            launch.string(2, id)
            rpk.message(6, launch)
        }
    }

    /// Command{20, 8, rpk.rpkMessage(9){app 1, payload 2}} — UTF-8 JSON for the watch app.
    static func rpkMessageCommand(id: String, sha: Data?, payload: Data) -> Data {
        rpkCommand(subtype: 8) { rpk in
            var message = PBWriter()
            message.message(1, rpkRef(id: id, sha: sha))
            message.bytes(2, payload)
            rpk.message(9, message)
        }
    }

    /// Command{20, 7, rpk.rpkSessionEnd(8){app 1, unknown2=1}}.
    static func rpkSessionEndCommand(id: String, sha: Data?) -> Data {
        rpkCommand(subtype: 7) { rpk in
            var end = PBWriter()
            end.message(1, rpkRef(id: id, sha: sha))
            end.varint(2, 1)
            rpk.message(8, end)
        }
    }

    /// Command{2, 18, system(4).findDevice(5)}: 0 starts vibrating, 1 stops.
    static func findBandCommand(start: Bool) -> Data {
        var system = PBWriter()
        system.varint(5, start ? 0 : 1)
        var command = PBWriter()
        command.varint(1, 2)
        command.varint(2, 18)
        command.message(4, system)
        return command.data
    }

    /// Command{2, 17, system(4).findDevice(5) = 1}: the phone stopped ringing on its own
    /// (docs/STAY-CONNECTED.md section 1).
    static func findPhoneStopCommand() -> Data {
        var system = PBWriter()
        system.varint(5, 1)
        var command = PBWriter()
        command.varint(1, 2)
        command.varint(2, 17)
        command.message(4, system)
        return command.data
    }

    /// The band's Find Phone (Command{2, 17}): true to start ringing (findDevice 0 or missing),
    /// false to stop (any other value), nil without a system field.
    static func findPhoneRequest(_ command: PBMessage) -> Bool? {
        guard command.varints[1] == 2, command.varints[2] == 17, let system = command.message(4) else { return nil }
        return (system.varints[5] ?? 0) == 0
    }

    // MARK: - Watchface — Command type 4, watchface field 6 in Command.
    // Gadgetbridge XiaomiWatchfaceService: list 4/0, set 4/1, delete 4/2,
    // install 4/4. Install: watchfaceInstallStart(6){id 1, size 2}, jam
    // membalas installStatus(5) (0 = terima, 2 = sudah terpasang), lalu
    // data-upload type 16, selesai -> set 4/1 watchfaceId(2).

    private static func watchfaceCommand(subtype: UInt64, _ fill: (inout PBWriter) -> Void) -> Data {
        var wf = PBWriter()
        fill(&wf)
        var command = PBWriter()
        command.varint(1, 4)
        command.varint(2, subtype)
        command.message(6, wf)
        return command.data
    }

    static func watchfaceListCommand() -> Data { plainCommand(type: 4, subtype: 0) }

    static func watchfaceInstallCommand(id: String, size: Int) -> Data {
        watchfaceCommand(subtype: 4) { wf in
            var start = PBWriter()
            start.string(1, id)
            start.varint(2, UInt64(size))
            wf.message(6, start)
        }
    }

    static func watchfaceSetCommand(id: String) -> Data {
        watchfaceCommand(subtype: 1) { wf in wf.string(2, id) }
    }
}
