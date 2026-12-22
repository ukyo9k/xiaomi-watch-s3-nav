import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @EnvironmentObject var link: WatchLink
    @State private var pickingFolder = false

    var body: some View {
        NavigationView {
            List {
                Section {
                    Text(link.status).font(.headline)
                    if let battery = link.battery {
                        Text("Baterai jam: \(battery)%").font(.subheadline)
                    }
                    Text(link.keyReady ? "Auth key: tersimpan di Keychain" : "Auth key: belum ada")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                } header: {
                    Text("Tahap 1 — Auth + Notifikasi Belokan")
                }

                Section {
                    Button("1. Pilih folder Mi Fitness (baca auth key)") { pickingFolder = true }
                    Button("2. Sambung + Auth ke Watch S3") { link.connectAndAuth() }
                        .disabled(!link.keyReady)
                    Button("3. Kirim notifikasi belokan contoh") { link.sendTurnNotification() }
                        .disabled(!link.authed)
                    Button("Cek baterai jam") { link.requestBattery() }
                        .disabled(!link.authed)
                    if link.authed {
                        Button("Putuskan sambungan", role: .destructive) { link.disconnect() }
                    }
                    if link.keyReady {
                        Button("Hapus auth key dari Keychain", role: .destructive) { link.forgetKeys() }
                    }
                } footer: {
                    Text("Auth key dibaca di iPhone ini dari folder Mi Fitness (Files > Di iPhone Saya > Mi Fitness), disimpan di Keychain, tidak pernah dikirim ke mana pun dan tidak ditampilkan. Jangan unpair/factory reset jam. Kalau sambung macet, tutup Mi Fitness sebentar — satu sesi saja yang bisa memegang kanal jam.")
                }

                Section {
                    ShareLink(item: link.logText) {
                        Label("Bagikan log ke Kijang", systemImage: "square.and.arrow.up")
                    }
                    ForEach(Array(link.log.enumerated()), id: \.offset) { _, line in
                        Text(line).font(.caption.monospaced())
                    }
                } header: {
                    Text("Log")
                }
            }
            .navigationTitle("S3 Navi Tahap 1")
            .fileImporter(isPresented: $pickingFolder, allowedContentTypes: [.folder]) { result in
                switch result {
                case .success(let url):
                    link.importKeys(from: url)
                case .failure(let error):
                    link.note("Pemilih folder gagal: \(error.localizedDescription)")
                }
            }
        }
    }
}
