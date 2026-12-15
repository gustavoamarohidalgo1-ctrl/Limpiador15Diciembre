import CryptoKit
import Foundation
import XCTest
@testable import LimpiadorMac

final class OptimizacionSIGATests: XCTestCase {
    private let fm = FileManager.default
    private var despues: Date { Date(timeIntervalSinceNow: 3 * 3600) }
    private let codigo = "backend/src/main/resources/static/app.js"
    private let generado = "backend/target/classes/static/app.js"

    private func sesion(prefijo: String = "siga-prueba", _ comprobar: (URL) throws -> Void) throws {
        let raiz = URL(fileURLWithPath: Rutas.tmp).appendingPathComponent(prefijo + "." + String(UUID().uuidString.prefix(8)))
        try fm.createDirectory(at: raiz, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: raiz) }
        try escribir(raiz, "backend/pom.xml", Data("<project/>".utf8))
        try comprobar(raiz)
    }

    private func escribir(_ raiz: URL, _ ruta: String, _ datos: Data = Data([1])) throws {
        let destino = raiz.appendingPathComponent(ruta)
        try fm.createDirectory(at: destino.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        try datos.write(to: destino)
    }

    func testSoloSeClonaUnaCopiaDeCompilacionIdenticaSinTocarFuentes() throws {
        try sesion { raiz in
            let datos = Data(repeating: 42, count: 128 * 1024)
            try escribir(raiz, codigo, datos)
            try escribir(raiz, generado, datos)
            try escribir(raiz, "backend/target/classes/static/datos.js", datos)
            XCTAssertTrue(OptimizacionSIGA.reservada(raiz.path))
            XCTAssertTrue(OptimizacionSIGA.analizar(raiz.path, procesos: Procesos()).isEmpty)
            let candidatos = OptimizacionSIGA.analizar(raiz.path, procesos: Procesos(), ahora: despues)
            let el = try XCTUnwrap(candidatos.first)
            XCTAssertEqual(candidatos.count, 1)
            XCTAssertEqual(el.rutas.map(\.path), [raiz.appendingPathComponent(generado).path])
            guard case .clonar(let g) = el.accion else { return XCTFail("Solo se admite la clonación") }
            XCTAssertTrue(OptimizacionSIGA.grupoClonable(g))
            XCTAssertFalse(OptimizacionSIGA.grupoClonable(.init(original: g.copias[0], copias: [g.original])))
            var comp = el
            comp.accion = .comprimir(Compresion(raices: [raiz.path], minDias: 1))
            comp.prevision = PrevisionCompresion([.init(ruta: g.original.ruta, ahorro: 30_000),
                                                  .init(ruta: g.copias[0].ruta, ahorro: 30_000)],
                                                 ocupan: 262_144)
            XCTAssertEqual(Totales.sumaSinRepetir([comp, el]), el.prevision?.ahorro)
            XCTAssertEqual(Totales.sumaSinRepetir([comp]), 60_000)
            var ajeno = el
            ajeno.dueno = "Bibliotecas"
            ajeno.enUso = .carpetaTemporal(nombre: "Bibliotecas temporales", raiz: raiz.path)
            ajeno.rutas = [raiz.appendingPathComponent("frontend/node_modules")]
            XCTAssertTrue(OptimizacionSIGA.esGrupo(ajeno))
            ajeno.accion = .comprimir(Compresion(raices: ajeno.rutas.map(\.path), minDias: 2.0 / 24,
                                              extensiones: ["js"], mirarPaquetes: true, sesionTemporal: raiz.path))
            XCTAssertFalse(OptimizacionSIGA.esGrupo(ajeno))
            XCTAssertTrue(OptimizacionSIGA.permite(el, maximo: true, procesos: Procesos(), ahora: despues))
            XCTAssertFalse(OptimizacionSIGA.permite(el, maximo: false, procesos: Procesos(), ahora: despues))
            try escribir(raiz, codigo, Data(repeating: 43, count: datos.count))
            XCTAssertFalse(OptimizacionSIGA.permite(el, maximo: true, procesos: Procesos(), ahora: despues))
        }
    }

    func testCacheYClasesVerificadasSinBasesPerfilesNiEntregables() throws {
        try sesion { raiz in
            let cabecera = Data([0xca, 0xfe, 0xba, 0xbe, 0, 0, 0, 61]) + Data(repeating: 2, count: 8192)
            let cache = Data([0x30, 0x5c, 0x72, 0xa7, 0x1b, 0x6d, 0xfb, 0xfc]) + Data(repeating: 3, count: 8192)
            try escribir(raiz, "backend/src/main/java/org/Foo.java")
            try escribir(raiz, "backend/target/classes/org/Foo$Interior.class", cabecera)
            try escribir(raiz, "backend/target/classes/org/Foo.class", cache)
            try escribir(raiz, "backend/target/classes/org/SinFuente.class", cabecera)
            try escribir(raiz, "backend/target/app.jar", cabecera)
            try escribir(raiz, "profile/Local State")
            try escribir(raiz, "profile/Default/Preferences")
            try escribir(raiz, "profile/Default/Cache/Cache_Data/0123456789abcdef_0", cache)
            try escribir(raiz, "profile/Default/Cache/Cache_Data/0123456789abcdef_1", cabecera)
            try escribir(raiz, "profile/Default/Cache/Cache_Data/datos.db", cache)
            try escribir(raiz, "profile/Default/Cookies", cache)
            let el = try XCTUnwrap(OptimizacionSIGA.analizar(raiz.path, procesos: Procesos(), ahora: despues).first)
            XCTAssertEqual(el.accion, .borrar)
            XCTAssertEqual(Set(el.rutas.map(\.lastPathComponent)), ["Foo$Interior.class", "0123456789abcdef_0"])
            XCTAssertEqual(el.nivel, .maximo)
            XCTAssertTrue(OptimizacionSIGA.permite(el, maximo: true, procesos: Procesos(), ahora: despues))
            var alterado = el
            alterado.rutas.append(raiz.appendingPathComponent("profile"))
            XCTAssertFalse(OptimizacionSIGA.permite(alterado, maximo: true, procesos: Procesos(), ahora: despues))
            try fm.removeItem(at: raiz.appendingPathComponent("backend/src/main/java/org/Foo.java"))
            XCTAssertFalse(OptimizacionSIGA.permite(el, maximo: true, procesos: Procesos(), ahora: despues))
        }
    }

    func testSeDescartanEnlacesActividadYCapturasIncompletas() throws {
        try sesion { raiz in
            let datos = Data(repeating: 42, count: 128 * 1024)
            try escribir(raiz, codigo, datos)
            try escribir(raiz, generado, datos)
            var p = Procesos()
            var apps = [String: Procesos.InfoApp]()
            p.programas = [.init(pid: 412, ruta: raiz.path + "/backend/programa", apps: &apps)]
            XCTAssertTrue(OptimizacionSIGA.analizar(raiz.path, procesos: p, ahora: despues).isEmpty)
            p = Procesos()
            p.fiable = false
            XCTAssertTrue(OptimizacionSIGA.analizar(raiz.path, procesos: p, ahora: despues).isEmpty)
            try fm.linkItem(at: raiz.appendingPathComponent(generado), to: raiz.appendingPathComponent("otro.js"))
            XCTAssertTrue(OptimizacionSIGA.analizar(raiz.path, procesos: Procesos(), ahora: despues).isEmpty)
            try fm.removeItem(at: raiz.appendingPathComponent("otro.js"))
            try fm.moveItem(at: raiz.appendingPathComponent("backend/target"), to: raiz.appendingPathComponent("guardado"))
            try fm.createSymbolicLink(atPath: raiz.path + "/backend/target", withDestinationPath: "../guardado")
            XCTAssertTrue(OptimizacionSIGA.analizar(raiz.path, procesos: Procesos(), ahora: despues).isEmpty)
        }
    }

    func testMavenSoloRetiraLaDescargaVerificadaContraCadaArchivoInstalado() throws {
        try sesion(prefijo: "siga-tools") { raiz in
            // Tar sintético con encabezado de directorio lib/ y dos archivos de texto.
            let archivo = try XCTUnwrap(Data(base64Encoded: "H4sIAAAAAAAC/+3USw6CMBSF4S6FDVD6goTlFEIiRqpBZf0WdFQdAon6f5Pb3EkHJ+f6i28PXT74qQu5lbWs6+LUN4VYkYoq55YZpfP9rXWlnMhKsYP79ebH+L34T/5D/k0fimEKO+Zvk/yNNaXIFPlvbs2c8Rv9n+//c9Gex+61lcdYk63675L+l1oZ+r+HOWFaAAAAAAAAAAAAAADAd3sAF+kv0AAoAAA="))
            let tar = try XCTUnwrap(CargoVerificado.descomprimir(archivo))
            let dir = "apache-maven-3.9.99"
            XCTAssertNil(CargoVerificado.inventario(tar, paquete: dir))
            XCTAssertNil(CargoVerificado.inventario(tar, paquete: "otra-raiz", admitirDirectorios: true))
            try escribir(raiz, "maven.tgz", archivo)
            try escribir(raiz, dir + "/bin/mvn", Data("mvn".utf8))
            try escribir(raiz, dir + "/lib/maven-core-3.9.99.jar", Data("core".utf8))
            XCTAssertTrue(OptimizacionSIGA.analizar(raiz.path, procesos: Procesos(), ahora: despues).isEmpty)
            let sha = SHA512.hash(data: archivo).map { String(format: "%02x", $0) }.joined()
            try escribir(raiz, "maven.sha512", Data(sha.utf8))
            let el = try XCTUnwrap(OptimizacionSIGA.analizar(raiz.path, procesos: Procesos(), ahora: despues).first)
            XCTAssertEqual(el.rutas.map(\.lastPathComponent), ["maven.tgz"])
            XCTAssertEqual(el.copiasExigidas.count, 2)
            XCTAssertTrue(el.copiasExigidas.allSatisfy(\.sigueIgual))
            XCTAssertTrue(OptimizacionSIGA.permite(el, maximo: true, procesos: Procesos(), ahora: despues))
            try escribir(raiz, dir + "/lib/maven-core-3.9.99.jar", Data("edit".utf8))
            XCTAssertFalse(el.copiasExigidas.allSatisfy(\.sigueIgual))
            XCTAssertFalse(OptimizacionSIGA.permite(el, maximo: true, procesos: Procesos(), ahora: despues))
        }
    }

    func testEstaticosEntreSesionesSoloSiCoincidenYEstanLibresAmbasSesiones() throws {
        try sesion(prefijo: "siga-a") { a in
            try sesion(prefijo: "siga-b") { b in
                let datos = Data(repeating: 65, count: 64 * 1024)
                for base in [a, b] {
                    try escribir(base, codigo, datos)
                    try escribir(base, codigo + ".map", datos)
                    try escribir(base, codigo + ".db", datos)
                }
                try escribir(a, generado, datos)
                let raices = [b.path, a.path]
                XCTAssertTrue(OptimizacionSIGA.entreSesiones(raices, procesos: Procesos()).isEmpty)
                let lote = OptimizacionSIGA.entreSesiones(raices, procesos: Procesos(), ahora: despues)
                XCTAssertEqual(lote.count, 1)
                let el = try XCTUnwrap(lote.first)
                XCTAssertEqual(el.rutas.map(\.path), [b.appendingPathComponent(codigo + ".map").path])
                XCTAssertEqual(el.originalesSIGA, [a.appendingPathComponent(codigo + ".map").path])
                guard case .clonar(let grupo) = el.accion else { return XCTFail("Se esperaba una unión APFS") }
                XCTAssertTrue(OptimizacionSIGA.grupoClonable(grupo))
                XCTAssertTrue(OptimizacionSIGA.destinoDeClon(grupo.copias[0].ruta))
                XCTAssertTrue(OptimizacionSIGA.permite(el, maximo: true, procesos: Procesos(), ahora: despues))
                XCTAssertFalse(OptimizacionSIGA.permite(el, maximo: false, procesos: Procesos(), ahora: despues))
                for raiz in raices {
                    var ocupado = Procesos()
                    var apps = [String: Procesos.InfoApp]()
                    ocupado.programas = [.init(pid: 412, ruta: raiz + "/backend/activo", apps: &apps)]
                    XCTAssertFalse(OptimizacionSIGA.permite(el, maximo: true, procesos: ocupado, ahora: despues))
                }
                try escribir(b, codigo + ".map", Data(repeating: 66, count: datos.count))
                XCTAssertFalse(OptimizacionSIGA.permite(el, maximo: true, procesos: Procesos(), ahora: despues))
                XCTAssertTrue(OptimizacionSIGA.entreSesiones(raices, procesos: Procesos(), ahora: despues).isEmpty)
            }
        }
    }

    func testSoloIntermediosMavenVerificadosSinAbarcarTodoElInforme() throws {
        try sesion { raiz in
            try escribir(raiz, "backend/src/main/java/org/Foo.java")
            let base = "backend/target/"
            let listas = base + "maven-status/maven-compiler-plugin/compile/default-compile/"
            try escribir(raiz, listas + "createdFiles.lst", Data("org/Foo.class\n".utf8))
            try escribir(raiz, listas + "inputFiles.lst", Data("documento.txt".utf8))
            try escribir(raiz, base + "jacoco.exec", Data([1, 0xc0, 0xc0, 0x10, 7, 0x10]))
            try escribir(raiz, base + "site/jacoco/jacoco.xml", Data("<!DOCTYPE report PUBLIC \"-//JACOCO//DTD Report 1.1//EN\">".utf8))
            try escribir(raiz, base + "site/jacoco/informe.html", Data("<html>informe personal</html>".utf8))
            try escribir(raiz, base + "surefire-reports/TEST-org.Foo.xml", Data("<testsuite name=\"org.Foo\" href=\"surefire-test-report\"/>".utf8))
            try escribir(raiz, base + "surefire-reports/TEST-org.Otro.xml", Data("<prueba/>".utf8))
            let el = try XCTUnwrap(OptimizacionSIGA.analizar(raiz.path, procesos: Procesos(), ahora: despues).first)
            XCTAssertEqual(Set(el.rutas.map(\.lastPathComponent)), ["createdFiles.lst", "jacoco.exec", "jacoco.xml", "TEST-org.Foo.xml"])
            XCTAssertTrue(OptimizacionSIGA.permite(el, maximo: true, procesos: Procesos(), ahora: despues))
            try escribir(raiz, base + "jacoco.exec", Data([0, 1, 2]))
            XCTAssertFalse(OptimizacionSIGA.permite(el, maximo: true, procesos: Procesos(), ahora: despues))
        }
    }

    func testParDeJARRequiereMavenYSeOfreceSoloParaPapelera() throws {
        try sesion { raiz in
            // Dos ZIP sintéticos con org/Foo.class, primero directo y luego en BOOT-INF/classes.
            let original = try XCTUnwrap(Data(base64Encoded: "UEsDBBQAAAAAAFu2i11ZuTA6FQAAABUAAAAUAAAATUVUQS1JTkYvTUFOSUZFU1QuTUZNYW5pZmVzdC1WZXJzaW9uOiAxLjBQSwMEFAAAAAAAW7aLXWUPy/YIAAAACAAAAA0AAABvcmcvRm9vLmNsYXNzyv66vgAAAD1QSwMEFAAAAAAAW7aLXcJBJDUDAAAAAwAAACYAAABNRVRBLUlORi9tYXZlbi9vcmcvc2lnYS9wb20ucHJvcGVydGllc2FiY1BLAQIUAxQAAAAAAFu2i11ZuTA6FQAAABUAAAAUAAAAAAAAAAAAAACAAQAAAABNRVRBLUlORi9NQU5JRkVTVC5NRlBLAQIUAxQAAAAAAFu2i11lD8v2CAAAAAgAAAANAAAAAAAAAAAAAACAAUcAAABvcmcvRm9vLmNsYXNzUEsBAhQDFAAAAAAAW7aLXcJBJDUDAAAAAwAAACYAAAAAAAAAAAAAAIABegAAAE1FVEEtSU5GL21hdmVuL29yZy9zaWdhL3BvbS5wcm9wZXJ0aWVzUEsFBgAAAAADAAMA0QAAAMEAAAAAAA=="))
            let jar = try XCTUnwrap(Data(base64Encoded: "UEsDBBQAAAAAAFu2i11ZuTA6FQAAABUAAAAUAAAATUVUQS1JTkYvTUFOSUZFU1QuTUZNYW5pZmVzdC1WZXJzaW9uOiAxLjBQSwMEFAAAAAAAW7aLXWUPy/YIAAAACAAAAB4AAABCT09ULUlORi9jbGFzc2VzL29yZy9Gb28uY2xhc3PK/rq+AAAAPVBLAwQUAAAAAABbtotdwkEkNQMAAAADAAAAFQAAAEJPT1QtSU5GL2xpYi9tYWluLmphcmFiY1BLAQIUAxQAAAAAAFu2i11ZuTA6FQAAABUAAAAUAAAAAAAAAAAAAACAAQAAAABNRVRBLUlORi9NQU5JRkVTVC5NRlBLAQIUAxQAAAAAAFu2i11lD8v2CAAAAAgAAAAeAAAAAAAAAAAAAACAAUcAAABCT09ULUlORi9jbGFzc2VzL29yZy9Gb28uY2xhc3NQSwECFAMUAAAAAABbtotdwkEkNQMAAAADAAAAFQAAAAAAAAAAAAAAgAGLAAAAQk9PVC1JTkYvbGliL21haW4uamFyUEsFBgAAAAADAAMA0QAAAMEAAAAAAA=="))
            let ruta = "backend/target/siga-1.0.jar"
            try escribir(raiz, "backend/src/main/java/org/Foo.java")
            try escribir(raiz, ruta, jar)
            try escribir(raiz, ruta + ".original", original)
            XCTAssertTrue(OptimizacionSIGA.analizar(raiz.path, procesos: Procesos(), ahora: despues).isEmpty)
            try escribir(raiz, "backend/target/maven-archiver/pom.properties", Data("artifactId=siga\ngroupId=org\nversion=1.0\n".utf8))
            let el = try XCTUnwrap(OptimizacionSIGA.analizar(raiz.path, procesos: Procesos(), ahora: despues).first)
            XCTAssertTrue(OptimizacionSIGA.esPaqueteMaven(el))
            XCTAssertEqual(el.rutas.count, 2)
            XCTAssertTrue(el.enPapeleraMaximo)
            XCTAssertFalse(el.seleccionado)
            XCTAssertTrue(OptimizacionSIGA.permite(el, maximo: true, procesos: Procesos(), ahora: despues))
            XCTAssertFalse(OptimizacionSIGA.permite(el, maximo: false, procesos: Procesos(), ahora: despues))
            try escribir(raiz, ruta, original)
            XCTAssertFalse(OptimizacionSIGA.permite(el, maximo: true, procesos: Procesos(), ahora: despues))
        }
    }
}
