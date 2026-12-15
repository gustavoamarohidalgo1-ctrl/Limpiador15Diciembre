import Darwin
import Foundation
import XCTest
@testable import LimpiadorMac

final class CompresionPruebasTests: XCTestCase {
    private let fm = FileManager.default
    private func entorno(_ cuerpo: (URL) throws -> Void) throws {
        let raiz = URL(fileURLWithPath: Rutas.tmp + "/lm-test." + String(UUID().uuidString.prefix(8)))
        try fm.createDirectory(at: raiz, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: raiz) }
        try cuerpo(raiz)
    }

    private func escribir(_ ruta: String, _ texto: String = "prueba") throws {
        try fm.createDirectory(atPath: Rutas.padre(ruta), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        try Data(texto.utf8).write(to: URL(fileURLWithPath: ruta))
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: ruta)
    }

    func testRaizNodeRequiereManifiestoEdadYExtensionesLimitadas() throws {
        try entorno { raiz in
            let dir = raiz.appendingPathComponent("frontend/node_modules")
            try escribir(dir.path + "/lib/index.js")
            var c = Compresion(raices: [dir.path], minDias: 2.0/24, extensiones: ["js"], sesionTemporal: raiz.path)
            XCTAssertFalse(c.autoriza(dir))
            try escribir(raiz.path + "/frontend/package.json", "{}")
            XCTAssertTrue(c.autoriza(dir))
            XCTAssertFalse(c.autoriza(raiz))
            c.extensiones = ["js","db"]
            XCTAssertFalse(c.autoriza(dir))
            c.extensiones = ["js"]
            c.minDias = 0
            XCTAssertFalse(c.autoriza(dir))
            c.minDias = 1
            c.ignorarCtime = true
            XCTAssertFalse(c.autoriza(dir))
        }
    }

    func testPythonConNombreParecidoOEnlaceNoSeToca() throws {
        try entorno { raiz in
            let ruta = raiz.path + "/venv/lib/python3.13/site-packages"
            try escribir(ruta + "/pkg/ejemplo.py")
            XCTAssertNil(BibliotecaDePrueba.reconocer(ruta, sesion: raiz.path))
            try escribir(raiz.path + "/venv/pyvenv.cfg")
            XCTAssertEqual(BibliotecaDePrueba.reconocer(ruta, sesion: raiz.path), .python)
            try fm.createSymbolicLink(atPath: raiz.path + "/.venv", withDestinationPath: raiz.path + "/venv")
            XCTAssertNil(BibliotecaDePrueba.reconocer(raiz.path + "/.venv/lib/python3.13/site-packages", sesion: raiz.path))
            try fm.setAttributes([.posixPermissions: 0o777], ofItemAtPath: ruta)
            XCTAssertNil(BibliotecaDePrueba.reconocer(ruta, sesion: raiz.path))
        }
    }

    func testDistingueDistribucionDelSDKDeDiscosYClavesDelEmulador() throws {
        try entorno { raiz in
            let base = raiz.path + "/sdk/system-images/android-35/default/arm64-v8a"
            try escribir(base + "/source.properties", "AndroidVersion.ApiLevel=35\nSystemImage.TagId=default\nSystemImage.Abi=arm64-v8a\n")
            try escribir(base + "/package.xml")
            try escribir(raiz.path + "/project/app/archivo")
            try escribir(raiz.path + "/gradle/caches/CACHEDIR.TAG", "Signature: 8a477f597d28d172789f06886806bc55\n# Gradle")
            XCTAssertNil(BibliotecaDePrueba.reconocer(base, sesion: raiz.path))
            try escribir(raiz.path + "/avd/userdata.img")
            XCTAssertEqual(BibliotecaDePrueba.reconocer(base, sesion: raiz.path), .distribucion)
            XCTAssertNil(BibliotecaDePrueba.reconocer(raiz.path + "/avd", sesion: raiz.path))
            var s = stat()
            s.st_size = 100_000
            s.st_nlink = 1
            XCTAssertFalse(BibliotecaDePrueba.baseDelSDK(base + "/system.img", en: base, s))
            s.st_blocks = 208
            XCTAssertTrue(BibliotecaDePrueba.baseDelSDK(base + "/system.img", en: base, s))
            for nombre in ["userdata.img","encryptionkey.img","ramdisk.img","data/system.img"] {
                XCTAssertFalse(BibliotecaDePrueba.baseDelSDK(base + "/" + nombre, en: base, s))
            }
            try fm.removeItem(atPath: raiz.path + "/project")
            XCTAssertNil(BibliotecaDePrueba.reconocer(base, sesion: raiz.path))
        }
    }
}
