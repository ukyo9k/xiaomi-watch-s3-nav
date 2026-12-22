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
                    Text("Tahap 2 — Watchface Peta Full-Screen 0.4.0")
                }

                Section {
                    Button("1. Pilih folder Mi Fitness (baca auth key)") { pickingFolder = true }
                    Button("2. Sambung + Auth ke Watch S3") { link.connectAndAuth() }
                        .disabled(!link.keyReady)
                    Button("3. Kirim notifikasi belokan contoh") { link.sendTurnNotification() }
                        .disabled(!link.authed)
                    Button("4. Pasang aplikasi jam S3 Navi (peta full-screen)") { link.installWatchApp() }
                        .disabled(!link.authed)
                    Button("5. Buka peta full-screen + data belokan contoh") { link.sendMapToWatch() }
                        .disabled(!link.authed)
                    Button("6. Cek daftar aplikasi jam (diagnostik)") { link.listWatchApps() }
                        .disabled(!link.authed)
                    Button("7. Diagnostik kanal rpk lengkap (kontrol + varian 20/0)") { link.runRpkDiagnostics() }
                        .disabled(!link.authed)
                    Button("8. Pasang watchface peta S3 Navi (full-screen)") { link.installWatchface() }
                        .disabled(!link.authed)
                    Button("9. Perbarui gambar peta watchface (ukur waktu)") { link.updateWatchface() }
                        .disabled(!link.authed)
                    Picker("Varian auth (ganti lalu sambung ulang tombol 2)", selection: $link.companionVariant) {
                        ForEach(MiAuth.CompanionVariant.allCases, id: \.self) { v in
                            Text(v.rawValue).tag(v)
                        }
                    }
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
            .navigationTitle("S3 Navi Tahap 2")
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
