import CoreBluetooth
import Foundation

/// Tahap 0: hanya membaca struktur layanan BLE jam.
/// Tidak membaca auth key, tidak mengirim perintah, tidak mengubah apa pun di jam.
final class ProbeManager: NSObject, ObservableObject {
    struct Found: Identifiable {
        let id: UUID
        var name: String
        var rssi: Int?
        var advertised: [String]
        var connectedViaSystem: Bool
    }

    @Published var bluetoothState = "memulai…"
    @Published var found: [Found] = []
    @Published var scanning = false
    @Published var connectedName: String?
    @Published var services: [String: [String]] = [:]   // service UUID -> characteristic lines
    @Published var log: [String] = []
    @Published var verdict = "Belum dicek. Tekan tombol 1 dulu."

    private var central: CBCentralManager!
    private var peripherals: [UUID: CBPeripheral] = [:]
    private var active: CBPeripheral?
    private var pendingServices = 0

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    // MARK: - Aksi pengguna

    /// Jam yang sudah terhubung ke iPhone tidak mengiklankan diri,
    /// jadi jalur utama adalah meminta iOS daftar perangkat terhubung
    /// yang membuka layanan FE95.
    func checkConnected() {
        guard central.state == .poweredOn else {
            addLog("Bluetooth belum siap: \(bluetoothState)")
            return
        }
        let fe95 = CBUUID(string: "FE95")
        let connected = central.retrieveConnectedPeripherals(withServices: [fe95])
        addLog("retrieveConnectedPeripherals(FE95): \(connected.count) perangkat")
        if connected.isEmpty {
            verdict = "FE95 tidak terlihat dari perangkat terhubung. Pastikan jam terhubung di Pengaturan > Bluetooth dan Mi Fitness, lalu coba lagi. Kalau tetap kosong, tekan tombol 2 (scan)."
        }
        for p in connected {
            register(p, rssi: nil, advertised: ["FE95"], viaSystem: true)
            addLog("terhubung: \(masked(p.name)) — menyambung untuk membaca layanan…")
            connect(p)
        }
    }

    func scan() {
        guard central.state == .poweredOn else {
            addLog("Bluetooth belum siap: \(bluetoothState)")
            return
        }
        scanning = true
        addLog("scan BLE 15 detik (semua perangkat)…")
        central.scanForPeripherals(withServices: nil, options: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            guard let self else { return }
            self.central.stopScan()
            self.scanning = false
            self.addLog("scan selesai: \(self.found.count) perangkat terlihat")
            if self.services.isEmpty {
                self.verdict = "Scan selesai. Ketuk nama jam kamu di daftar untuk membaca layanannya. Kalau jam tidak muncul di scan, itu normal untuk jam yang sedang terhubung — tombol 1 adalah jalur utamanya."
            }
        }
    }

    func connect(to item: Found) {
        guard let p = peripherals[item.id] else { return }
        connect(p)
    }

    private func connect(_ p: CBPeripheral) {
        active = p
        p.delegate = self
        services = [:]
        connectedName = p.name ?? "(tanpa nama)"
        central.connect(p, options: nil)
    }

    func disconnect() {
        if let active { central.cancelPeripheralConnection(active) }
        active = nil
        connectedName = nil
    }

    var exportLog: String {
        (["S3 Probe — log Tahap 0", "Putusan: \(verdict)", ""] + log).joined(separator: "\n")
    }

    // MARK: - Bantuan

    private func register(_ p: CBPeripheral, rssi: Int?, advertised: [String], viaSystem: Bool) {
        peripherals[p.identifier] = p
        let name = p.name ?? "(tanpa nama)"
        if let i = found.firstIndex(where: { $0.id == p.identifier }) {
            found[i].name = name
            if let rssi { found[i].rssi = rssi }
            if viaSystem { found[i].connectedViaSystem = true }
        } else {
            found.append(Found(id: p.identifier, name: name, rssi: rssi,
                               advertised: advertised, connectedViaSystem: viaSystem))
        }
        found.sort { ($0.connectedViaSystem ? 0 : 1, $0.name) < ($1.connectedViaSystem ? 0 : 1, $1.name) }
    }

    private func addLog(_ line: String) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        log.append("[\(f.string(from: Date()))] \(line)")
    }

    /// Nama jam biasanya berakhiran 4 digit heksadesimal dari alamat Bluetooth-nya;
    /// samarkan di log yang dibagikan.
    private func masked(_ name: String?) -> String {
        guard let name, !name.isEmpty else { return "(tanpa nama)" }
        let tail = name.suffix(4)
        if tail.count == 4, tail.allSatisfy({ $0.isHexDigit }) {
            return String(name.dropLast(4)) + "XXXX"
        }
        return name
    }

    private func describe(_ props: CBCharacteristicProperties) -> String {
        var parts: [String] = []
        if props.contains(.read) { parts.append("read") }
        if props.contains(.write) { parts.append("write") }
        if props.contains(.writeWithoutResponse) { parts.append("writeNoResp") }
        if props.contains(.notify) { parts.append("notify") }
        if props.contains(.indicate) { parts.append("indicate") }
        return parts.isEmpty ? "-" : parts.joined(separator: "+")
    }

    /// "0000005E-0000-1000-8000-00805F9B34FB" -> "005E"; UUID pendek tetap apa adanya.
    private func shortUUID(_ uuid: String) -> String {
        let u = uuid.uppercased()
        if u.hasPrefix("0000"), u.contains("-0000-1000-8000-00805F9B34FB") {
            return String(u.dropFirst(4).prefix(4))
        }
        return u
    }

    private func updateVerdict() {
        let chars = Set(services.values.flatMap { $0 }.map { shortUUID(String($0.split(separator: " ").first ?? "")) })
        let hasFE95 = services.keys.contains { shortUUID($0) == "FE95" }
        if hasFE95 && chars.contains("005E") && chars.contains("005F") {
            verdict = "GO — BLE V2 ketemu: layanan FE95 dengan 005E + 005F. Jalur iPhone langsung terbuka; lanjut Tahap 1 (auth + notifikasi belokan)."
        } else if hasFE95 && (chars.contains("0051") || chars.contains("0052")) {
            verdict = "BLE V1 ketemu: FE95 dengan 0051/0052. Masih bisa jalan dari iPhone, tapi protokolnya generasi lama — kabari Kijang, rencananya disesuaikan."
        } else if hasFE95 {
            verdict = "FE95 ada tapi karakteristiknya tidak dikenal. Kirim log ini ke Kijang."
        } else if !services.isEmpty {
            verdict = "NO-GO untuk jalur ini: jam tersambung tapi tidak membuka FE95. Kemungkinan murni Bluetooth Classic. Cadangannya: aplikasi jam mandiri offline, atau HP Android pendamping."
        }
        addLog("putusan: \(verdict)")
    }
}

extension ProbeManager: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn: bluetoothState = "Bluetooth nyala, siap"
        case .poweredOff: bluetoothState = "Bluetooth mati — nyalakan dulu"
        case .unauthorized: bluetoothState = "Izin Bluetooth ditolak — izinkan di Pengaturan > S3 Probe"
        case .unsupported: bluetoothState = "Perangkat ini tidak mendukung BLE"
        default: bluetoothState = "Bluetooth: \(central.state.rawValue)"
        }
        addLog(bluetoothState)
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let advertised = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? [])
            .map { $0.uuidString }
        register(peripheral, rssi: RSSI.intValue, advertised: advertised, viaSystem: false)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        addLog("tersambung ke \(masked(peripheral.name)), membaca semua layanan…")
        peripheral.discoverServices(nil)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        addLog("gagal menyambung: \(error?.localizedDescription ?? "?")")
        verdict = "Gagal menyambung ke jam. Tutup Mi Fitness sebentar (satu sesi saja yang bisa memegang kanal), lalu coba tombol 1 lagi."
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        addLog("terputus dari \(masked(peripheral.name))")
        if active?.identifier == peripheral.identifier { connectedName = nil }
    }
}

extension ProbeManager: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error {
            addLog("gagal membaca layanan: \(error.localizedDescription)")
            return
        }
        let list = peripheral.services ?? []
        addLog("layanan: \(list.map { $0.uuid.uuidString }.joined(separator: ", "))")
        pendingServices = list.count
        if list.isEmpty { updateVerdict() }
        for s in list { peripheral.discoverCharacteristics(nil, for: s) }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        let chars = service.characteristics ?? []
        let lines = chars.map { "\($0.uuid.uuidString) [\(describe($0.properties))]" }
        services[service.uuid.uuidString] = lines
        addLog("\(service.uuid.uuidString): \(lines.joined(separator: ", "))")
        pendingServices -= 1
        if pendingServices <= 0 { updateVerdict() }
    }
}
