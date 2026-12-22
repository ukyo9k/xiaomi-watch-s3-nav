import Foundation
import UIKit

/// Tahap 2 pivot (0.4.0): kanal aplikasi jam (type 20) diam di S3 bahkan
/// dengan varian auth Android, jadi peta full-screen dibawa watchface
/// kustom (kanal type 4 yang terbukti dibalas jam). File watchface biner
/// Xiaomi modern (magic 5A A5 34 12) dibangun langsung di iPhone:
/// header utama 0xA8 + header face 0x58 + tabel definisi 16 byte +
/// properti elemen dasar + blok gambar preview + blok gambar peta
/// 466x466 (palet 256 warna BGRA + indeks, RLE v2). Format mengikuti
/// dokumentasi terbuka band10-toolkit (MIT) dan pola Gadgetbridge;
/// install lewat perintah 4/4 lalu data-upload type 16.
/// Memperbarui peta = memasang ulang watchface ID yang sama dengan
/// gambar baru; tombol update mengukur waktu totalnya.
enum Watchface {
    static let faceID = "362999001"
    static let faceName = "S3 Navi"
    static let size = 466

    /// Gambar peta contoh full-screen. `step` menggeser posisi biru
    /// sepanjang rute untuk simulasi update berkala.
    static func mapImage(step: Int) -> UIImage {
        let s = CGFloat(size)
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: s, height: s))
        return renderer.image { ctx in
            let c = ctx.cgContext
            UIColor(red: 0.06, green: 0.08, blue: 0.11, alpha: 1).setFill()
            c.fill(CGRect(x: 0, y: 0, width: s, height: s))
            // Jalan latar
            UIColor(red: 0.20, green: 0.24, blue: 0.28, alpha: 1).setStroke()
            c.setLineWidth(10)
            for i in stride(from: 39, through: 466, by: 78) {
                c.move(to: CGPoint(x: CGFloat(i), y: 0)); c.addLine(to: CGPoint(x: CGFloat(i), y: s))
                c.move(to: CGPoint(x: 0, y: CGFloat(i))); c.addLine(to: CGPoint(x: s, y: CGFloat(i)))
            }
            c.strokePath()
            // Rute: casing putih + garis hijau
            let route = [CGPoint(x: 233, y: 440), CGPoint(x: 233, y: 300),
                         CGPoint(x: 233, y: 210), CGPoint(x: 130, y: 210), CGPoint(x: 70, y: 210)]
            for (color, width) in [(UIColor.white, CGFloat(22)),
                                   (UIColor(red: 0.18, green: 0.80, blue: 0.44, alpha: 1), CGFloat(14))] {
                color.setStroke(); c.setLineWidth(width)
                c.setLineCap(.round); c.setLineJoin(.round)
                c.move(to: route[0])
                for p in route.dropFirst() { c.addLine(to: p) }
                c.strokePath()
            }
            // Tujuan merah
            UIColor(red: 0.91, green: 0.30, blue: 0.24, alpha: 1).setFill()
            c.fillEllipse(in: CGRect(x: 58, y: 198, width: 24, height: 24))
            UIColor.white.setStroke(); c.setLineWidth(3)
            c.strokeEllipse(in: CGRect(x: 58, y: 198, width: 24, height: 24))
            // Posisi biru bergerak naik sepanjang rute tiap step
            let posY = max(215, 400 - CGFloat(step % 10) * 20)
            UIColor(red: 0.20, green: 0.60, blue: 0.86, alpha: 1).setFill()
            c.fillEllipse(in: CGRect(x: 218, y: posY - 15, width: 30, height: 30))
            UIColor.white.setStroke(); c.setLineWidth(4)
            c.strokeEllipse(in: CGRect(x: 218, y: posY - 15, width: 30, height: 30))
            // Banner belokan
            UIColor(red: 0.04, green: 0.05, blue: 0.06, alpha: 1).setFill()
            c.fill(CGRect(x: 0, y: 0, width: s, height: 96))
            let dist = max(20, 200 - (step % 10) * 20)
            drawText("← \(dist) m", at: CGPoint(x: 90, y: 14), size: 40, color: .white)
            drawText("Jl. Malioboro", at: CGPoint(x: 90, y: 58), size: 26,
                     color: UIColor(red: 0.71, green: 0.75, blue: 0.78, alpha: 1))
            drawText("S3 Navi \(step)", at: CGPoint(x: 180, y: 420), size: 22,
                     color: UIColor(red: 0.71, green: 0.75, blue: 0.78, alpha: 1))
        }
    }

    private static func drawText(_ text: String, at point: CGPoint, size: CGFloat, color: UIColor) {
        (text as NSString).draw(at: point, withAttributes: [
            .font: UIFont.boldSystemFont(ofSize: size),
            .foregroundColor: color,
        ])
    }

    /// Bangun biner watchface dari gambar peta. Preview memakai gambar
    /// yang sama diperkecil separuh.
    static func build(step: Int) -> Data {
        let image = mapImage(step: step)
        let block = imageBlock(image)
        let preview = imageBlock(resize(image, to: 233))

        let mainSize = 0xA8, faceSize = 0x58, defSize = 16
        let defStart = mainSize + faceSize
        let propStart = defStart + 2 * defSize
        let previewOffset = propStart + 16
        let resourceOffset = previewOffset + preview.count

        var main = Data(count: mainSize)
        main.replaceSubrange(0..<4, with: [0x5A, 0xA5, 0x34, 0x12])
        putU32(&main, 0x10, 0x800)              // device flags (keluarga modern)
        putU16(&main, 0x1C, 1)                  // face count
        putU16(&main, 0x1E, 1)                  // style count
        putU32(&main, 0x20, UInt32(previewOffset))
        putString(&main, 0x28, faceID)
        putString(&main, 0x68, faceName)

        var face = Data(count: faceSize)
        putU32(&face, 4, UInt32(previewOffset))
        func section(_ offset: Int, _ count: Int, _ table: Int) {
            putU32(&face, offset, UInt32(count)); putU32(&face, offset + 4, UInt32(table))
        }
        section(0x08, 1, defStart)              // elemen dasar
        section(0x10, 0, defStart + defSize)
        section(0x18, 1, defStart + defSize)    // gambar tunggal
        section(0x20, 0, defStart + 2 * defSize)
        section(0x28, 0, defStart + 2 * defSize)
        section(0x30, 0, defStart + 2 * defSize)
        section(0x38, 0, defStart + 2 * defSize)
        section(0x40, 0, defStart + 2 * defSize)
        section(0x48, 0, defStart + 2 * defSize)
        section(0x50, 0, defStart + 2 * defSize)

        var defs = Data()
        defs.append(definition(index: 0, type: 0, target: propStart, length: 16))
        defs.append(definition(index: 0, type: 2, target: resourceOffset, length: block.count))

        var prop = Data(count: 16)
        prop[3] = 2                             // rujuk definisi gambar tunggal 0, x=y=0

        return main + face + defs + prop + preview + block
    }

    private static func definition(index: Int, type: UInt8, target: Int, length: Int) -> Data {
        var entry = Data(count: 16)
        putU16(&entry, 0, UInt16(index))
        entry[3] = type
        putU32(&entry, 8, UInt32(target))
        putU32(&entry, 12, UInt32(length))
        return entry
    }

    /// Blok gambar: header 12 byte (sign 0x10 palet, flag 4 = RLE v2,
    /// lebar, tinggi, panjang payload) + payload terkompresi
    /// (magic E0 21 A5 5A + (rawLen<<4|1) + RLE v2 atas palet+indeks).
    /// Warna dikuantisasi ke kubus 3-3-2 (maks 256) supaya antialias
    /// teks tidak meledakkan palet.
    static func imageBlock(_ image: UIImage) -> Data {
        guard let cg = image.cgImage else { return Data() }
        let w = cg.width, h = cg.height
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let space = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: &rgba, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: w * 4, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return Data()
        }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))

        var palette: [UInt32: UInt8] = [:]
        var indices = Data(count: w * h)
        for i in 0..<(w * h) {
            let r = rgba[i * 4] & 0xE0, g = rgba[i * 4 + 1] & 0xE0, b = rgba[i * 4 + 2] & 0xC0
            let key = UInt32(r) << 16 | UInt32(g) << 8 | UInt32(b)
            if let existing = palette[key] {
                indices[i] = existing
            } else {
                let index = UInt8(palette.count)
                palette[key] = index
                indices[i] = index
            }
        }
        var raw = Data(count: 1024)
        for (key, index) in palette {
            let o = Int(index) * 4
            raw[o] = UInt8(key & 0xFF)          // B
            raw[o + 1] = UInt8((key >> 8) & 0xFF)   // G
            raw[o + 2] = UInt8((key >> 16) & 0xFF)  // R
            raw[o + 3] = 0xFF                   // A
        }
        raw.append(indices)

        var payload = Data([0xE0, 0x21, 0xA5, 0x5A])
        appendU32(&payload, UInt32(raw.count << 4 | 1))
        payload.append(rleV2(raw))

        var block = Data(count: 12)
        block[0] = 0x10
        block[1] = 4
        putU16(&block, 4, UInt16(w))
        putU16(&block, 6, UInt16(h))
        putU32(&block, 8, UInt32(payload.count))
        block.append(payload)
        return block
    }

    /// RLE v2 keluarga modern: paket ulang (count<0x80, byte) untuk run
    /// >=3, paket literal (0x80|count, byte...) selainnya.
    static func rleV2(_ data: Data) -> Data {
        let bytes = [UInt8](data)
        var out = Data()
        var i = 0
        while i < bytes.count {
            var rep = 1
            while rep < 0x7F, i + rep < bytes.count, bytes[i + rep] == bytes[i] { rep += 1 }
            if rep >= 3 {
                out.append(UInt8(rep)); out.append(bytes[i]); i += rep; continue
            }
            let start = i
            i += rep
            while i < bytes.count, i - start < 0x7F {
                var next = 1
                while next < 3, i + next < bytes.count, bytes[i + next] == bytes[i] { next += 1 }
                if next >= 3 { break }
                i += min(next, 0x7F - (i - start))
            }
            out.append(UInt8(0x80 | (i - start)))
            out.append(contentsOf: bytes[start..<i])
        }
        return out
    }

    private static func resize(_ image: UIImage, to side: Int) -> UIImage {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: side, height: side))
        return renderer.image { _ in
            image.draw(in: CGRect(x: 0, y: 0, width: side, height: side))
        }
    }

    private static func putU16(_ data: inout Data, _ offset: Int, _ value: UInt16) {
        data[offset] = UInt8(value & 0xFF); data[offset + 1] = UInt8(value >> 8)
    }

    private static func putU32(_ data: inout Data, _ offset: Int, _ value: UInt32) {
        for i in 0..<4 { data[offset + i] = UInt8((value >> (8 * i)) & 0xFF) }
    }

    private static func appendU32(_ data: inout Data, _ value: UInt32) {
        for i in 0..<4 { data.append(UInt8((value >> (8 * i)) & 0xFF)) }
    }

    private static func putString(_ data: inout Data, _ offset: Int, _ value: String) {
        let bytes = [UInt8](value.utf8)
        data.replaceSubrange(offset..<(offset + bytes.count), with: bytes)
    }
}
