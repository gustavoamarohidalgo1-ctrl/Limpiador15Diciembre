import Darwin
import Foundation
import XCTest
@testable import LimpiadorMac

final class APFSElectronTests: XCTestCase {
    private let fm = FileManager.default

    private func conVersion(_ prueba: (URL, Date) throws -> Void) throws {
        let raiz = URL(fileURLWithPath: "/private/tmp/lm-prueba-electron-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: raiz, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: raiz) }
        let version = raiz.appendingPathComponent("electron-dist/45.3.4-darwin-arm64", isDirectory: true)
        let dist = version.appendingPathComponent("dist", isDirectory: true)
        try fm.createDirectory(at: dist, withIntermediateDirectories: true)
        var filas = [String]()
        for nombre in ["", "Electron.app", "Electron.app/Contents", "Electron.app/Contents/MacOS"] {
            let url = nombre.isEmpty ? dist : dist.appendingPathComponent(nombre, isDirectory: true)
            if !nombre.isEmpty { try fm.createDirectory(at: url, withIntermediateDirectories: false) }
            XCTAssertEqual(chmod(url.path, 0o755), 0)
            filas.append("d 755 " + nombre)
        }
        for nombre in ["version", "LICENSE", "LICENSES.chromium.html", "Electron.app/Contents/MacOS/Electron"] {
            let url = dist.appendingPathComponent(nombre)
            try Data((nombre == "version" ? "45.3.4" : "Prueba del inventario").utf8).write(to: url)
            XCTAssertEqual(chmod(url.path, 0o644), 0)
            filas.append("f 644 \(nombre) " + (try XCTUnwrap(Huella.sha256(url))))
        }
        try Data(filas.joined(separator: "\n").utf8).write(to: version.appendingPathComponent("files.sha256"))
        let futuro = Date().addingTimeInterval(3 * 3600)
        XCTAssertTrue(CacheElectronAPFS.reservada(raiz))
        XCTAssertNil(CacheElectronAPFS.comprobar(version))
        XCTAssertNotNil(CacheElectronAPFS.comprobar(version, ahora: futuro))
        try prueba(version, futuro)
    }

    func testManifestoRechazaCambiosYArchivosAdicionales() throws {
        try conVersion { version, futuro in
            let extra = version.appendingPathComponent("dist/Electron.app/borrador.txt")
            try Data("mío".utf8).write(to: extra)
            XCTAssertNil(CacheElectronAPFS.comprobar(version, ahora: futuro))
            try self.fm.removeItem(at: extra)
            try Data("archivo alterado".utf8).write(to: version.appendingPathComponent("dist/LICENSE"))
            XCTAssertNil(CacheElectronAPFS.comprobar(version, ahora: futuro))
        }
    }

    func testNoAceptaUnManifiestoEnlazadoNiLaMismaCopia() throws {
        try conVersion { version, futuro in
            let dist = version.appendingPathComponent("dist", isDirectory: true)
            XCTAssertNil(CacheElectronAPFS.comprobar(version, copia: dist, ahora: futuro))
            let original = version.appendingPathComponent("files.sha256")
            let externo = version.deletingLastPathComponent().appendingPathComponent("externo")
            try self.fm.moveItem(at: original, to: externo)
            try self.fm.createSymbolicLink(at: original, withDestinationURL: externo)
            XCTAssertNil(CacheElectronAPFS.comprobar(version, ahora: futuro))
        }
    }

    func testDosCopiasConLaMismaHuellaSoloValenSiSonClones() throws {
        try conVersion { version, futuro in
            let dist = version.appendingPathComponent("dist", isDirectory: true)
            let par = version.deletingLastPathComponent().appendingPathComponent("otro", isDirectory: true)
            guard clonefile(dist.path, par.path, 0) == 0 else {
                throw XCTSkip("El volumen de pruebas no admite clonefile.")
            }
            XCTAssertNotNil(CacheElectronAPFS.comprobar(version, copia: par, ahora: futuro))
            let archivo = par.appendingPathComponent("LICENSE")
            try Data("Prueba del inventario".utf8).write(to: archivo, options: .atomic)
            XCTAssertNil(CacheElectronAPFS.comprobar(version, copia: par, ahora: futuro))
        }
    }

    func testLaParejaNecesitaElPaqueteExactoYRetiradaCorrecta() {
        let base = "/proyecto"
        let copias = "/caches/herramienta/electron-dist/45.3.4-darwin-arm64"
        let modulo = base + "/node_modules/electron"
        func elemento(_ ruta: String, _ categoria: Categoria) -> Elemento {
            Elemento(nombre: "Prueba", detalle: "", consecuencia: "", rutas: [URL(fileURLWithPath: ruta)],
                     tamano: 2_000_000, categoria: categoria, riesgo: .seguro, seleccionado: true, marcable: true,
                     enUso: .proyecto(nombre: "Proyecto", raiz: base), nivel: .maximo, cambioAnalizado: Date(),
                     soloEnConjuntoAPFS: categoria == .cachesApps)
        }
        let cache = elemento(copias, .cachesApps)
        var paquete = elemento(modulo, .proyectos)
        let vecina = elemento(modulo + "-extra", .proyectos)
        let referencias = [copias, modulo].enumerated().map { i, ruta in
            ReferenciaAPFS(ruta: ruta + "/dist/version", dispositivo: 1, inodo: UInt64(10 + i),
                           enlaces: 1, clon: 22, copias: 2, bytes: 2_000_000)
        }
        let plan = GruposAPFS(referencias).plan([cache, paquete, vecina])
        XCTAssertTrue(Evaluador.admiteAhorroConjunto(cache, riesgo: .seguro, nuevos: []))
        XCTAssertFalse(Evaluador.admiteAhorroConjunto(cache, riesgo: .cuidado, nuevos: []))
        XCTAssertEqual(plan.adicional([cache, paquete, vecina]), 2_000_000)
        XCTAssertTrue(plan.sinAhorroConjunto([cache, paquete]).isEmpty)
        XCTAssertEqual(plan.sinAhorroConjunto([cache, vecina]), [cache.id])
        XCTAssertFalse(CacheElectronAPFS.tienePareja(cache, en: [paquete], exitosos: [vecina.id]))
        XCTAssertTrue(CacheElectronAPFS.tienePareja(cache, en: [paquete], exitosos: [paquete.id]))
        XCTAssertFalse(CacheElectronAPFS.permiteRetirar(cache, maximo: false, lote: [paquete], exitosos: [paquete.id]))
        paquete.desmarcadoAMano = true
        XCTAssertEqual(plan.adicional([cache, paquete]), 0)
        XCTAssertEqual(plan.sinAhorroConjunto([cache, paquete]), [cache.id])
    }

    func testDescuentoEnPaquetesPequenosDelProyecto() {
        for ruta in ["/p/node_modules/n", "/p/node_modules/@scope", "/p/target/debug/build/c",
                     "/p/target/release/incremental/c"] {
            XCTAssertTrue(GruposAPFS.esFraccionDeArtefacto(ruta))
        }
        for ruta in ["/p/node_modules2/n", "/p/node_modules/n/lib", "/p/build/c", "/p/downloads/incremental/c"] {
            XCTAssertFalse(GruposAPFS.esFraccionDeArtefacto(ruta))
        }
    }
}
