import CoreBluetooth
import Foundation
import UIKit

/// Tahap 1: sesi BLE V2 ke Watch S3 — SessionConfig, auth (device_type iOS),
/// lalu notifikasi petunjuk belokan contoh (protobuf type 7).
/// Auth key hanya dibaca dari folder Mi Fitness pilihan pengguna dan disimpan
/// di Keychain; tidak pernah di-log, tidak pernah dikirim ke mana pun.
final class WatchLink: NSObject, ObservableObject {
    @Published var log: [String] = []
    @Published var status = "Belum tersambung"
    @Published var keyReady = false
    @Published var authed = false
    @Published var battery: Int?
    @Published var companionVariant: MiAuth.CompanionVariant = .ios

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var rx: CBCharacteristic?
    private var tx: CBCharacteristic?
    private var buffer: [UInt8] = []
    private var seq: UInt8 = 0
    private var sentFrames: [UInt8: Data] = [:]
    private var writeQueue: [Data] = []
    private var phoneNonce = Data()
    private var keys: MiAuth.SessionKeys?
    private var candidateKeys: [Data] = []
    private var keyIndex = 0
    private var notifID: UInt32 = 1
    private var timeoutWork: DispatchWorkItem?
    private var iconPackage: String?
    private var pendingIcon: Data?

    private static let serviceUUID = CBUUID(string: "FE95")
    private static let rxUUID = CBUUID(string: "005E")
    private static let txUUID = CBUUID(string: "005F")
    private static let vaultAccount = "s3-auth-keys"

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
        let stored = Vault.get(Self.vaultAccount) ?? ""
        candidateKeys = stored.split(separator: ",").compactMap { Self.hexData(String($0)) }
        keyReady = !candidateKeys.isEmpty
        if keyReady { note("Auth key tersimpan di Keychain (\(candidateKeys.count) kandidat). Siap sambung.") }
    }

    // MARK: - Auth key dari folder Mi Fitness

    func importKeys(from url: URL) {
        do {
            let found = try KeyLoader.load(from: url)
            // Utamakan perangkat bernama Watch S3; sisanya jadi kandidat cadangan.
            let sorted = found.sorted {
                $0.name.localizedCaseInsensitiveContains("S3") && !$1.name.localizedCaseInsensitiveContains("S3")
            }
            candidateKeys = sorted.map(\.data)
            Vault.set(sorted.map { $0.hex.lowercased() }.joined(separator: ","), for: Self.vaultAccount)
            keyReady = true
            note("Folder terbaca: \(found.count) perangkat, auth key disimpan di Keychain (tidak ditampilkan).")
            for k in sorted { note("Kandidat: \(k.name.isEmpty ? "(tanpa nama)" : k.name)") }
        } catch {
            note("Gagal membaca folder Mi Fitness: \(error.localizedDescription)")
            note("Pastikan yang dipilih folder Mi Fitness di Files > Di iPhone Saya.")
        }
    }

    func forgetKeys() {
        Vault.remove(Self.vaultAccount)
        candidateKeys = []
        keyReady = false
        note("Auth key dihapus dari Keychain.")
    }

    private static func hexData(_ hex: String) -> Data? {
        let clean = hex.lowercased()
        guard clean.count == 32, clean.allSatisfy(\.isHexDigit) else { return nil }
        var out = Data()
        var i = clean.startIndex
        while i < clean.endIndex {
            let j = clean.index(i, offsetBy: 2)
            out.append(UInt8(clean[i..<j], radix: 16) ?? 0)
            i = j
        }
        return out
    }

    // MARK: - Sambung + auth

    func connectAndAuth() {
        guard central.state == .poweredOn else {
            note("Bluetooth belum nyala (status \(central.state.rawValue)).")
            return
        }
        guard !candidateKeys.isEmpty else {
            note("Auth key belum ada. Pilih folder Mi Fitness dulu (tombol 1).")
            return
        }
        disconnect(silent: true)
        keyIndex = 0
        let connected = central.retrieveConnectedPeripherals(withServices: [Self.serviceUUID])
        guard let watch = connected.first(where: { ($0.name ?? "").localizedCaseInsensitiveContains("Watch S3") })
                ?? connected.first else {
            note("Jam tidak ditemukan di perangkat terhubung FE95. Pastikan S3 terhubung di Bluetooth iPhone, lalu coba lagi.")
            return
        }
        peripheral = watch
        watch.delegate = self
        status = "Menyambung ke \(watch.name ?? "jam")…"
        note("Menyambung ke \(watch.name ?? "jam")… (tutup Mi Fitness sebentar kalau macet)")
        central.connect(watch, options: nil)
        armTimeout(25, "Timeout menyambung/auth. Tutup Mi Fitness, dekatkan iPhone ke jam, coba lagi.")
    }

    func disconnect(silent: Bool = false) {
        timeoutWork?.cancel()
        if let p = peripheral { central.cancelPeripheralConnection(p) }
        peripheral = nil; rx = nil; tx = nil
        keys = nil; authed = false; battery = nil
        uploadActive = false; installQueued = false; installAwaitingList = false
        faceUploading = false; faceBytes = nil; faceTimeoutWork?.cancel()
        installTimeoutWork?.cancel()
        buffer = []; writeQueue = []; sentFrames = [:]; seq = 0; phoneNonce = Data()
        status = "Belum tersambung"
        if !silent { note("Sambungan diputus, kanal dikembalikan ke Mi Fitness.") }
    }

    func sendTurnNotification() {
        guard authed else { note("Belum auth. Sambungkan dulu (tombol 2)."); return }
        notifID &+= 1
        let cmd = MiAuth.notificationCommand(
            id: notifID, appName: "S3 Navi",
            title: "Belok kiri 200 m",
            body: "Jl. Malioboro — contoh petunjuk belokan Tahap 1")
        sendCommand(cmd, encrypted: true)
        note("Notifikasi belokan contoh dikirim ke jam. Cek layar jam.")
    }

    // MARK: - Tahap 2: aplikasi jam full-screen (.rpk) + peta vektor

    private var rpkSha: Data?
    private var pendingUpload: (type: UInt8, bytes: Data)?
    private var pendingMapPayload: Data?
    // Serialisasi operasi: jam mengabaikan perintah install selagi upload data
    // lain (mis. ikon notifikasi 65 KB) masih berjalan — Gadgetbridge pun
    // menolak upload kedua selagi satu upload aktif.
    private var uploadActive = false
    private var installQueued = false
    private var installAwaitingList = false
    private var installAttempt = 0
    private var installTimeoutWork: DispatchWorkItem?

    /// Tombol 4: pasang aplikasi jam S3 Navi (.rpk tertanam) ke Watch S3.
    /// Urutan: tunggu upload lain selesai → minta daftar aplikasi 20/0 dulu
    /// (membangunkan layanan rpk + bukti kanal 20 hidup) → install 20/1 →
    /// tunggu balasan status 0 → upload type 64. Timeout 15 dtk: retry sekali
    /// dengan versionCode besar (konstanta yang dipakai AstroBox).
    func installWatchApp() {
        guard authed else { note("Belum auth. Sambungkan dulu (tombol 2)."); return }
        let rpk = WatchApp.rpk
        guard !rpk.isEmpty else { note("File .rpk tertanam kosong — build rusak."); return }
        installAttempt = 0
        if uploadActive || !writeQueue.isEmpty {
            installQueued = true
            note("Upload lain masih jalan — pemasangan aplikasi jam diantre, jalan otomatis sesudahnya.")
            return
        }
        beginInstall()
    }

    private func beginInstall() {
        installQueued = false
        installAwaitingList = true
        note("Minta daftar aplikasi jam dulu (20/0) sebelum pasang…")
        sendCommand(MiAuth.rpkListCommand(), encrypted: true)
        // Kalau daftar tidak dibalas, tetap coba install langsung.
        armInstallTimeout(8) { [weak self] in
            guard let self, self.installAwaitingList else { return }
            self.installAwaitingList = false
            self.note("Daftar aplikasi tidak dibalas 8 dtk — lanjut minta pasang langsung.")
            self.sendInstallCommand()
        }
    }

    private func sendInstallCommand() {
        let rpk = WatchApp.rpk
        let version: UInt64 = installAttempt == 0 ? WatchApp.versionCode : 114514
        note("Minta pasang aplikasi jam \(WatchApp.packageID) (\(rpk.count) byte, versionCode \(version), percobaan \(installAttempt + 1))…")
        sendCommand(MiAuth.rpkInstallCommand(id: WatchApp.packageID,
                                             versionCode: version,
                                             size: rpk.count), encrypted: true)
        armInstallTimeout(15) { [weak self] in
            guard let self, self.authed else { return }
            if self.installAttempt == 0 {
                self.installAttempt = 1
                self.note("Timeout 15 dtk: jam tidak membalas minta pasang (20/1). Coba varian versionCode besar…")
                self.sendInstallCommand()
            } else {
                self.note("Timeout lagi: jam tetap tidak membalas 20/1. Tutup Mi Fitness, putuskan sambungan, sambung ulang (tombol 2), lalu tombol 4 lagi. Kirim log ini ke Kijang.")
            }
        }
    }

    private func armInstallTimeout(_ seconds: TimeInterval, _ action: @escaping () -> Void) {
        installTimeoutWork?.cancel()
        let work = DispatchWorkItem(block: action)
        installTimeoutWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    /// Tombol 6: diagnostik daftar aplikasi jam saja.
    func listWatchApps() {
        guard authed else { note("Belum auth. Sambungkan dulu (tombol 2)."); return }
        note("Minta daftar aplikasi jam (20/0)…")
        sendCommand(MiAuth.rpkListCommand(), encrypted: true)
        armInstallTimeout(8) { [weak self] in
            self?.note("Timeout 8 dtk: daftar aplikasi (20/0) tidak dibalas jam.")
        }
    }

    // MARK: - Watchface peta full-screen (0.4.0, kanal type 4)

    private var faceStep = 0
    private var faceBytes: Data?
    private var faceInstallStart: Date?
    private var faceUploading = false
    private var faceTimeoutWork: DispatchWorkItem?

    /// Tombol 8: bangun watchface peta contoh di iPhone, minta pasang
    /// (4/4), upload type 16 sesudah jam menerima, lalu aktifkan (4/1).
    func installWatchface() { beginWatchfaceInstall(step: 0) }

    /// Tombol 9: pasang ulang ID yang sama dengan gambar posisi bergerak;
    /// log mencatat waktu total buat menilai update berkala.
    func updateWatchface() {
        faceStep += 1
        beginWatchfaceInstall(step: faceStep)
    }

    private func beginWatchfaceInstall(step: Int) {
        guard authed else { note("Belum auth. Sambungkan dulu (tombol 2)."); return }
        guard !uploadActive, !faceUploading else {
            note("Upload lain masih jalan — tunggu selesai dulu, lalu tekan lagi.")
            return
        }
        let bytes = Watchface.build(step: step)
        faceBytes = bytes
        faceInstallStart = Date()
        note("Watchface peta langkah \(step) dibangun di iPhone: \(bytes.count) byte. Minta pasang ke jam (4/4, id \(Watchface.faceID))…")
        sendCommand(MiAuth.watchfaceInstallCommand(id: Watchface.faceID, size: bytes.count),
                    encrypted: true)
        faceTimeoutWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.note("Timeout 15 dtk: jam tidak membalas minta pasang watchface (4/4). Kirim log ini ke Kijang.")
        }
        faceTimeoutWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: work)
    }

    private func finishWatchfaceUpload() {
        faceUploading = false
        let elapsed = faceInstallStart.map { Date().timeIntervalSince($0) } ?? 0
        note(String(format: "Upload watchface terkirim semua. Total sejak minta pasang: %.1f dtk. Mengaktifkan watchface (4/1)…", elapsed))
        sendCommand(MiAuth.watchfaceSetCommand(id: Watchface.faceID), encrypted: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.authed else { return }
            self.sendCommand(MiAuth.watchfaceListCommand(), encrypted: true)
        }
    }

    // MARK: - Diagnostik 0.3.2 kanal rpk

    private var diagRunning = false

    /// Tombol 7: rangkaian uji berurutan dengan jeda — kontrol yang diketahui
    /// dibalas (baterai 2/1, info perangkat 2/2, daftar watchface 4/0,
    /// item tampilan 2/29), lalu varian 20/0 (polos, field rpk kosong,
    /// rpkList kosong), ditutup kontrol baterai lagi. Semua hex tercatat.
    func runRpkDiagnostics() {
        guard authed else { note("Belum auth. Sambungkan dulu (tombol 2)."); return }
        diagRunning = true
        note("=== Diagnostik kanal rpk mulai (varian auth: \(companionVariant.rawValue)) ===")
        let steps: [(String, Data)] = [
            ("kontrol baterai 2/1", MiAuth.batteryCommand()),
            ("kontrol info perangkat 2/2", MiAuth.plainCommand(type: 2, subtype: 2)),
            ("kontrol daftar watchface 4/0", MiAuth.plainCommand(type: 4, subtype: 0)),
            ("kontrol item tampilan 2/29", MiAuth.plainCommand(type: 2, subtype: 29)),
            ("uji 20/0 polos", MiAuth.rpkListCommand()),
            ("uji 20/0 field rpk kosong", MiAuth.rpkListCommandEmptyField()),
            ("uji 20/0 rpkList kosong", MiAuth.rpkListCommandEmptyList()),
            ("kontrol baterai 2/1 penutup", MiAuth.batteryCommand()),
        ]
        for (i, step) in steps.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 6) { [weak self] in
                guard let self, self.authed else { return }
                self.note("→ diag: \(step.0)")
                self.sendCommand(step.1, encrypted: true)
                if i == steps.count - 1 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
                        self?.diagRunning = false
                        self?.note("=== Diagnostik selesai. Kirim log ini ke Kijang. ===")
                    }
                }
            }
        }
    }

    /// Tombol 5: buka aplikasi jam dan kirim data peta+belokan contoh (JSON vektor).
    func sendMapToWatch() {
        guard authed else { note("Belum auth. Sambungkan dulu (tombol 2)."); return }
        let payload: [String: Any] = [
            "arrow": "left", "dist": "200 m", "road": "Jl. Malioboro",
            "route": [[0.5, 0.95], [0.5, 0.62], [0.5, 0.45], [0.28, 0.45], [0.16, 0.45]],
            "roads": [[[0.05, 0.45], [0.95, 0.45]], [[0.5, 0.05], [0.5, 0.98]],
                      [[0.16, 0.1], [0.16, 0.9]], [[0.82, 0.12], [0.82, 0.88]],
                      [[0.05, 0.72], [0.95, 0.72]], [[0.05, 0.2], [0.95, 0.2]]],
            "pos": [0.5, 0.62], "heading": 0, "vibrate": true,
        ]
        pendingMapPayload = try? JSONSerialization.data(withJSONObject: payload)
        note("Minta daftar aplikasi jam (buat sha) lalu buka S3 Navi…")
        sendCommand(MiAuth.rpkListCommand(), encrypted: true)
    }

    private func launchAndSendMap() {
        guard let payload = pendingMapPayload else { return }
        note("Membuka aplikasi jam \(WatchApp.packageID)…")
        sendCommand(MiAuth.rpkLaunchCommand(id: WatchApp.packageID, sha: rpkSha), encrypted: true)
        // Beri jam waktu membuka aplikasi, lalu kirim pesan + tutup sesi.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard let self, self.authed else { return }
            self.sendCommand(MiAuth.rpkMessageCommand(id: WatchApp.packageID, sha: self.rpkSha,
                                                      payload: payload), encrypted: true)
            self.note("Data peta+belokan dikirim ke aplikasi jam (\(payload.count) byte JSON). Cek layar jam full-screen.")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self, self.authed else { return }
                self.sendCommand(MiAuth.rpkSessionEndCommand(id: WatchApp.packageID, sha: self.rpkSha),
                                 encrypted: true)
            }
        }
    }

    private func startUpload(type: UInt8, bytes: Data) {
        uploadActive = true
        pendingUpload = (type, bytes)
        sendCommand(MiAuth.dataUploadRequestCommand(type: UInt64(type), bytes: bytes), encrypted: true)
        note("Minta upload type \(type), \(bytes.count) byte…")
    }

    func requestBattery() {
        guard authed else { note("Belum auth."); return }
        sendCommand(MiAuth.batteryCommand(), encrypted: true)
        note("Minta baterai jam…")
    }

    // MARK: - Framing

    static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined(separator: " ")
    }

    private func sendCommand(_ protobuf: Data, encrypted: Bool) {
        if let cmd = PBMessage(protobuf), cmd.varints[1] == 20 {
            note("→ hex type20 plaintext: \(Self.hex(protobuf))")
        }
        var body = protobuf
        if encrypted, let keys { body = MiCrypto.ctr(key: keys.encryptionKey, protobuf) }
        let payload = Data([0x01, encrypted ? 0x02 : 0x01]) + body
        let frame = MiFrame.encode(kind: MiFrame.kindData, seq: seq, payload: payload)
        sentFrames[seq] = frame
        seq &+= 1
        send(frame)
    }

    /// Kanal data (2), plaintext: potongan upload file.
    private func sendDataChunk(_ chunk: Data) {
        let payload = Data([0x02, 0x01]) + chunk
        let frame = MiFrame.encode(kind: MiFrame.kindData, seq: seq, payload: payload)
        sentFrames[seq] = frame
        seq &+= 1
        send(frame)
    }

    private func send(_ frame: Data) {
        guard let p = peripheral, tx != nil else { return }
        let size = max(20, p.maximumWriteValueLength(for: .withoutResponse))
        var offset = 0
        while offset < frame.count {
            writeQueue.append(frame.subdata(in: offset..<min(offset + size, frame.count)))
            offset += size
        }
        pump()
    }

    private func pump() {
        guard let p = peripheral, let tx else { return }
        while !writeQueue.isEmpty, p.canSendWriteWithoutResponse {
            p.writeValue(writeQueue.removeFirst(), for: tx, type: .withoutResponse)
        }
        if writeQueue.isEmpty, uploadActive, pendingUpload == nil, faceUploading {
            uploadActive = false
            finishWatchfaceUpload()
        }
        if writeQueue.isEmpty, uploadActive, pendingUpload == nil {
            // Semua potongan upload sudah terkirim; beri jam jeda memproses,
            // lalu jalankan pemasangan yang diantre bila ada.
            uploadActive = false
            if installQueued {
                note("Upload selesai terkirim — lanjut pemasangan aplikasi jam yang diantre.")
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                    guard let self, self.authed, self.installQueued else { return }
                    self.beginInstall()
                }
            }
        }
    }

    private func receive(_ chunk: Data) {
        buffer.append(contentsOf: chunk)
        for packet in MiFrame.drain(&buffer) {
            switch packet.kind {
            case MiFrame.kindSessionConfig:
                if phoneNonce.isEmpty { startAuth() }
            case MiFrame.kindData:
                send(MiFrame.encode(kind: MiFrame.kindAck, seq: packet.seq, payload: Data()))
                decode(packet)
            case MiFrame.kindAck:
                break
            case MiFrame.kindNack:
                let resend = MiFrame.resendSeqs(next: seq, nack: packet.seq)
                for s in resend { if let f = sentFrames[s] { send(f) } }
            default:
                break
            }
        }
    }

    private func decode(_ packet: MiFrame.Packet) {
        guard packet.payload.count >= 2 else { return }
        let channel = packet.payload[0] & 0x0F
        let opcode = packet.payload[1]
        var body = Data(packet.payload.dropFirst(2))
        if opcode == 2 {
            guard let keys else { return }
            body = MiCrypto.ctr(key: keys.decryptionKey, body)
        }
        guard channel == 1, let command = PBMessage(body) else {
            note("← paket kanal \(channel) opcode \(opcode) tidak terparse: \(Self.hex(body))")
            return
        }
        if command.varints[1] == 20 || diagRunning {
            note("← hex type\(command.varints[1] ?? 0)/\(command.varints[2] ?? 0): \(Self.hex(body))")
        }
        handle(command)
    }

    private func startAuth() {
        var nonce = Data(count: 16)
        _ = nonce.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
        phoneNonce = nonce
        status = "Auth langkah 1/2…"
        note("→ auth 1/2 (nonce)")
        sendCommand(MiAuth.nonceCommand(phoneNonce: nonce), encrypted: false)
    }

    private func handle(_ command: PBMessage) {
        let type = command.varints[1] ?? 0
        let subtype = command.varints[2] ?? 0
        switch (type, subtype) {
        case (MiAuth.commandTypeAuth, MiAuth.subtypeNonce):
            guard let verify = command.message(3)?.message(31),
                  let watchNonce = verify.blobs[1], let watchHmac = verify.blobs[2] else {
                note("Balasan auth tidak lengkap — kanal mungkin dipegang Mi Fitness. Tutup Mi Fitness lalu coba lagi.")
                return
            }
            guard keyIndex < candidateKeys.count else { note("Semua kandidat auth key ditolak."); return }
            guard let result = MiAuth.confirmCommand(
                authKey: candidateKeys[keyIndex], phoneNonce: phoneNonce,
                watchNonce: watchNonce, watchHmac: watchHmac,
                deviceName: UIDevice.current.name,
                variant: companionVariant) else {
                keyIndex += 1
                if keyIndex < candidateKeys.count {
                    note("Kandidat key \(keyIndex) tidak cocok, coba kandidat berikutnya…")
                    phoneNonce = Data()
                    startAuth()
                } else {
                    note("Auth key tidak cocok. Mungkin key berubah (unpair/reset) — baca ulang folder Mi Fitness.")
                    status = "Auth gagal"
                }
                return
            }
            keys = result.keys
            status = "Auth langkah 2/2…"
            note("HMAC jam cocok. → auth 2/2 (varian \(companionVariant.rawValue))")
            sendCommand(result.command, encrypted: false)

        case (MiAuth.commandTypeAuth, MiAuth.subtypeAuth):
            authed = true
            timeoutWork?.cancel()
            status = "Tersambung + auth OK"
            note("Auth BERHASIL. Kanal terenkripsi AES-128-CTR jalan.")
            sendCommand(MiAuth.screenOnNotificationsCommand(true), encrypted: true)
            requestBattery()

        case (2, 1):
            if let level = MiAuth.batteryLevel(command) {
                battery = Int(level)
                note("Baterai jam: \(level)%\(MiAuth.batteryCharging(command) == true ? " (mengisi)" : "")")
            }

        case (7, 16):
            // Jam menanyakan ikon aplikasi notifikasi; jawab supaya ikon panah terupload.
            let pkg = command.message(9)?.message(16)?.blobs[1]
                .flatMap { String(data: $0, encoding: .utf8) } ?? "id.rizky.s3probe"
            iconPackage = pkg
            note("← jam tanya ikon notifikasi untuk \(pkg) (7/16), menjawab…")
            sendCommand(MiAuth.iconReplyCommand(package: pkg), encrypted: true)

        case (7, 15):
            let req = command.message(9)?.message(15)
            let status = req?.varints[1] ?? 0
            let pixelFormat = Int(req?.varints[2] ?? 0)
            let size = Int(req?.varints[3] ?? 48)
            note("← jam minta ikon: status \(status), pixelFormat \(pixelFormat), ukuran \(size) (7/15)")
            if status == 0, let icon = MiAuth.arrowIconBitmap(size: size, pixelFormat: pixelFormat) {
                startUpload(type: 50, bytes: icon)
            }

        case (7, _):
            note("← balasan notifikasi dari jam (7/\(subtype))")

        case (20, 0):
            let apps = command.message(22)?.message(1)?.blobList[1] ?? []
            var names: [String] = []
            for raw in apps {
                guard let info = PBMessage(raw),
                      let id = info.blobs[1].flatMap({ String(data: $0, encoding: .utf8) }) else { continue }
                names.append(id)
                if id == WatchApp.packageID { rpkSha = info.blobs[2] }
            }
            note("← daftar aplikasi jam (\(names.count)): \(names.joined(separator: ", "))")
            installTimeoutWork?.cancel()
            if installAwaitingList {
                installAwaitingList = false
                sendInstallCommand()
            }
            if pendingMapPayload != nil {
                if rpkSha == nil {
                    note("S3 Navi belum terpasang di jam. Tekan tombol 4 dulu buat memasangnya.")
                    pendingMapPayload = nil
                } else {
                    launchAndSendMap()
                }
            }

        case (20, 1):
            installTimeoutWork?.cancel()
            let status = command.message(22)?.message(3)?.varints[1] ?? 99
            let slice = command.message(22)?.message(3)?.varints[2]
            if status == 0 {
                note("← jam menerima pemasangan aplikasi (20/1 status 0\(slice.map { ", slice \($0)" } ?? "")), mengupload .rpk…")
                startUpload(type: 64, bytes: WatchApp.rpk)
            } else {
                note("← pemasangan aplikasi DITOLAK jam, status \(status) (20/1).")
            }

        case (20, 2):
            let code = command.message(22)?.message(4)?.varints[1]
            note("← hasil pemasangan aplikasi jam (20/2\(code.map { ", kode \($0)" } ?? "")). \(code == 0 || code == nil ? "Tekan tombol 5 buat membuka peta full-screen." : "Kode bukan 0 = gagal/verifikasi ditolak.")")
            sendCommand(MiAuth.rpkListCommand(), encrypted: true)

        case (20, 6):
            note("← aplikasi jam terbuka (20/6).")

        case (20, _):
            note("← balasan aplikasi jam (20/\(subtype))")

        case (22, 0):
            let ack = command.message(24)?.message(2)
            let unknown2 = ack?.varints[2] ?? 0
            let resume = ack?.varints[4] ?? 0
            let chunkSize = Int(ack?.varints[5] ?? 2048)
            note("← ack upload: unknown2 \(unknown2), resume \(resume), chunkSize \(chunkSize) (22/0)")
            if let upload = pendingUpload {
                let chunks = MiAuth.dataUploadChunks(type: upload.type, bytes: upload.bytes,
                                                     chunkSize: chunkSize)
                for chunk in chunks { sendDataChunk(chunk) }
                note("Upload terkirim \(chunks.count) potongan. Menunggu jam selesai…")
                pendingUpload = nil
            }

        case (4, 0):
            let faces = command.message(6)?.message(1)?.blobList[1] ?? []
            var lines: [String] = []
            for raw in faces {
                guard let info = PBMessage(raw) else { continue }
                let id = info.blobs[1].flatMap { String(data: $0, encoding: .utf8) } ?? "?"
                let name = info.blobs[2].flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let active = (info.varints[3] ?? 0) != 0
                lines.append("\(id) \(name)\(active ? " [AKTIF]" : "")")
            }
            note("← daftar watchface jam (\(lines.count)): \(lines.joined(separator: "; "))")

        case (4, 1):
            let ack = command.message(6)?.varints[4]
            let elapsed = faceInstallStart.map { Date().timeIntervalSince($0) } ?? 0
            note(String(format: "← watchface diaktifkan (4/1%@). Total pasang+aktif: %.1f dtk. Cek layar jam — harusnya peta full-screen.", ack.map { ", ack \($0)" } ?? "", elapsed))

        case (4, 4):
            faceTimeoutWork?.cancel()
            let status = command.message(6)?.varints[5] ?? 99
            if status == 0 || status == 2 {
                note("← jam menerima pemasangan watchface (4/4 status \(status)\(status == 2 ? " = sudah ada, ditimpa" : "")), mengupload type 16…")
                if let bytes = faceBytes {
                    faceUploading = true
                    startUpload(type: 16, bytes: bytes)
                }
            } else {
                note("← pemasangan watchface DITOLAK jam, status \(status) (4/4). Kirim log ini ke Kijang.")
            }

        case (4, _):
            let wf = command.message(6)
            note("← balasan watchface (4/\(subtype), field \(wf?.fieldNumbers.map(String.init).joined(separator: ",") ?? "-"))")

        default:
            note("← perintah \(type)/\(subtype) dari jam")
        }
    }

    private func armTimeout(_ seconds: TimeInterval, _ message: String) {
        timeoutWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.authed else { return }
            self.note(message)
            self.status = "Timeout"
        }
        timeoutWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    func note(_ text: String) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        log.append("[\(f.string(from: Date()))] \(text)")
        if log.count > 200 { log.removeFirst(log.count - 200) }
    }

    var logText: String { log.joined(separator: "\n") }
}

extension WatchLink: CBCentralManagerDelegate, CBPeripheralDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        note(central.state == .poweredOn ? "Bluetooth nyala, siap." : "Bluetooth status \(central.state.rawValue).")
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        note("Tersambung, membaca layanan FE95…")
        peripheral.discoverServices([Self.serviceUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        note("Gagal menyambung: \(error?.localizedDescription ?? "?")")
        status = "Gagal menyambung"
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        if authed || self.peripheral != nil {
            note("Jam terputus\(error.map { ": \($0.localizedDescription)" } ?? "").")
        }
        authed = false
        status = "Belum tersambung"
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let service = peripheral.services?.first(where: { $0.uuid == Self.serviceUUID }) else {
            note("Layanan FE95 tidak ditemukan.")
            return
        }
        peripheral.discoverCharacteristics([Self.rxUUID, Self.txUUID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        for c in service.characteristics ?? [] {
            if c.uuid == Self.rxUUID { rx = c }
            if c.uuid == Self.txUUID { tx = c }
        }
        guard let rx, tx != nil else {
            note("Karakteristik 005E/005F tidak lengkap.")
            return
        }
        peripheral.setNotifyValue(true, for: rx)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            note("Gagal membuka kanal notify: \(error.localizedDescription). Tutup Mi Fitness lalu coba lagi.")
            return
        }
        note("→ SessionConfig")
        status = "Membuka sesi…"
        send(MiFrame.encode(kind: MiFrame.kindSessionConfig, seq: 0, payload: MiFrame.startSessionPayload))
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let value = characteristic.value else { return }
        receive(value)
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        pump()
    }
}
