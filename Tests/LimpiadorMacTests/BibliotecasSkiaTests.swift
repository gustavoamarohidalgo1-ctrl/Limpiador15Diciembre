import Darwin
import Foundation
import XCTest
@testable import LimpiadorMac

final class BibliotecasSkiaTests: XCTestCase {
    func testSoloArquitecturasBibliotecasYPlataformasConocidas() {
        let ios = BibliotecaSkia.Plataforma.ios
        XCTAssertTrue(ios.acepta(["libskia.xcframework", "ios-arm64_arm64e", "libskia.a"]))
        XCTAssertFalse(ios.acepta(["libskia.xcframework", "macos-arm64_x86_64", "libskia.a"]))
        XCTAssertFalse(ios.acepta(["libskia.xcframework", "ios-arm64_arm64e", "libsvg.a"]))
        XCTAssertFalse(ios.acepta(["libskia.xcframework", "tvos-arm64_arm64e", "libskia.a"]))
        XCTAssertTrue(BibliotecaSkia.Plataforma.android.acepta(["arm64-v8a", "libskia.a"]))
        XCTAssertFalse(BibliotecaSkia.Plataforma.android.acepta(["x86", "personal.a"]))
        XCTAssertFalse(BibliotecaSkia.Plataforma.android.acepta(["x86", "..", "libskia.a"]))
    }

    func testDescartaBunDuplicadoCambiosDeManifiestoYProyectoEnUso() throws {
        let fm = FileManager.default
        let base = Rutas.enHome("lm-skia-" + UUID().uuidString)
        let p = BibliotecaSkia.Plataforma.android
        let paquete = base.appendingPathComponent("node_modules/" + p.paquete)
        try fm.createDirectory(at: paquete.appendingPathComponent("libs"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        let manifiesto = paquete.appendingPathComponent("package.json")
        let lock = base.appendingPathComponent("bun.lock")
        try Data(#"{"name":"openbot","devDependencies":{"electron":"1"}}"#.utf8)
            .write(to: base.appendingPathComponent("package.json"))
        let firma = "sha512-" + Data(repeating: 1, count: 64).base64EncodedString()
        let datos = ["packages": [p.paquete: [p.paquete + "@1.0.0", firma]]]
        try JSONSerialization.data(withJSONObject: datos).write(to: lock)
        try JSONSerialization.data(withJSONObject: ["name": p.paquete, "version": "1.0.0"]).write(to: manifiesto)
        XCTAssertEqual(chmod(lock.path, 0o644), 0)
        XCTAssertNil(BibliotecaSkia.verificar(p, en: base.path))
        XCTAssertEqual(chmod(lock.path, 0o664), 0)
        let skia = try XCTUnwrap(BibliotecaSkia.verificar(p, en: base.path))
        let programa = ProgramaMaximo(tipo: .skia(skia), proyectos: [base.path])
        func vigente(_ procesos: Procesos) -> Bool {
            programa.vigente(programa.compresion, uso: programa.uso, procesos: procesos)
        }
        XCTAssertTrue(vigente(Procesos()))
        var procesos = Procesos()
        procesos.proyectosEnEditores[base.path.lowercased()] = "Editor"
        XCTAssertFalse(vigente(procesos))
        procesos = Procesos()
        var apps = [String: Procesos.InfoApp]()
        procesos.programas = [.init(pid: 5021, ruta: "/opt/bun", apps: &apps)]
        XCTAssertFalse(vigente(procesos))
        try JSONSerialization.data(withJSONObject: ["name": p.paquete, "version": "2.0.0"]).write(to: manifiesto)
        XCTAssertFalse(vigente(Procesos()))
    }

    func testLaRetiradaDeLaInstalacionNoSumaLaCompresion() {
        let modulos = "/proyecto/node_modules"
        let paquete = modulos + "/react-native-skia-android"
        let archivo = PrevisionCompresion.Archivo(ruta: paquete + "/libs/x86/libskia.a", ahorro: 9_000_000,
                                                   estado: Compresor.EstadoArchivo(stat()))
        let prevision = PrevisionCompresion([archivo], ocupan: 20_000_000)
        XCTAssertEqual(prevision.ahorro(sin: [paquete]), 0)
        XCTAssertEqual(prevision.ahorro(sin: [modulos]), 0)
        XCTAssertEqual(prevision.ahorro(sin: ["/proyecto/native/target"]), 9_000_000)
        XCTAssertEqual(prevision.autorizados(omitirArboles: []).count, 1)
        XCTAssertTrue(prevision.autorizados(omitirArboles: [modulos]).isEmpty)
    }
}
