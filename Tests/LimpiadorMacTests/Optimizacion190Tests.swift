import Darwin
import Foundation
import XCTest
@testable import LimpiadorMac

final class Optimizacion190Tests: XCTestCase {
    func testRaicesDeCargoRequierenProyectoYMarcador() throws {
        let fm = FileManager.default
        let proyecto = Rutas.enHome("LimpiadorMac-Cargo-\(UUID().uuidString)")
        try fm.createDirectory(at: proyecto, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: proyecto) }
        let target = proyecto.appendingPathComponent("target")
        let objetos = target.appendingPathComponent("release/deps")
        let salida = target.appendingPathComponent("release/bundle")
        try fm.createDirectory(at: objetos, withIntermediateDirectories: true)
        try fm.createDirectory(at: salida, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: target.appendingPathComponent("release/build"), withDestinationURL: salida)
        try Data().write(to: proyecto.appendingPathComponent("Cargo.toml"))
        XCTAssertTrue(Escaner.intermediosCargo190([target.path]).isEmpty)
        try Data().write(to: target.appendingPathComponent(".rustc_info.json"))
        XCTAssertEqual(Escaner.intermediosCargo190([target.path]), [objetos.path])
        try fm.removeItem(at: proyecto.appendingPathComponent("Cargo.toml"))
        XCTAssertTrue(Escaner.intermediosCargo190([target.path]).isEmpty)
    }

    func testSoloComprimeCacheIncrementalDeRustVerificada() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: tmp) }
        let base = tmp.appendingPathComponent("incremental")
        for carpeta in ["demo-123/s-abc-def", "demo-123/s-abc-working"] {
            let sesion = base.appendingPathComponent(carpeta)
            try fm.createDirectory(at: sesion, withIntermediateDirectories: true)
            for nombre in ["dep-graph.bin", "query-cache.bin", "otro.bin", "dep-graph.part.bin"] {
                let url = sesion.appendingPathComponent(nombre)
                try Data("RSIC".utf8).write(to: url)
                let aceptado = !carpeta.hasSuffix("working") && ["dep-graph.bin", "query-cache.bin"].contains(nombre)
                XCTAssertEqual(Escaner.cacheIncrementalRust(url.path, en: base.path), aceptado)
                try Data("otra firma".utf8).write(to: url)
                XCTAssertFalse(Escaner.cacheIncrementalRust(url.path, en: base.path))
            }
        }
    }

    func testCompresionRespetaInventarioYRetiradas() throws {
        let fm = FileManager.default
        let raiz = Rutas.enHome("Library/Caches/limpiador-objetos-\(UUID().uuidString)")
        let seRetira = raiz.appendingPathComponent("antiguas")
        try fm.createDirectory(at: seRetira, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: raiz) }
        let estable = raiz.appendingPathComponent("libestable.rlib")
        let cambia = raiz.appendingPathComponent("cambia.rmeta")
        let nueva = raiz.appendingPathComponent("nueva.o")
        let retirar = seRetira.appendingPathComponent("otra.rlib")
        let datos = raiz.appendingPathComponent("datos.sqlite")
        let contenido = Data(repeating: 65, count: 256 * 1024)
        for archivo in [estable, cambia, retirar, datos] { try contenido.write(to: archivo) }
        let compresion = Compresion(raices: [raiz.path], minDias: 0.25, extensiones: Escaner.tiposObjetoCargo190)
        let futuro = Date(timeIntervalSinceNow: 24 * 3600)
        let busqueda = Compresor.buscar(compresion, abiertos: ArchivosAbiertos(), ahora: futuro)
        XCTAssertEqual(Set(busqueda.candidatos.map(\.ruta)), Set([estable.path, cambia.path, retirar.path]))
        XCTAssertGreaterThan(busqueda.ahorro, 0)
        let plan = PrevisionCompresion(busqueda.candidatos.map {
            .init(ruta: $0.ruta, ahorro: $0.ahorro, estado: $0.estado)
        }, ocupan: busqueda.ocupan)
        let aprobados = plan.autorizados(omitirArboles: [seRetira.path])
        XCTAssertNil(aprobados[retirar.path])
        XCTAssertTrue(plan.autorizados(omitirArboles: [raiz.path]).isEmpty)
        try contenido.write(to: nueva)
        try Data(repeating: 66, count: contenido.count).write(to: cambia, options: .atomic)
        let revisada = Compresor.buscar(compresion, abiertos: ArchivosAbiertos(), ahora: futuro, autorizados: aprobados)
        XCTAssertEqual(revisada.candidatos.map(\.ruta), [estable.path])
        XCTAssertEqual(revisada.cambiaronDesdeAnalisis, 1)
        let porClonar = Compresor.buscar(compresion, abiertos: ArchivosAbiertos(), excluir: [estable.path],
                                        ahora: futuro, autorizados: aprobados)
        XCTAssertTrue(porClonar.candidatos.isEmpty)
    }
}
