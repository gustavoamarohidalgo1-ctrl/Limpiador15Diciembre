import Darwin
import Foundation
import XCTest
@testable import LimpiadorMac

final class Caches200Tests: XCTestCase {
    private let fm = FileManager.default

    private func conCarpeta(_ prueba: (URL) throws -> Void) throws {
        let raiz = URL(fileURLWithPath: Rutas.tmp).appendingPathComponent("lm-cache-" + UUID().uuidString)
        try fm.createDirectory(at: raiz, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: raiz) }
        try prueba(raiz)
    }

    func testAntigravityNecesitaFirmaVersionDosZIPIdenticosYMismosMetadatos() throws {
        try conCarpeta { raiz in
            let app = raiz.appendingPathComponent("Antigravity.app")
            let plist = app.appendingPathComponent("Contents/Info.plist")
            let carpeta = raiz.appendingPathComponent(CachesMaximo200.idAntigravity)
            let pendiente = carpeta.appendingPathComponent("pending")
            let info = pendiente.appendingPathComponent("update-info.json")
            let zip = carpeta.appendingPathComponent("update.zip")
            let copia = pendiente.appendingPathComponent("Antigravity.zip")
            try fm.createDirectory(at: pendiente, withIntermediateDirectories: true)
            try fm.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
            func escribir(_ version: String) throws {
                let dict = ["CFBundleIdentifier": CachesMaximo200.idAntigravity,
                            "CFBundleShortVersionString": version, "CFBundleVersion": version]
                try PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0).write(to: plist)
            }
            try escribir("2.40.0")
            let proceso = Process()
            proceso.currentDirectoryURL = raiz
            proceso.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
            proceso.arguments = ["-q", zip.path, "Antigravity.app/Contents/Info.plist"]
            try proceso.run()
            proceso.waitUntilExit()
            XCTAssertEqual(proceso.terminationStatus, 0)
            try fm.copyItem(at: zip, to: copia)
            try Data(#"{"fileName":"Antigravity.zip"}"#.utf8).write(to: info)
            func candidato(_ firma: Bool = true, _ p: Procesos = Procesos()) -> Elemento? {
                CachesMaximo200.verificarInstaladores(carpeta, app: app, procesos: p, firmaValida: { _ in firma })
            }
            XCTAssertTrue(CachesMaximo200.reservarInstaladores(carpeta))
            let el = try XCTUnwrap(candidato())
            XCTAssertEqual(el.nivel, .maximo)
            XCTAssertEqual(el.rutas.map(\.path), [zip.path, copia.path, info.path])
            XCTAssertNil(candidato(false))
            var p = Procesos()
            p.fiable = false
            XCTAssertNil(candidato(true, p))
            try escribir("2.39.0")
            XCTAssertNil(candidato())
            try escribir("2.40.0")
            try Data("otra descarga".utf8).write(to: copia)
            XCTAssertNil(candidato())
            try fm.removeItem(at: copia)
            try fm.createSymbolicLink(at: copia, withDestinationURL: zip)
            XCTAssertNil(candidato())
        }
    }

    func testBraveSeparaLosPaquetesYProtegeLosSitios() throws {
        let base = Rutas.padre(CachesMaximo200.crx.path) + "/"
        for clave in ["Default/GPUCache", "Profile 13/DawnGraphiteCache", "GraphiteDawnCache"] {
            XCTAssertTrue(CachesMaximo200.admiteInterna(base + clave))
        }
        for clave in ["component_crx_cache", "Default/Service Worker/CacheStorage", "Default/Service Worker/ScriptCache",
                      "Default/IndexedDB/Cache", "Default/History", "Default/Local Storage"] {
            XCTAssertFalse(CachesMaximo200.admiteInterna(base + clave))
        }
        try conCarpeta { raiz in
            let carpeta = raiz.appendingPathComponent("component_crx_cache")
            try fm.createDirectory(at: carpeta, withIntermediateDirectories: true)
            let paquete = carpeta.appendingPathComponent("pendiente")
            try Data(#"{"hashes":{}}"#.utf8).write(to: carpeta.appendingPathComponent("metadata.json"))
            try Data("Cr24".utf8).write(to: paquete)
            XCTAssertFalse(CachesMaximo200.crxVerificados(carpeta))
            let archivo = carpeta.appendingPathComponent(try XCTUnwrap(Huella.sha256(paquete)))
            try fm.moveItem(at: paquete, to: archivo)
            XCTAssertTrue(CachesMaximo200.crxVerificados(carpeta))
            try Data("otro".utf8).write(to: archivo)
            XCTAssertFalse(CachesMaximo200.crxVerificados(carpeta))
        }
    }

    func testAlCerrarBraveNoSeAmpliaLaSeleccionAUnaCacheVecina() throws {
        try conCarpeta { base in
            let raiz = base.appendingPathComponent("BraveSoftware/Brave-Browser/Default")
            let cache = raiz.appendingPathComponent("Cache/Cache_Data")
            let codigo = raiz.appendingPathComponent("Code Cache/js")
            let datos = Data([0x30, 0x5c, 0x72, 0xa7, 0x1b, 0x6d, 0xfb, 0xfc, 5, 0, 0, 0, 12, 0, 0, 0])
                + Data(repeating: 17, count: 8192)
            let nombre = "0123456789abcdef_0"
            for d in [cache, codigo] {
                try fm.createDirectory(at: d, withIntermediateDirectories: true)
                try datos.write(to: d.appendingPathComponent(nombre))
            }
            let id = "com.brave.Browser"
            let el = Elemento(nombre: "Cache", detalle: "", consecuencia: "", rutas: [cache.deletingLastPathComponent()],
                 tamano: 1_000_000, categoria: .cachesApps, riesgo: .seguro, marcable: true,
                 enUso: .app(nombre: "Brave Browser", claves: [id]))
            let previa = try XCTUnwrap(CacheTrasCierre.preparar([el], bundleID: id, base: base))
            var amplio = el
            amplio.rutas.append(codigo.deletingLastPathComponent())
            XCTAssertNil(previa.ajustar(amplio, procesos: Procesos()))
            let ambas = try XCTUnwrap(CacheTrasCierre.preparar([amplio], bundleID: id, base: base))
            XCTAssertEqual(ambas.ajustar(amplio, procesos: Procesos())?.rutas, amplio.rutas)
            try datos.write(to: cache.appendingPathComponent("index"))
            let final = try XCTUnwrap(previa.ajustar(el, procesos: Procesos(), ahora: Date(timeIntervalSinceNow: 3600)))
            XCTAssertEqual(final.rutas.map(\.path), [cache.appendingPathComponent(nombre).path])
        }
    }

    func testMetalYTSXNoRetiranElPadreNiTemporalesDesconocidos() throws {
        try conCarpeta { raiz in
            let metal = raiz.appendingPathComponent("com.brave.Browser.helper/com.apple.metal")
            try fm.createDirectory(at: metal, withIntermediateDirectories: true)
            let el = try XCTUnwrap(CachesMaximo200.metalBrave(metal.deletingLastPathComponent()))
            XCTAssertEqual(el.rutas.map(\.path), [metal.path])
            let cache = raiz.appendingPathComponent("tsx-\(getuid())")
            try fm.createDirectory(at: cache, withIntermediateDirectories: true)
            let archivo = cache.appendingPathComponent("17970-" + String(repeating: "a", count: 40))
            try Data("generado".utf8).write(to: archivo)
            XCTAssertNotNil(CachesMaximo200.tsxVerificado(cache, procesos: Procesos()))
            var p = Procesos()
            p.lineas = ["/opt/homebrew/bin/node /proyecto/node_modules/tsx/dist/cli.mjs"]
            XCTAssertNil(CachesMaximo200.tsxVerificado(cache, procesos: p))
            try Data("salida".utf8).write(to: cache.appendingPathComponent("informe.pdf"))
            XCTAssertNil(CachesMaximo200.tsxVerificado(cache, procesos: Procesos()))
        }
    }

    func testNoSumaLaCompresionDeElectronConElBorradoDeLaMismaVersion() {
        let ruta = "/prueba/OpenBot/electron-dist/45.3.4-darwin-arm64"
        let programa = ProgramaMaximo(tipo: .electron(version: ruta, inventario: "abc", firma: .sellada), proyectos: [])
        let quitar = Elemento(nombre: CachesMaximo200.electron, detalle: "", consecuencia: "",
            rutas: [URL(fileURLWithPath: ruta)], tamano: 25_000_000, categoria: .cachesApps, riesgo: .seguro,
            seleccionado: true, marcable: true, nivel: .maximo)
        let comprimir = Elemento(nombre: "Comprimir", detalle: "", consecuencia: "",
            rutas: [URL(fileURLWithPath: programa.raiz)], tamano: 12_000_000, categoria: .comprimir, riesgo: .seguro,
            seleccionado: true, marcable: true, accion: .comprimir(programa.compresion))
        XCTAssertEqual(LoteMaximo.sinBeneficio([quitar, comprimir], nil), [comprimir.id])
        XCTAssertTrue(LoteMaximo.sinBeneficio([comprimir], nil).isEmpty)
        XCTAssertFalse(CacheElectronAPFS.permiteRetirar(quitar, maximo: true, lote: [quitar], exitosos: []))
    }
}
