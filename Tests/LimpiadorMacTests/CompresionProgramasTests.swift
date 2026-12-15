import Darwin
import Foundation
import XCTest
@testable import LimpiadorMac

final class CompresionProgramasTests: XCTestCase {
    private let fm = FileManager.default

    private func entorno(_ probar: (String) throws -> Void) throws {
        let base = Rutas.tmp + "/lm-test." + UUID().uuidString
        try fm.createDirectory(atPath: base, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(atPath: base) }
        try probar(base)
    }

    private func escribir(_ ruta: String, datos: Data, ejecutable: Bool = false) throws -> stat {
        try fm.createDirectory(atPath: Rutas.padre(ruta), withIntermediateDirectories: true)
        try datos.write(to: URL(fileURLWithPath: ruta))
        try fm.setAttributes([.posixPermissions: ejecutable ? 0o755 : 0o644], ofItemAtPath: ruta)
        var estado = stat()
        XCTAssertEqual(lstat(ruta, &estado), 0)
        return estado
    }

    private func cabecera(_ tipo: UInt32, cpu: UInt32 = 0x0100000c, ordenes: UInt32 = 2) -> Data {
        let valores: [UInt32] = [0xfeedfacf, cpu, 0, tipo, ordenes, 256, 0, 0]
        return valores.map(\.littleEndian).withUnsafeBytes { Data($0) }
    }

    func testLaExtensionNoAcreditaUnaBibliotecaNiUnEjecutable() {
        XCTAssertTrue(ProgramaMaximo.machO(cabecera(6), tamano: 8192, biblioteca: true))
        XCTAssertTrue(ProgramaMaximo.machO(cabecera(2, cpu: 0x01000007), tamano: 8192, biblioteca: false))
        XCTAssertFalse(ProgramaMaximo.machO(cabecera(2), tamano: 8192, biblioteca: true))
        XCTAssertFalse(ProgramaMaximo.machO(cabecera(6, cpu: 0), tamano: 8192, biblioteca: true))
        XCTAssertFalse(ProgramaMaximo.machO(cabecera(6, ordenes: UInt32.max), tamano: 8192, biblioteca: true))
        XCTAssertFalse(ProgramaMaximo.machO(cabecera(6), tamano: 200, biblioteca: true))
        XCTAssertFalse(ProgramaMaximo.machO(Data(), tamano: 8192, biblioteca: true))
    }

    func testReleaseExcluyeIntermediosEnlacesYArchivosReemplazados() throws {
        try entorno { base in
            let programa = ProgramaMaximo(tipo: .release, proyectos: [base])
            let dir = programa.raiz
            let datos = cabecera(6) + Data(count: 8192)
            let ruta = dir + "/libejemplo.dylib"
            let inicial = try escribir(ruta, datos: datos)
            XCTAssertTrue(programa.admite(ruta, en: dir, estado: inicial))
            XCTAssertFalse(programa.admite(ruta, en: base, estado: inicial))
            let intermedio = dir + "/deps/libejemplo.dylib"
            let otro = try escribir(intermedio, datos: datos)
            XCTAssertFalse(programa.admite(intermedio, en: dir, estado: otro))
            try fm.moveItem(atPath: ruta, toPath: base + "/anterior")
            var reemplazo = try escribir(ruta, datos: datos)
            XCTAssertFalse(programa.admite(ruta, en: dir, estado: inicial))
            try fm.linkItem(atPath: ruta, toPath: base + "/enlace")
            XCTAssertEqual(lstat(ruta, &reemplazo), 0)
            XCTAssertFalse(programa.admite(ruta, en: dir, estado: reemplazo))
        }
    }

    func testNativoRequierePermisoDeEjecucionYFormatoMachO() throws {
        try entorno { base in
            let programa = ProgramaMaximo(tipo: .nativo("arm64"), proyectos: [base])
            let ruta = programa.raiz + "/openbot"
            let datos = cabecera(2) + Data(count: 8192)
            let sinPermiso = try escribir(ruta, datos: datos)
            XCTAssertFalse(programa.admite(ruta, en: programa.raiz, estado: sinPermiso))
            let ejecutable = try escribir(ruta, datos: datos, ejecutable: true)
            XCTAssertTrue(programa.admite(ruta, en: programa.raiz, estado: ejecutable))
            let falso = try escribir(ruta, datos: Data(count: 8192), ejecutable: true)
            XCTAssertFalse(programa.admite(ruta, en: programa.raiz, estado: falso))
        }
    }

    func testJavascriptSoloEnSalidasDirectasOChunksReales() throws {
        try entorno { base in
            let programa = ProgramaMaximo(tipo: .javascript, proyectos: [base])
            let dir = programa.raiz
            let datos = Data("ejemplo".utf8)
            for relativo in ["index.js", "chunks/proceso.js", "index.js.map", "src/fuente.js", "datos.db", ".oculto.js"] {
                let ruta = dir + "/" + relativo
                let estado = try escribir(ruta, datos: datos)
                XCTAssertEqual(programa.admite(ruta, en: dir, estado: estado),
                               relativo == "index.js" || relativo == "chunks/proceso.js")
            }
            try fm.moveItem(atPath: dir + "/chunks", toPath: base + "/afuera")
            try fm.createSymbolicLink(atPath: dir + "/chunks", withDestinationPath: base + "/afuera")
            let ruta = dir + "/chunks/proceso.js"
            var estado = stat()
            XCTAssertEqual(lstat(ruta, &estado), 0)
            XCTAssertFalse(programa.admite(ruta, en: dir, estado: estado))
        }
    }

    func testOpenBotRequiereManifiestoLocalYSeOmiteConTrabajoActivo() throws {
        try entorno { base in
            let ruta = base + "/package.json"
            _ = try escribir(ruta, datos: Data(#"{"name":"openbot"}"#.utf8))
            XCTAssertFalse(ProgramaMaximo.proyectoValido(base))
            _ = try escribir(ruta, datos: Data(#"{"name":"openbot","devDependencies":{"electron":"45.3.4"}}"#.utf8))
            XCTAssertTrue(ProgramaMaximo.proyectoValido(base))
            let programa = ProgramaMaximo(tipo: .release, proyectos: [base])
            XCTAssertEqual(programa.compresion.programaMaximo, programa)
            XCTAssertFalse(programa.compresion.apps)
            var procesos = Procesos()
            XCTAssertTrue(programa.sinActividad(procesos))
            procesos.proyectosEnEditores[base.lowercased()] = "Editor"
            XCTAssertFalse(programa.sinActividad(procesos))
            procesos = Procesos()
            procesos.fiable = false
            XCTAssertFalse(programa.sinActividad(procesos))
            try fm.moveItem(atPath: ruta, toPath: base + "/otro")
            try fm.createSymbolicLink(atPath: ruta, withDestinationPath: base + "/otro")
            XCTAssertFalse(ProgramaMaximo.proyectoValido(base))
        }
    }

    func testElectronExigeUbicacionExactaConservaSelloYRechazaRecientes() throws {
        try entorno { base in
            let version = base + "/45.3.4-darwin-arm64"
            XCTAssertNil(ProgramaMaximo.electron(version: version, proyectos: [base]))
            let programa = ProgramaMaximo(tipo: .electron(version: version, inventario: "prueba", firma: .sellada),
                                          proyectos: [base])
            XCTAssertTrue(programa.compresion.apps)
            let dir = programa.raiz
            for relativo in ["Contents/Frameworks/datos", "Contents/Info.plist",
                             "Contents/Frameworks/_CodeSignature/CodeResources", "datos"] {
                let ruta = dir + "/" + relativo
                var estado = try escribir(ruta, datos: Data("prueba".utf8))
                XCTAssertFalse(programa.admite(ruta, en: dir, estado: estado))
                estado.st_ctimespec.tv_sec = 1
                XCTAssertEqual(programa.admite(ruta, en: dir, estado: estado), relativo == "Contents/Frameworks/datos")
            }
        }
    }
}
