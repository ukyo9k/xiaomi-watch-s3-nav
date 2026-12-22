import SwiftUI

struct ContentView: View {
    @EnvironmentObject var probe: ProbeManager

    var body: some View {
        NavigationView {
            List {
                Section {
                    Text(probe.bluetoothState)
                        .font(.subheadline)
                    Text(probe.verdict)
                        .font(.headline)
                } header: {
                    Text("Putusan Tahap 0")
                }

                Section {
                    Button("1. Cek jam terhubung (FE95)") { probe.checkConnected() }
                    Button(probe.scanning ? "2. Scan berjalan…" : "2. Scan BLE 15 detik") { probe.scan() }
                        .disabled(probe.scanning)
                    if probe.connectedName != nil {
                        Button("Putuskan sambungan", role: .destructive) { probe.disconnect() }
                    }
                } footer: {
                    Text("Pastikan Watch S3 terhubung di Bluetooth iPhone. Kalau tombol 1 gagal menyambung, tutup Mi Fitness sebentar lalu ulangi — satu sesi saja yang bisa memegang kanal jam.")
                }

                if !probe.found.isEmpty {
                    Section("Perangkat terlihat — ketuk jam kamu") {
                        ForEach(probe.found) { item in
                            Button {
                                probe.connect(to: item)
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.name)
                                        .foregroundColor(.primary)
                                    Text(detail(item))
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                            }
                        }
                    }
                }

                if !probe.services.isEmpty {
                    Section("Layanan di jam") {
                        ForEach(probe.services.keys.sorted(), id: \.self) { service in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(service).font(.subheadline).bold()
                                ForEach(probe.services[service] ?? [], id: \.self) { line in
                                    Text(line).font(.caption.monospaced())
                                }
                            }
                        }
                    }
                }

                Section {
                    ShareLink(item: probe.exportLog) {
                        Label("Bagikan log ke Kijang", systemImage: "square.and.arrow.up")
                    }
                    ForEach(Array(probe.log.enumerated()), id: \.offset) { _, line in
                        Text(line).font(.caption.monospaced())
                    }
                } header: {
                    Text("Log")
                } footer: {
                    Text("Aplikasi ini hanya membaca daftar layanan Bluetooth. Tidak membaca auth key, tidak mengirim perintah, tidak mengubah apa pun di jam, dan tidak mengirim data ke internet.")
                }
            }
            .navigationTitle("S3 Probe")
        }
    }

    private func detail(_ item: ProbeManager.Found) -> String {
        var parts: [String] = []
        if item.connectedViaSystem { parts.append("terhubung via iOS") }
        if let rssi = item.rssi { parts.append("RSSI \(rssi)") }
        if !item.advertised.isEmpty { parts.append(item.advertised.joined(separator: ", ")) }
        return parts.isEmpty ? "—" : parts.joined(separator: " · ")
    }
}
