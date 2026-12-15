import Foundation
import XCTest
@testable import LimpiadorMac

final class ArchivoSIGATests: XCTestCase {
    private var fm: FileManager { FileManager.default }
    private var despues: Date { Date(timeIntervalSinceNow: 3 * 3600) }
    private let carga = Data(repeating: 0x63, count: 512 * 1024)
    private let fichero = "backend/target/archivo de prueba.bin"

    private func sesion(_ probar: (URL, URL) throws -> Void) throws {
        let tmp = URL(fileURLWithPath: Rutas.tmp)
        let raiz = tmp.appendingPathComponent("siga-prueba." + UUID().uuidString.prefix(8))
        let destino = tmp.appendingPathComponent("lm-prueba-" + UUID().uuidString)
        for ruta in [raiz, destino] {
            try fm.createDirectory(at: ruta, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        defer { try? fm.removeItem(at: raiz); try? fm.removeItem(at: destino) }
        try fm.createDirectory(at: raiz.appendingPathComponent("backend/target"), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        try Data("<project/>".utf8).write(to: raiz.appendingPathComponent("backend/pom.xml"))
        try carga.write(to: raiz.appendingPathComponent(fichero))
        try probar(raiz, destino)
    }

    func testExigeEstructuraReposoPropiedadYProcesosFiables() throws {
        try sesion { raiz, _ in
            XCTAssertNil(ArchivoSIGA.analizar([raiz.path], procesos: Procesos()))
            var p = Procesos()
            p.fiable = false
            XCTAssertNil(ArchivoSIGA.analizar([raiz.path], procesos: p, ahora: despues))
            p.fiable = true
            p.proyectosEnEditores[raiz.path.lowercased()] = "Editor"
            XCTAssertNil(ArchivoSIGA.analizar([raiz.path], procesos: p, ahora: despues))
            let plan = try XCTUnwrap(ArchivoSIGA.analizar([raiz.path, raiz.path], procesos: Procesos(), ahora: despues))
            XCTAssertEqual(plan.raices, [raiz.path])
            XCTAssertEqual(plan.archivos, 2)
            XCTAssertEqual(plan.bases, 0)
            try fm.removeItem(at: raiz.appendingPathComponent("backend/pom.xml"))
            XCTAssertNil(ArchivoSIGA.analizar([raiz.path], procesos: Procesos(), ahora: despues))
        }
    }

    func testOmiteBasesIncompletasEnUsoOConEnlacesYArchivosConEnlacesDuros() throws {
        try sesion { raiz, destino in
            func noSeOfrece() {
                XCTAssertNil(ArchivoSIGA.analizar([raiz.path], procesos: Procesos(), ahora: despues))
            }
            let pg = raiz.appendingPathComponent("pg")
            try fm.createSymbolicLink(at: pg, withDestinationURL: destino)
            noSeOfrece()
            try fm.removeItem(at: pg)
            try fm.createDirectory(at: pg, withIntermediateDirectories: false)
            try Data("16\n".utf8).write(to: pg.appendingPathComponent("PG_VERSION"))
            noSeOfrece()
            try Data().write(to: pg.appendingPathComponent("postmaster.pid"))
            noSeOfrece()
            try fm.removeItem(at: pg)
            try fm.linkItem(at: raiz.appendingPathComponent(fichero), to: destino.appendingPathComponent("externo"))
            noSeOfrece()
        }
    }

    #if DEBUG
    func testFrontendSoloIncluyeModulosDeLaPruebaYNoSigueLosEnlaces() throws {
        try sesion { raiz, destino in
            try fm.removeItem(at: raiz.appendingPathComponent("backend"))
            let principal = destino.appendingPathComponent("proyecto/node_modules")
            let modulos = raiz.appendingPathComponent("frontend/node_modules")
            for ruta in [principal, modulos, raiz.appendingPathComponent("backend/src")] {
                try fm.createDirectory(at: ruta, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            }
            let biblioteca = principal.appendingPathComponent("biblioteca.js")
            try Data("principal".utf8).write(to: biblioteca)
            try carga.write(to: modulos.appendingPathComponent("solo-prueba.js"))
            try fm.createSymbolicLink(at: modulos.appendingPathComponent("externos"), withDestinationURL: principal)
            for nombre in ["package.json", "package-lock.json"] {
                try Data("{}".utf8).write(to: raiz.appendingPathComponent("frontend/" + nombre))
            }
            XCTAssertNil(ArchivoSIGA.analizar([raiz.path], procesos: Procesos(), ahora: despues))
            try fm.createDirectory(at: raiz.appendingPathComponent("frontend/tests"), withIntermediateDirectories: false)
            let plan = try XCTUnwrap(ArchivoSIGA.analizar([raiz.path, principal.path], procesos: Procesos(), ahora: despues))
            XCTAssertEqual(plan.raices, [raiz.path])
            XCTAssertEqual(plan.archivos, 3)
            let resultado = try ArchivoSIGA.probar(plan, destino: destino, ahora: despues)
            XCTAssertNil(resultado.aviso)
            XCTAssertFalse(fm.fileExists(atPath: raiz.path))
            XCTAssertEqual(try String(contentsOf: biblioteca, encoding: .utf8), "principal")
        }
    }

    func testPublicaArchivoYGuiaConHuellaYEnlacesSinSeguir() throws {
        try sesion { raiz, destino in
            let externo = destino.appendingPathComponent("fuera")
            try Data("externo".utf8).write(to: externo)
            try fm.createSymbolicLink(at: raiz.appendingPathComponent("enlace"), withDestinationURL: externo)
            try fm.createSymbolicLink(atPath: raiz.path + "/roto", withDestinationPath: "inexistente")
            let plan = try XCTUnwrap(ArchivoSIGA.analizar([raiz.path], procesos: Procesos(), ahora: despues))
            let resultado = try ArchivoSIGA.probar(plan, destino: destino, ahora: despues)
            XCTAssertNil(resultado.aviso)
            XCTAssertGreaterThan(resultado.ahorro, 0)
            XCTAssertFalse(fm.fileExists(atPath: raiz.path))
            XCTAssertEqual(try String(contentsOf: externo, encoding: .utf8), "externo")
            let hash = try XCTUnwrap(Huella.sha256(resultado.archivo))
            let instrucciones = try String(contentsOf: resultado.guia, encoding: .utf8)
            XCTAssertTrue(instrucciones.contains(hash))
            XCTAssertTrue(instrucciones.contains(resultado.archivo.lastPathComponent))
            let carpeta = resultado.archivo.deletingLastPathComponent()
            XCTAssertEqual(ArchivoSIGA.copias(en: destino).map(\.archivo), [resultado.archivo])
            XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: carpeta.path)),
                           [resultado.archivo.lastPathComponent, resultado.guia.lastPathComponent])
            XCTAssertEqual(Compresor.EstadoArchivo(ruta: carpeta.path)!.modo & 0o777, 0o700)
            XCTAssertEqual(Compresor.EstadoArchivo(ruta: resultado.archivo.path)!.modo & 0o777, 0o600)
        }
    }

    func testCambioTrasElAnalisisImpideLaSustitucion() throws {
        try sesion { raiz, destino in
            let plan = try XCTUnwrap(ArchivoSIGA.analizar([raiz.path], procesos: Procesos(), ahora: despues))
            let nuevo = Data(repeating: 0x61, count: carga.count)
            try nuevo.write(to: raiz.appendingPathComponent(fichero))
            XCTAssertThrowsError(try ArchivoSIGA.probar(plan, destino: destino, ahora: despues))
            XCTAssertEqual(try Data(contentsOf: raiz.appendingPathComponent(fichero)), nuevo)
            XCTAssertTrue(try fm.contentsOfDirectory(atPath: destino.path).isEmpty)
        }
    }

    func testCancelarTrasElTrasladoDevuelveTodosLosOriginales() throws {
        try sesion { raiz, destino in
            let plan = try XCTUnwrap(ArchivoSIGA.analizar([raiz.path], procesos: Procesos(), ahora: despues))
            var visto = false
            XCTAssertThrowsError(try ArchivoSIGA.probar(plan, destino: destino, ahora: despues, cancelado: { visto }) { _ in
                visto = !self.fm.fileExists(atPath: raiz.path)
            })
            XCTAssertTrue(visto)
            XCTAssertEqual(try Data(contentsOf: raiz.appendingPathComponent(fichero)), carga)
            XCTAssertTrue(try fm.contentsOfDirectory(atPath: destino.path).isEmpty)
        }
    }

    func testCorrupcionDeLaCopiaAntesDeConfirmarDevuelveLasPruebas() throws {
        try sesion { raiz, destino in
            let plan = try XCTUnwrap(ArchivoSIGA.analizar([raiz.path], procesos: Procesos(), ahora: despues))
            var alterado = false
            XCTAssertThrowsError(try ArchivoSIGA.probar(plan, destino: destino, ahora: despues, progreso: { _ in
                guard !self.fm.fileExists(atPath: raiz.path),
                      let archivo = Rutas.hijos(destino).flatMap(Rutas.hijos).first(where: { $0.path.hasSuffix(plan.formato) }) else { return }
                alterado = (try? Data("dañado".utf8).write(to: archivo)) != nil
            }))
            XCTAssertTrue(alterado)
            XCTAssertEqual(try Data(contentsOf: raiz.appendingPathComponent(fichero)), carga)
        }
    }
    #endif
}
