# S3 Probe — Tahap 0 navigasi Xiaomi Watch S3 + iPhone

Aplikasi iPhone kecil untuk menjawab satu pertanyaan penentu:
**apakah Watch S3 membuka kanal BLE `FE95` (`005E`/`005F`) saat terhubung ke iPhone?**

- Ada `005E` + `005F` → jalur iPhone langsung terbuka, lanjut Tahap 1 (auth + notifikasi belokan, lalu aplikasi jam).
- Tidak ada FE95 → jam murni Bluetooth Classic, jalur iOS langsung gugur; pindah ke cadangan (aplikasi jam mandiri offline / HP Android pendamping).

Aplikasi ini hanya membaca daftar layanan Bluetooth. Tidak membaca auth key,
tidak mengirim perintah ke jam, tidak mengubah apa pun, tidak ada internet.

## Yang perlu Rizky kabarkan (30 detik)

1. **Versi firmware S3**: di jam, Pengaturan > Tentang (About), atau di Mi Fitness > perangkat > Tentang perangkat.
2. **Versi iOS**: iPhone, Pengaturan > Umum > Mengenai > Versi iOS.
3. **Punya akun GitHub?** Kalau belum, buat gratis di github.com — dipakai untuk build aplikasi ini di cloud (pengganti Mac).

Dua versi itu tidak menghalangi build (aplikasi ditargetkan iOS 16 ke atas),
tapi berguna untuk mencatat hasil probe terhadap firmware yang persis.

## Build tanpa Mac (GitHub Actions)

1. Buat repo GitHub baru, publik, misalnya `s3-probe`. Repo publik = menit build macOS gratis.
   Kode ini tidak mengandung rahasia apa pun.
2. Unggah isi folder `probe-s3/` ini ke repo itu (termasuk folder `.github/`).
   Cara paling gampang dari Windows: pasang GitHub Desktop, clone repo kosongnya,
   salin isi folder ini ke dalamnya, commit, push.
3. Di GitHub, tab **Actions** → workflow "Build S3Probe IPA (unsigned)" jalan otomatis.
4. Setelah hijau (±5 menit), buka run-nya, unduh artifact **S3Probe-unsigned-ipa**,
   ekstrak, dapat `S3Probe-unsigned.ipa`.

## Pasang ke iPhone dari Windows (AltStore)

1. Di Windows, pasang **iTunes** dan **iCloud** dari situs Apple (bukan Microsoft Store),
   lalu **AltServer** dari altstore.io.
2. Colok iPhone via kabel, buka iTunes, aktifkan **Sync with this iPhone over Wi-Fi**.
3. Dari ikon AltServer di system tray: Install AltStore > pilih iPhone, masuk Apple ID sendiri.
4. Di iPhone: Pengaturan > Umum > VPN & Pengelolaan Perangkat > percaya sertifikat developer-nya.
   Nyalakan juga Developer Mode bila diminta (Pengaturan > Privasi & Keamanan).
5. Buka AltStore di iPhone, tab My Apps, tombol +, pilih `S3Probe-unsigned.ipa`.
6. Apple ID gratis: aplikasi kedaluwarsa 7 hari; AltStore me-refresh otomatis
   selama PC menyala dan satu Wi-Fi dengan iPhone. Maksimal 3 aplikasi sideload.

Alternatif lebih sederhana untuk sekali pasang: **Sideloadly** (sideloadly.io) —
colok USB, seret IPA, masuk Apple ID. Refresh mingguan manual.

## Jalankan probe

1. Pastikan Watch S3 terhubung: Pengaturan iPhone > Bluetooth, dan Mi Fitness menunjukkan tersambung.
2. Buka **S3 Probe**, izinkan Bluetooth.
3. Tekan **"1. Cek jam terhubung (FE95)"**.
   - Kalau jam ketemu, aplikasi menyambung dan membaca semua layanan; putusan muncul di atas.
   - Kalau gagal menyambung: tutup Mi Fitness sebentar (satu sesi saja yang bisa memegang kanal jam), ulangi tombol 1.
4. Kalau tombol 1 kosong, tekan **"2. Scan BLE 15 detik"**, lalu ketuk nama jam di daftar.
   Jam yang sedang terhubung memang biasanya tidak muncul di scan — itu normal,
   tombol 1 adalah jalur utamanya.
5. Kirim ke Kijang: screenshot putusannya, atau tombol **Bagikan log**.
   Log menyamarkan akhiran nama jam; tidak ada auth key di dalamnya.

Jangan unpair jam dari Mi Fitness dan jangan factory reset — itu mengganti auth key
yang dibutuhkan Tahap 1 nanti.

## Sesudah putusan

- **GO (005E/005F)**: Tahap 1 — aplikasi membaca auth key dari folder Mi Fitness
  di iPhone (tetap di HP, masuk Keychain, tidak pernah dikirim ke chat),
  handshake sebagai perangkat iOS, lalu kirim notifikasi belokan pertama.
- **V1 (0051/0052)**: protokol generasi lama, masih bisa dari iPhone, rencana disesuaikan.
- **NO-GO**: cadangan aplikasi jam Vela JS mandiri (peta offline + rute ditanam + GPS jam)
  atau HP Android pendamping untuk sistem mirip G Navigation penuh.
