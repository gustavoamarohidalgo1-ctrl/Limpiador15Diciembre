import Foundation
import XCTest
@testable import LimpiadorMac

final class ModulosClangTests: XCTestCase {
    private let fm = FileManager.default
    private let huellaDePrueba = "3OPO25XTCCROM"
    private let pcm = "SwiftShims-1SR0UO7JYFTZJ.pcm"
    private let moduloSwift = "System-1JGNMYL4R5BXW.swiftmodule"
    private let datos = Data("CPCH".utf8) + Data(repeating: 17, count: 8192)
    private var despues: Date { Date(timeIntervalSinceNow: 3 * 3600) }

    private func prueba(_ cuerpo: (URL, URL, URL) throws -> Void) throws {
        let base = URL(fileURLWithPath: Rutas.tmp).appendingPathComponent(UUID().uuidString)
        let raiz = base.appendingPathComponent("C/clang")
        let carpeta = raiz.appendingPathComponent("ModuleCache")
        let grupo = carpeta.appendingPathComponent(huellaDePrueba)
        try fm.createDirectory(at: grupo, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        try datos.write(to: grupo.appendingPathComponent(pcm))
        try cuerpo(raiz, carpeta, grupo)
    }

    private func analizar(_ raiz: URL, procesos: Procesos = Procesos()) -> Elemento? {
        ModulosClang.analizar(raiz, procesos: procesos, ahora: despues, cache: raiz.deletingLastPathComponent().path)
    }

    func testUnaConfiguracionRecienteNoImpideUsarLaAnterior() throws {
        try prueba { raiz, carpeta, grupo in
            let actual = carpeta.appendingPathComponent("1EM84JQOHIW22")
            try fm.createDirectory(at: actual, withIntermediateDirectories: false)
            let nuevo = actual.appendingPathComponent(pcm)
            try datos.write(to: nuevo)
            try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 7200)], ofItemAtPath: nuevo.path)
            let swift = carpeta.appendingPathComponent(moduloSwift)
            try (Data([0xe2, 0x9c, 0xa8, 0x0e]) + Data(repeating: 1, count: 8192)).write(to: swift)
            try datos.write(to: carpeta.appendingPathComponent("MiProyecto.swiftmodule"))
            let cache = raiz.deletingLastPathComponent().path
            XCTAssertNil(ModulosClang.analizar(raiz, procesos: Procesos(), cache: cache))
            let el = try XCTUnwrap(analizar(raiz))
            XCTAssertEqual(Set(el.rutas.map(\.path)), [grupo.appendingPathComponent(pcm).path, swift.path])
            XCTAssertEqual(el.nivel, .maximo)
            XCTAssertEqual(el.horasQuieto, 2)
            XCTAssertTrue(ModulosClang.sigueValido(el, procesos: Procesos(), ahora: despues, cache: cache))
            var adulterado = el
            adulterado.rutas.append(actual)
            XCTAssertFalse(ModulosClang.sigueValido(adulterado, procesos: Procesos(), ahora: despues, cache: cache))
            try Data().write(to: carpeta.appendingPathComponent("ModuleCache.lock"))
            XCTAssertFalse(ModulosClang.sigueValido(el, procesos: Procesos(), ahora: despues, cache: cache))
        }
    }

    func testCompilacionOCapturaInciertaExcluyeLosModulos() throws {
        try prueba { raiz, _, _ in
            let el = try XCTUnwrap(analizar(raiz))
            var p = Procesos()
            var apps: [String: Procesos.InfoApp] = [:]
            p.programas = [.init(pid: 410, ruta: "/usr/bin/swift-frontend", apps: &apps)]
            XCTAssertNil(analizar(raiz, procesos: p))
            XCTAssertFalse(ModulosClang.sigueValido(el, procesos: p, ahora: despues,
                                                    cache: raiz.deletingLastPathComponent().path))
            p = Procesos()
            p.lineas = ["/usr/bin/clang++ -c ejemplo.cc"]
            XCTAssertNil(analizar(raiz, procesos: p))
            p = Procesos()
            p.fiable = false
            XCTAssertNil(analizar(raiz, procesos: p))
        }
    }

    func testNoAceptaCarpetasMixtasFirmasFalsasNiEnlaces() throws {
        try prueba { raiz, carpeta, grupo in
            let archivo = grupo.appendingPathComponent(pcm)
            XCTAssertNotNil(analizar(raiz))
            for n in ["resultado.pdf", ".oculto", pcm + ".lock", "Otro-1SR0UO7JYFTZJ.pcm"] {
                let otro = grupo.appendingPathComponent(n)
                try Data(repeating: 9, count: 8192).write(to: otro)
                XCTAssertNil(analizar(raiz))
                try fm.removeItem(at: otro)
            }
            let otro = carpeta.appendingPathComponent("otro")
            try fm.linkItem(at: archivo, to: otro)
            XCTAssertNil(analizar(raiz))
            try fm.removeItem(at: archivo)
            try fm.createSymbolicLink(at: archivo, withDestinationURL: otro)
            XCTAssertNil(analizar(raiz))
            try fm.removeItem(at: archivo)
            try fm.removeItem(at: grupo)
            let externo = raiz.appendingPathComponent("fuera")
            try fm.createDirectory(at: externo, withIntermediateDirectories: false)
            try datos.write(to: externo.appendingPathComponent(pcm))
            try fm.createSymbolicLink(at: grupo, withDestinationURL: externo)
            XCTAssertNil(analizar(raiz))
        }
    }
}
