import Foundation
import XCTest
@testable import LimpiadorMac

final class ProteccionArbolTests: XCTestCase {
    private func enTemporal(_ prueba: (URL) throws -> Void) throws {
        let base = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("limpiador-arbol-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: base) }
        try prueba(base)
    }

    func testUnSecretoPrevioImpidePrepararLaCarpetaEntera() throws {
        try enTemporal { base in
            for nombre in [".env", "CLAVE.KDBX", ".env.production", "PG_VERSION", ".git", "LocalHistory"] {
                let carpeta = base.appendingPathComponent(UUID().uuidString)
                let nivel = carpeta.appendingPathComponent("subcarpeta")
                try FileManager.default.createDirectory(at: nivel, withIntermediateDirectories: true)
                try Data([1]).write(to: nivel.appendingPathComponent(nombre))
                XCTAssertTrue(Seguridad.sePuedeBorrar(carpeta))
                XCTAssertNil(try? BorradoVerificado(carpeta, analizado: Date()))
            }
        }
    }

    func testAltaPosteriorBloqueaMaximoSinFechaDeActividad() throws {
        try enTemporal { base in
            let cache = base.appendingPathComponent("cache.bin")
            try Data([1, 2]).write(to: cache)
            let el = Elemento(nombre: "Prueba", detalle: "", consecuencia: "", rutas: [base],
                              categoria: .cachesApps, riesgo: .seguro, seleccionado: true, marcable: true)
            let extra = base.appendingPathComponent(".env")
            try Data([3]).write(to: extra)
            let res = Limpiador.limpiar([el], modo: .definitivo, maximo: true, progreso: { _, _ in }, capturar: {
                var p = Procesos()
                p.fiable = true
                return p
            })
            XCTAssertEqual(res.elementosLimpiados, 0)
            XCTAssertEqual(res.omitidos.count, 1)
            XCTAssertTrue(Rutas.existe(cache))
            XCTAssertTrue(Rutas.existe(extra))
        }
    }

    func testEnlacesFisicosInternosDejanIntactoElExterno() throws {
        try enTemporal { base in
            let carpeta = base.appendingPathComponent("dependencias")
            let fuera = base.appendingPathComponent("original.dat")
            try Data([1, 2, 3]).write(to: fuera)
            try FileManager.default.createDirectory(at: carpeta, withIntermediateDirectories: false)
            for nombre in ["a", "b", "c"] {
                try FileManager.default.linkItem(at: fuera, to: carpeta.appendingPathComponent(nombre))
            }
            let plan = try BorradoVerificado(carpeta, analizado: Date())
            try plan.ejecutar(copias: [:], cancelado: { false }, sigueLibre: { true })
            XCTAssertFalse(Rutas.existe(carpeta))
            let conservado = try Data(contentsOf: fuera)
            XCTAssertEqual(conservado, Data([1, 2, 3]))
        }
    }

    func testCambioConFechaDeModificacionAntiguaBloqueaLaRetirada() throws {
        try enTemporal { base in
            let archivo = base.appendingPathComponent("salida.bin")
            try Data([1]).write(to: archivo)
            let previo = Date(timeIntervalSinceNow: -60)
            try FileManager.default.setAttributes([.modificationDate: previo.addingTimeInterval(-100)], ofItemAtPath: archivo.path)
            XCTAssertNil(try? BorradoVerificado(base, analizado: previo))
        }
    }

    func testAltaTrasInspeccionNoSeElimina() throws {
        try enTemporal { base in
            let copia = base.appendingPathComponent("temporal")
            try FileManager.default.createDirectory(at: copia, withIntermediateDirectories: false)
            let plan = try BorradoVerificado(copia, analizado: Date())
            let nuevo = copia.appendingPathComponent("inesperado.bin")
            try Data([7, 8]).write(to: nuevo)
            do {
                try plan.ejecutar(copias: [:], cancelado: { false }, sigueLibre: { true })
                XCTFail("Una carpeta cambiada no debe figurar como retirada")
            } catch is BorradoVerificado.Fallo {}
            XCTAssertTrue(Rutas.existe(nuevo))
        }
    }

    func testEnlaceEnArbolNoArrastraElDestinoYNoAcreditaCopia() throws {
        try enTemporal { base in
            let destino = base.appendingPathComponent("dato.bin")
            try Data([1]).write(to: destino)
            let carpeta = base.appendingPathComponent("carpeta")
            try FileManager.default.createDirectory(at: carpeta, withIntermediateDirectories: false)
            let enlace = carpeta.appendingPathComponent("enlace")
            try FileManager.default.createSymbolicLink(at: enlace, withDestinationURL: destino)
            XCTAssertNil(Huella.sha256(enlace))
            let plan = try BorradoVerificado(carpeta, analizado: Date())
            try plan.ejecutar(copias: [:], cancelado: { false }, sigueLibre: { true })
            XCTAssertTrue(Rutas.existe(destino))
            XCTAssertFalse(Rutas.existe(carpeta))
        }
    }

    func testDetenerAntesDeRetirarConservaLasEntradas() throws {
        try enTemporal { base in
            let archivo = base.appendingPathComponent("cache.bin")
            try Data([9]).write(to: archivo)
            let plan = try BorradoVerificado(base, analizado: Date())
            do {
                try plan.ejecutar(copias: [:], cancelado: { true }, sigueLibre: { true })
                XCTFail("La cancelación no debería completarse como éxito")
            } catch BorradoVerificado.Fallo.cancelado {}
            XCTAssertEqual(plan.retirados, 0)
            XCTAssertTrue(Rutas.existe(archivo))
        }
    }
}
