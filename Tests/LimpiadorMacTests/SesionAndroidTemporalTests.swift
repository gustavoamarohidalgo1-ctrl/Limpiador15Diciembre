import CryptoKit
import Foundation
import XCTest
@testable import LimpiadorMac

final class SesionAndroidTemporalTests: XCTestCase {
    private let fm = FileManager.default
    private let version = "gradle/caches/8.13/"
    private let idTransformacion = String(repeating: "a", count: 32)
    private var despues: Date { Date(timeIntervalSinceNow: 3 * 3600) }

    private func escribir(_ raiz: URL, _ ruta: String, _ datos: Data = Data([1])) throws {
        let destino = raiz.appendingPathComponent(ruta)
        try fm.createDirectory(at: destino.deletingLastPathComponent(), withIntermediateDirectories: true)
        try datos.write(to: destino)
    }

    private func sesion(prefijo: String = "prueba-speed", _ comprobar: (URL) throws -> Void) throws {
        let base = URL(fileURLWithPath: Rutas.tmp).appendingPathComponent(prefijo + "." + String(UUID().uuidString.prefix(8)))
        try fm.createDirectory(at: base, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: base) }
        for d in ["gradle", "project", "avd", "sdk"] {
            try fm.createDirectory(at: base.appendingPathComponent(d), withIntermediateDirectories: false)
        }
        try escribir(base, "project/resultado.pdf")
        try escribir(base, "avd/userdata.img")
        try escribir(base, "gradle/gradle.properties")
        try escribir(base, "gradle/caches/CACHEDIR.TAG", Data("Signature: 8a477f597d28d172789f06886806bc55\n# Gradle".utf8))
        try escribir(base, version + "generated-gradle-jars/gradle-api-8.13.jar", Data([80, 75, 3, 4]) + Data(repeating: 1, count: 600_000))
        try comprobar(base)
    }

    private func agregarZIP(_ base: URL, emulador: Bool) throws {
        let id = emulador ? "emulator" : "system-images;android-35;default;arm64-v8a"
        let instalado = "sdk/" + id.replacingOccurrences(of: ";", with: "/")
        try escribir(base, instalado + (emulador ? "/emulator" : "/system.img"))
        try escribir(base, instalado + "/source.properties", Data("Pkg.Revision=2\nPkg.UserSrc=false".utf8))
        let datos = Data([80, 75, 3, 4, 5, 6])
        let hash = Insecure.SHA1.hash(data: datos).map { String(format: "%02x", $0) }.joined()
        let catalogo = """
        <catalogo><remotePackage path="\(id)"><revision><major>2</major></revision>
        <archives><archive><complete><size>\(datos.count)</size><checksum type="sha1">\(hash)</checksum>
        </complete></archive></archives></remotePackage></catalogo>
        """
        try escribir(base, emulador ? "repository.xml" : "sysimgs.xml", Data(catalogo.utf8))
        try escribir(base, emulador ? "emulator.zip" : "system.zip", datos)
    }

    func testSoloIncluyeCacheRegenerableYZipConCatalogoEInstalacion() throws {
        try sesion { raiz in
            try agregarZIP(raiz, emulador: true)
            try agregarZIP(raiz, emulador: false)
            try escribir(raiz, "otro.zip")
            let analisis = SesionAndroidTemporal.analizar(raiz.path, procesos: Procesos(), ahora: despues)
            let el = try XCTUnwrap(analisis.elemento)
            XCTAssertEqual(Set(el.rutas.map(\.lastPathComponent)), ["system.zip", "emulator.zip", "gradle-api-8.13.jar"])
            XCTAssertEqual(el.nivel, .maximo)
            XCTAssertTrue(SesionAndroidTemporal.sigueValido(el, procesos: Procesos(), ahora: despues))
            var alterado = el
            alterado.rutas.append(raiz.appendingPathComponent("project"))
            XCTAssertFalse(SesionAndroidTemporal.sigueValido(alterado, procesos: Procesos(), ahora: despues))
            try escribir(raiz, "system.zip", Data([80, 75, 3, 4, 5, 7]))
            try fm.removeItem(at: raiz.appendingPathComponent("sdk/emulator/emulator"))
            XCTAssertFalse(SesionAndroidTemporal.sigueValido(el, procesos: Procesos(), ahora: despues))
            let nuevo = SesionAndroidTemporal.analizar(raiz.path, procesos: Procesos(), ahora: despues)
            XCTAssertEqual(nuevo.elemento?.rutas.map(\.lastPathComponent), ["gradle-api-8.13.jar"])
        }
    }

    func testActividadRecienteProcesoYCapturaIncompletaExcluyenTodaLaSesion() throws {
        try sesion { raiz in
            let reciente = SesionAndroidTemporal.analizar(raiz.path, procesos: Procesos())
            XCTAssertNil(reciente.elemento)
            XCTAssertEqual(reciente.aviso?.titulo, SesionAndroidTemporal.tituloReciente)
            let el = try XCTUnwrap(SesionAndroidTemporal.analizar(raiz.path, procesos: Procesos(), ahora: despues).elemento)
            var p = Procesos()
            var apps = [String: Procesos.InfoApp]()
            p.programas = [.init(pid: 412, ruta: raiz.path + "/sdk/emulator/qemu", apps: &apps)]
            let enUso = SesionAndroidTemporal.analizar(raiz.path, procesos: p, ahora: despues)
            XCTAssertNil(enUso.elemento)
            XCTAssertEqual(enUso.aviso?.titulo, SesionAndroidTemporal.tituloActivo)
            XCTAssertFalse(SesionAndroidTemporal.sigueValido(el, procesos: p, ahora: despues))
            p = Procesos()
            p.fiable = false
            XCTAssertNil(SesionAndroidTemporal.analizar(raiz.path, procesos: p, ahora: despues).elemento)
            let salida = raiz.appendingPathComponent("project/resultado.pdf")
            try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 30)], ofItemAtPath: salida.path)
            XCTAssertFalse(SesionAndroidTemporal.sigueValido(el, procesos: Procesos(), ahora: despues))
        }
    }

    func testNoSigueEnlacesNiAceptaTransformacionesMixtas() throws {
        try sesion { raiz in
            let carpeta = version + "transforms/" + idTransformacion
            for archivo in ["metadata.bin", "results.bin"] { try escribir(raiz, carpeta + "/" + archivo) }
            try escribir(raiz, carpeta + "/transformed/instrumented/lib.jar", Data([80, 75, 3, 4]) + Data(repeating: 2, count: 600_000))
            let el = try XCTUnwrap(SesionAndroidTemporal.analizar(raiz.path, procesos: Procesos(), ahora: despues).elemento)
            XCTAssertEqual(el.rutas.count, 2)
            try escribir(raiz, carpeta + "/transformed/instrumented/.env")
            XCTAssertEqual(SesionAndroidTemporal.analizar(raiz.path, procesos: Procesos(), ahora: despues).elemento?.rutas.count, 1)
            try fm.moveItem(at: raiz.appendingPathComponent("gradle"), to: raiz.appendingPathComponent("guardado"))
            try fm.createSymbolicLink(atPath: raiz.path + "/gradle", withDestinationPath: "guardado")
            XCTAssertFalse(SesionAndroidTemporal.esRaiz(raiz.path))
            XCTAssertFalse(SesionAndroidTemporal.sigueValido(el, procesos: Procesos(), ahora: despues))
        }
    }

    func testSesionConOtroNombreProtegeInclusoMientrasSeCrea() throws {
        try sesion(prefijo: "prueba-next") { raiz in
            XCTAssertTrue(SesionAndroidTemporal.esRaiz(raiz.path))
            try fm.removeItem(at: raiz.appendingPathComponent("avd"))
            XCTAssertTrue(SesionAndroidTemporal.esRaiz(raiz.path))
            let quieta = SesionAndroidTemporal.analizar(raiz.path, procesos: Procesos(), ahora: despues)
            XCTAssertNil(quieta.elemento)
            var p = Procesos()
            var apps = [String: Procesos.InfoApp]()
            p.programas = [.init(pid: 777, ruta: raiz.path + "/sdk/emulator/qemu", apps: &apps)]
            let activa = SesionAndroidTemporal.analizar(raiz.path, procesos: p, ahora: despues)
            XCTAssertEqual(activa.aviso?.titulo, SesionAndroidTemporal.tituloActivo)
            XCTAssertNil(activa.elemento)
        }
    }

    func testZIPConNombreOficialVersionYHuellaEnPruebaNext() throws {
        try sesion(prefijo: "mayda-next") { raiz in
            let paquetes = [
                ("emulator", "emulator-darwin_aarch64-16970787.zip", "emulator", "37.3.10"),
                ("system-images;android-35;default;arm64-v8a", "arm64-v8a-35_r02.zip", "system.img", "2"),
                ("platform-tools", "platform-tools_r37.0.3-darwin.zip", "adb", "37.0.3"),
                ("build-tools;36.0.0", "build-tools_r36_macosx.zip", "aapt2", "36.0.0"),
                ("platforms;android-36", "platform-36_r02.zip", "android.jar", "2")
            ]
            var sistema = "", repositorio = ""
            for (id, zip, testigo, version) in paquetes {
                let raizSDK = "sdk/" + id.replacingOccurrences(of: ";", with: "/")
                try escribir(raiz, raizSDK + "/" + testigo)
                try escribir(raiz, raizSDK + "/source.properties", Data("Pkg.Revision=\(version)\nPkg.UserSrc=false\n".utf8))
                let datos = Data([0x50, 0x4b, 3, 4]) + Data(id.utf8)
                try escribir(raiz, zip, datos)
                let hash = Insecure.SHA1.hash(data: datos).map { String(format: "%02x", $0) }.joined()
                let revision = Swift.zip(["major", "minor", "micro"], version.split(separator: "."))
                    .map { etiqueta, n in "<\(etiqueta)>\(n)</\(etiqueta)>" }.joined()
                let entrada = """
                <remotePackage path="\(id)"><revision>\(revision)</revision>
                <archives><archive><complete><size>\(datos.count)</size><checksum type="sha1">\(hash)</checksum>
                <url>\(zip)</url></complete></archive></archives></remotePackage>
                """
                if id.hasPrefix("system-images;") { sistema += entrada } else { repositorio += entrada }
            }
            try escribir(raiz, "sysimgs.xml", Data("<catalogo>\(sistema)</catalogo>".utf8))
            try escribir(raiz, "repository.xml", Data("<catalogo>\(repositorio)</catalogo>".utf8))
            try escribir(raiz, "otro.zip")
            let el = try XCTUnwrap(SesionAndroidTemporal.analizar(raiz.path, procesos: Procesos(), ahora: despues).elemento)
            XCTAssertEqual(Set(el.rutas.map(\.lastPathComponent)), Set(paquetes.map { $0.1 } + ["gradle-api-8.13.jar"]))
            try escribir(raiz, "sdk/platform-tools/source.properties", Data("Pkg.Revision=36.0.0\nPkg.UserSrc=false".utf8))
            try fm.removeItem(at: raiz.appendingPathComponent("sdk/build-tools/36.0.0/aapt2"))
            try escribir(raiz, "platform-36_r02.zip", Data([0x50, 0x4b, 3, 4, 5]))
            try escribir(raiz, "sysimgs.xml", Data("<catalogo>\(sistema.replacingOccurrences(of: paquetes[1].1, with: "../" + paquetes[1].1))</catalogo>".utf8))
            XCTAssertFalse(SesionAndroidTemporal.sigueValido(el, procesos: Procesos(), ahora: despues))
            let nuevo = try XCTUnwrap(SesionAndroidTemporal.analizar(raiz.path, procesos: Procesos(), ahora: despues).elemento)
            XCTAssertEqual(Set(nuevo.rutas.map(\.lastPathComponent)), [paquetes[0].1, "gradle-api-8.13.jar"])
        }
    }

    func testTransformacionesGradleConMarcadoresYDexDeEstructuraCerrada() throws {
        try sesion(prefijo: "tarea-futura") { raiz in
            let jar = version + "transforms/" + idTransformacion
            let dex = version + "transforms/" + String(repeating: "f", count: 32)
            for carpeta in [jar, dex] {
                for archivo in ["metadata.bin", "results.bin"] { try escribir(raiz, carpeta + "/" + archivo) }
            }
            let marca = jar + "/transformed/.gradle-instrumented-classpath.marker"
            try escribir(raiz, marca, Data())
            try escribir(raiz, jar + "/transformed/.gradle-agent-instrumented.marker", Data())
            try escribir(raiz, jar + "/transformed/instrumented/instrumented-gradle.jar",
                         Data([80, 75, 3, 4]) + Data(repeating: 2, count: 600_000))
            let archivos = dex + "/transformed/lib-runtime/lib-runtime"
            try escribir(raiz, archivos + "_dex/classes.dex", Data("dex\n035\0".utf8) + Data(repeating: 0, count: 128))
            let sinteticos = archivos + "_global-synthetics"
            try fm.createDirectory(at: raiz.appendingPathComponent(sinteticos), withIntermediateDirectories: false)
            let el = try XCTUnwrap(SesionAndroidTemporal.analizar(raiz.path, procesos: Procesos(), ahora: despues).elemento)
            XCTAssertEqual(el.rutas.count, 3)
            try escribir(raiz, marca, Data([1]))
            try escribir(raiz, sinteticos + "/informe.pdf")
            XCTAssertFalse(SesionAndroidTemporal.sigueValido(el, procesos: Procesos(), ahora: despues))
            let quedan = SesionAndroidTemporal.analizar(raiz.path, procesos: Procesos(), ahora: despues)
            XCTAssertEqual(quedan.elemento?.rutas.map(\.lastPathComponent), ["gradle-api-8.13.jar"])
        }
    }

    func testCacheDeTareasGradleExigeContenedorYClaveMetadatosCRCYSoloSalidas() throws {
        // Dos tar.gz sintéticos con cabeceras PAX y METADATA de Gradle 8.13.
        // La clave a…a contiene tree-result, la b…b contiene un informe ajeno a la caché.
        let valida = try XCTUnwrap(Data(base64Encoded:
            "H4sIAAAAAAAC/+3VvwrCMBAG8Mx9ir6AbWL/uXQoKigiOBRxPc2hhVYhTUV9eqOLKIgUbBV6v+VCOMj05XPcBZwmCBJV6azc+ThNRkmasG/iRuj792m8Ts6F9zjf7oUIfMHsE2tBVWpQ5nnWTULYhc4KjLnFSPc0Evia+RdB9Jx/HvHAYzan/DduXWW5HMJmhzM8x/CBdV+f7o+HDejssJ/K+PKWtVUgc1yaZjGr8cARHv0x/8Z57n+tEHsKyyrXv+z/fuj51P/U/6RpjQS+bv55+JJ/8yNE1P9tKCHPJFAOCCGka650V3m6ABQAAA=="))
        let mixta = try XCTUnwrap(Data(base64Encoded:
            "H4sIAAAAAAAC/+3WuwrCMBQG4Mx9ij5BPLGtdelQVLCI4CDiGptUA71IL6I+vbGLVBApWBV6vuWEEMj05w8drPh5LrmQeUG3g+Vs7U/9tU8+CbSRbddTe54AzHqs7/uMOTYj5pl8QVWUPNfXk35izExKlUgPDIL6p5PAt8w/c9xm/sEFxyImYP47t6tULCY8PMiFvHi7N4z6eJCespCXKksD4V1fMvY5F7Hc6GbRR70xZRa+Mf+GNvtfpVGWJ5IeRfTL/h86LmD/Y/+jrnUS+Lb5h9FT/vUPAPv/KwoeK8ExBwgh1Dc3Awy/nwAUAAA="))
        try sesion { raiz in
            let base = "gradle/caches/build-cache-1/"
            func analizar() throws -> Elemento {
                try XCTUnwrap(SesionAndroidTemporal.analizar(raiz.path, procesos: Procesos(), ahora: despues).elemento)
            }
            try escribir(raiz, base + idTransformacion, valida)
            try escribir(raiz, base + String(repeating: "b", count: 32), mixta)
            try escribir(raiz, base + String(repeating: "c", count: 32), valida)
            try escribir(raiz, base + String(repeating: "d", count: 32), Data("informe".utf8))
            try escribir(raiz, base + "gc.properties", Data())
            XCTAssertEqual(try analizar().rutas.count, 1)
            try escribir(raiz, base + "build-cache-1.lock")
            let el = try analizar()
            XCTAssertEqual(Set(el.rutas.map(\.lastPathComponent)), ["gradle-api-8.13.jar", idTransformacion])
            XCTAssertTrue(SesionAndroidTemporal.sigueValido(el, procesos: Procesos(), ahora: despues))
            var corrupta = valida
            corrupta[corrupta.count - 8] ^= 1
            try escribir(raiz, base + idTransformacion, corrupta)
            XCTAssertFalse(SesionAndroidTemporal.sigueValido(el, procesos: Procesos(), ahora: despues))
            XCTAssertEqual(try analizar().rutas.count, 1)
            try escribir(raiz, base + idTransformacion, valida)
            try fm.linkItem(at: raiz.appendingPathComponent(base + idTransformacion), to: raiz.appendingPathComponent("project/copia"))
            XCTAssertEqual(try analizar().rutas.count, 1)
            try fm.removeItem(at: raiz.appendingPathComponent(base + idTransformacion))
            try fm.createSymbolicLink(atPath: raiz.path + "/" + base + idTransformacion, withDestinationPath: raiz.path + "/project/copia")
            XCTAssertEqual(try analizar().rutas.count, 1)
        }
    }
}
