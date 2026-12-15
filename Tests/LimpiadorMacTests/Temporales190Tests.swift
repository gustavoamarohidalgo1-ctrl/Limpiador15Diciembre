import Foundation
import XCTest
@testable import LimpiadorMac

final class Temporales190Tests: XCTestCase {
    private func conRaiz(_ prueba: (URL) throws -> Void) throws {
        let raiz = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: raiz, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: raiz) }
        try prueba(raiz)
    }

    func testSoloTemporalesReconocidos() throws {
        try conRaiz { raiz in
            for nombre in ["npm-23", "pip-build-abc", "uv-abc", "node-compile-cache"] {
                let carpeta = raiz.appendingPathComponent(nombre)
                try FileManager.default.createDirectory(at: carpeta, withIntermediateDirectories: false)
                try Data([1]).write(to: carpeta.appendingPathComponent("cache.db"))
                XCTAssertEqual(Escaner.riesgoTemporalTmp(carpeta), .seguro, nombre)
            }
            let archivo = raiz.appendingPathComponent("xcrun_db")
            try Data([1]).write(to: archivo)
            XCTAssertEqual(Escaner.riesgoTemporalTmp(archivo), .seguro)
        }
    }

    func testLosDesconocidosYArchivosConPrefijoNecesitanRevision() throws {
        try conRaiz { raiz in
            XCTAssertEqual(Escaner.riesgoTemporalTmp(raiz), .revisar)
            for nombre in ["proyecto.tmp", "npm-informe", "pip-codigo.py"] {
                let archivo = raiz.appendingPathComponent(nombre)
                try Data([1]).write(to: archivo)
                XCTAssertEqual(Escaner.riesgoTemporalTmp(archivo), .revisar, nombre)
            }
            XCTAssertEqual(Escaner.riesgoTemporalTmp(raiz.appendingPathComponent("uv-ausente")), .revisar)
        }
    }

    func testCopiasYClavesQuedanExcluidasInclusoComprimidas() throws {
        try conRaiz { raiz in
            for nombre in ["datos.SQL.GZ", "boveda.kdbx", "respaldo-2026.tar.gz", "npm-proyecto.BAK",
                           "npm-backup-11", "pip-copia-1", "uv-llaves.kdbx.xz", "datos.sqlite3.zst", ".env.local"] {
                let archivo = raiz.appendingPathComponent(nombre)
                try Data([1]).write(to: archivo)
                XCTAssertEqual(Escaner.riesgoTemporalTmp(archivo), .cuidado, nombre)
            }
        }
    }

    func testInspeccionIncluyeOcultosYDependenciasSinSeguirEnlaces() throws {
        try conRaiz { raiz in
            let carpeta = raiz.appendingPathComponent("npm-456")
            let oculta = carpeta.appendingPathComponent("node_modules/.oculta")
            try FileManager.default.createDirectory(at: oculta, withIntermediateDirectories: true)
            let datos = oculta.appendingPathComponent("clientes.sql.gz")
            try Data([1]).write(to: datos)
            XCTAssertEqual(Escaner.riesgoTemporalTmp(carpeta), .cuidado)
            let enlace = raiz.appendingPathComponent("pip-123")
            try FileManager.default.createSymbolicLink(at: enlace, withDestinationURL: carpeta)
            XCTAssertEqual(Escaner.riesgoTemporalTmp(enlace), .revisar)
        }
    }
}
