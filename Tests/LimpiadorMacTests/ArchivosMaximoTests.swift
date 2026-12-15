import Foundation
import XCTest
@testable import LimpiadorMac

final class ArchivosMaximoTests: XCTestCase {
    private let fm = FileManager.default
    private let despues = Date(timeIntervalSinceNow: 10_800)

    private func entorno(_ f: (URL) throws -> Void) throws {
        let base = Rutas.enHome("lm-archivos-\(UUID().uuidString)")
        try fm.createDirectory(at: base, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: base) }
        try f(base)
    }

    func testSoloCacheNodeConCabeceraConocidaYEnMaximo() throws {
        try entorno { base in
            let carpeta = base.appendingPathComponent("Library/Application Support/ai.opencode.desktop/compile-cache/v24.22.0-arm64-74e9056e-501")
            try fm.createDirectory(at: carpeta, withIntermediateDirectories: true)
            let archivo = carpeta.appendingPathComponent("ae63d19d")
            try Data([0, 0, 0, 0]).write(to: archivo)
            XCTAssertTrue(ArchivosMaximo.cacheOpenCode(casa: base, ahora: despues).isEmpty)
            try Data([0xb2, 0xdb, 0xdf, 0x8a, 0, 1, 2, 3]).write(to: archivo)
            XCTAssertTrue(ArchivosMaximo.cacheOpenCode(casa: base).isEmpty)
            var el = try XCTUnwrap(ArchivosMaximo.cacheOpenCode(casa: base, ahora: despues).first)
            el.marcable = true
            XCTAssertEqual(el.nivel, .maximo)
            XCTAssertEqual(AreaMaximo.identificar(el), .caches)
            XCTAssertTrue(ArchivosMaximo.vigente(el, maximo: true, procesos: Procesos(), casa: base, ahora: despues))
            XCTAssertFalse(ArchivosMaximo.vigente(el, maximo: false, procesos: Procesos(), casa: base, ahora: despues))
            try Data("trabajo".utf8).write(to: carpeta.appendingPathComponent("documento.txt"))
            XCTAssertTrue(ArchivosMaximo.cacheOpenCode(casa: base, ahora: despues).isEmpty)
            XCTAssertFalse(ArchivosMaximo.vigente(el, maximo: true, procesos: Procesos(), casa: base, ahora: despues))
        }
    }

    func testResultadosSoloConEleccionIndividualSinInflarProyeccion() throws {
        try entorno { base in
            let shell = base.appendingPathComponent(".local/share/opencode/shell/" + String(repeating: "a", count: 40))
            let proyecto = base.appendingPathComponent("Downloads/openbot-main")
            let db = proyecto.appendingPathComponent(".openbot-build/replay-e2e-measure/out/db-root")
            for dir in [shell, db] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
            try Data("{}".utf8).write(to: proyecto.appendingPathComponent("package.json"))
            try Data("salida".utf8).write(to: shell.appendingPathComponent("sh_1234567890ab.out"))
            try Data("SQLite format 3\0".utf8).write(to: db.appendingPathComponent("openbot.db"))
            let elementos = ArchivosMaximo.resultados(casa: base, ahora: despues)
            XCTAssertEqual(elementos.count, 2)
            for el in elementos {
                XCTAssertTrue(ArchivosMaximo.opcional(el))
                XCTAssertTrue(ArchivosMaximo.vigente(el, maximo: true, procesos: Procesos(), casa: base, ahora: despues))
            }
            func lote(_ ids: Set<UUID>) -> LoteMaximo {
                LoteMaximo(plan: .calcular(elementos), visibles: elementos, indice: nil,
                           bloqueos: [], bloqueoGradle: nil, incluirOptIn: true, agresivos: true, resultados: ids)
            }
            XCTAssertTrue(lote([]).usuario.isEmpty)
            let primero = try XCTUnwrap(elementos.first)
            let resultado = lote([primero.id])
            XCTAssertEqual(resultado.usuario.map(\.id), [primero.id])
            XCTAssertTrue(resultado.inmediatos.isEmpty)
            XCTAssertEqual(resultado.bytesInmediatos, 0)
            XCTAssertGreaterThan(resultado.bytesPapelera, 0)
            try fm.createSymbolicLink(at: shell.appendingPathComponent("sh_1234567890aa.out"), withDestinationURL: proyecto)
            try Data("otra".utf8).write(to: db.appendingPathComponent("personal.db"))
            XCTAssertTrue(ArchivosMaximo.resultados(casa: base, ahora: despues).isEmpty)
        }
    }

    func testConservarDescartaRetirarTantoPadresComoHijos() {
        let raices: Set<String> = ["/prueba/.bun/install/cache", "/prueba/app/node_modules"]
        func retira(_ ruta: String) -> Bool {
            Elemento(nombre: "Borrar", detalle: "", consecuencia: "", rutas: [URL(fileURLWithPath: ruta)],
                     categoria: .desarrollo, riesgo: .seguro).retiraPaquetesBun(raices)
        }
        XCTAssertTrue(retira("/prueba/.bun/install/cache"))
        XCTAssertTrue(retira("/prueba/app"))
        XCTAssertTrue(retira("/prueba/app/node_modules/@area"))
        XCTAssertFalse(retira("/prueba/app/node_modules-otra"))
        XCTAssertFalse(retira("/prueba/app2"))
    }
}
