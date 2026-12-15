import Foundation
import XCTest
@testable import LimpiadorMac

final class CacheTrasCierreTests: XCTestCase {
    private let fm = FileManager.default
    private let idBrave = "com.brave.Browser"
    private let idCodex = "com.openai.codex"
    private let datos = Data([0x30, 0x5c, 0x72, 0xa7, 0x1b, 0x6d, 0xfb, 0xfc, 5, 0, 0, 0, 12, 0, 0, 0])
        + Data(repeating: 17, count: 8192)
    private let nombre = "0123456789abcdef_0"
    private var despues: Date { Date(timeIntervalSinceNow: 3600) }

    private func prueba(_ bundleID: String, _ ejecutar: (URL, URL, URL) throws -> Void) throws {
        let base = URL(fileURLWithPath: Rutas.tmp).appendingPathComponent(UUID().uuidString)
        let raiz = base.appendingPathComponent(bundleID == idBrave ? "BraveSoftware" : "Codex")
        let carpeta = raiz.appendingPathComponent(bundleID == idBrave
            ? "Brave-Browser/Default/Cache/Cache_Data" : "Default/Code Cache/js")
        try fm.createDirectory(at: carpeta, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        try datos.write(to: carpeta.appendingPathComponent(nombre))
        try ejecutar(base, raiz, carpeta)
    }

    private func elemento(_ raiz: URL, _ id: String) -> Elemento {
        Elemento(nombre: "Caché", detalle: "", consecuencia: "", rutas: [raiz], tamano: 1_000_000,
                 categoria: .cachesApps, riesgo: .seguro, marcable: true, enUso: .app(nombre: "App", claves: [id]))
    }

    func testRecuperaSoloLaEntradaAprobadaAnteriorAlAnalisis() throws {
        for id in [idBrave, idCodex] {
            try prueba(id) { base, raiz, carpeta in
                let modificado = carpeta.appendingPathComponent("bbbbbbbbbbbbbbbb_0")
                try datos.write(to: modificado)
                try datos.write(to: carpeta.appendingPathComponent("index"))
                try datos.write(to: raiz.appendingPathComponent("0123456789abcdef_0"))
                try Data(repeating: 3, count: 8192).write(to: carpeta.appendingPathComponent("cccccccccccccccc_0"))
                let el = elemento(raiz, id)
                let previa = try XCTUnwrap(CacheTrasCierre.preparar([el], bundleID: id, base: base))
                XCTAssertEqual(previa.ajustar(el, procesos: Procesos())?.rutas, [raiz])
                try datos.write(to: modificado)
                try datos.write(to: carpeta.appendingPathComponent("dddddddddddddddd_0"))
                XCTAssertNil(previa.ajustar(el, procesos: Procesos()))
                let final = try XCTUnwrap(previa.ajustar(el, procesos: Procesos(), ahora: despues))
                XCTAssertEqual(final.rutas.map(\.path), [carpeta.appendingPathComponent(nombre).path])
                XCTAssertEqual(final.id, el.id)
                XCTAssertEqual(final.creadoParaAnalisis, el.creadoParaAnalisis)
                XCTAssertEqual(final.horasQuieto, 0.5)
                XCTAssertEqual(final.bytesLiberables, final.tamanosRutas[0])
                XCTAssertTrue(final.bytesLiberables <= el.bytesLiberables)
                var abiertos = Procesos()
                abiertos.apps = [.init(nombre: "App", bundleID: id.lowercased(), pid: 514)]
                XCTAssertNil(previa.ajustar(el, procesos: abiertos, ahora: despues))
                abiertos.fiable = false
                XCTAssertNil(previa.ajustar(el, procesos: abiertos, ahora: despues))
            }
        }
    }

    func testRechazaDesmarcadosEnlacesYFlujosMultiples() throws {
        try prueba(idBrave) { base, raiz, carpeta in
            var el = elemento(raiz, idBrave)
            el.desmarcadoAMano = true
            XCTAssertNil(CacheTrasCierre.preparar([el], bundleID: idBrave, base: base))
            el.desmarcadoAMano = false
            XCTAssertNil(CacheTrasCierre.preparar([el], bundleID: idCodex, base: base))
            let previa = try XCTUnwrap(CacheTrasCierre.preparar([el], bundleID: idBrave, base: base))
            let otro = carpeta.appendingPathComponent("0123456789abcdef_1")
            try datos.write(to: otro)
            XCTAssertNil(previa.ajustar(el, procesos: Procesos(), ahora: despues))
            let original = carpeta.appendingPathComponent(nombre)
            try fm.removeItem(at: original)
            let externo = raiz.appendingPathComponent("externo")
            try fm.moveItem(at: otro, to: externo)
            try fm.createSymbolicLink(at: original, withDestinationURL: externo)
            XCTAssertNil(previa.ajustar(el, procesos: Procesos(), ahora: despues))
            XCTAssertNil(CacheTrasCierre.preparar([elemento(raiz, idBrave)], bundleID: idBrave, base: base))
        }
    }
}
