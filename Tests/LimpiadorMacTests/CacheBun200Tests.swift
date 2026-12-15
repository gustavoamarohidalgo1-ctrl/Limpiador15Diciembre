import Darwin
import Foundation
import XCTest
@testable import LimpiadorMac

final class CacheBun200Tests: XCTestCase {
    private let fm = FileManager.default
    private let paquete = "@grupo/ejemplo@1.2.3@@@1"
    private let raizCache = ".openbot-build/rust-next/bun-cache"

    private func entorno(_ cuerpo: (String, String, String) throws -> Void) throws {
        let raiz = Rutas.enHome("lm-bun-local-" + UUID().uuidString).path
        try fm.createDirectory(atPath: raiz, withIntermediateDirectories: false)
        defer { try? fm.removeItem(atPath: raiz) }
        let cache = raiz + "/" + raizCache
        let instalado = raiz + "/node_modules/@grupo/ejemplo"
        for dir in [instalado, cache + "/" + paquete, cache + "/@grupo/ejemplo"] {
            try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        }
        for p in ["package.json", "bun.lock"] {
            try Data("{}".utf8).write(to: URL(fileURLWithPath: raiz + "/" + p))
        }
        let manifiesto = Data(#"{"name":"@grupo/ejemplo","version":"1.2.3"}"#.utf8)
        try manifiesto.write(to: URL(fileURLWithPath: cache + "/" + paquete + "/package.json"))
        try fm.createSymbolicLink(atPath: cache + "/@grupo/ejemplo/1.2.3", withDestinationPath: cache + "/" + paquete)
        let original = cache + "/" + paquete + "/datos.js"
        try Data(repeating: 0x3a, count: 1_048_576).write(to: URL(fileURLWithPath: original))
        XCTAssertEqual(clonefile(original, instalado + "/datos.js", UInt32(CLONE_NOFOLLOW)), 0)
        try Data(repeating: 0x73, count: 1_048_576).write(to: URL(fileURLWithPath: cache + "/1234abcd.npm"))
        try cuerpo(raiz, cache, instalado)
    }

    private func detectar(_ ruta: String, sensibles: [String] = []) -> Elemento? {
        var el = CacheBun.elemento(ruta, modulos: [], sensibles: sensibles, bytes: 2_097_152,
                                   ultimo: Int(Date().timeIntervalSince1970))
        el?.marcable = true
        el?.seleccionado = false
        el?.tamano = 2_097_152
        el?.tamanosRutas = [2_097_152]
        el?.liberable = 1_048_576
        el?.liberablesRutas = [1_048_576]
        return el
    }

    func testMaximoConservaInstalacionYCuentaSoloElAhorroPrivado() throws {
        try entorno { raiz, cache, instalado in
            XCTAssertTrue(CacheBun.contieneCache(raiz + "/.openbot-build"))
            let el = try XCTUnwrap(detectar(cache))
            XCTAssertEqual(el.nivel, .maximo)
            XCTAssertTrue(CacheBun.reconoce(el))
            XCTAssertFalse(el.retiraDependenciasNode)
            XCTAssertFalse(CacheBun.permite(el, maximo: false, procesos: Procesos()))
            XCTAssertTrue(CacheBun.permite(el, maximo: true, procesos: Procesos()))
            let modulos = Elemento(nombre: "Paquete", detalle: "", consecuencia: "",
                                    rutas: [URL(fileURLWithPath: instalado)], tamano: 1_000_000,
                                    categoria: .proyectos, riesgo: .seguro, marcable: true, nivel: .maximo)
            XCTAssertTrue(modulos.retiraDependenciasNode)
            let lista = [modulos, el]
            let lote = LoteMaximo(plan: .calcular(lista), visibles: lista, indice: nil, bloqueos: [],
                                  bloqueoGradle: nil, conservarInstalaciones: true)
            XCTAssertEqual(lote.usuario.map(\.id), [el.id])
            XCTAssertEqual(lote.bytesInmediatos, 1_048_576)
            let borrado = try BorradoVerificado(el.rutaPrincipal, analizado: el.creadoParaAnalisis)
            try borrado.ejecutar(copias: [:], cancelado: { false }, sigueLibre: { true })
            XCTAssertFalse(fm.fileExists(atPath: cache))
            XCTAssertTrue(fm.fileExists(atPath: raiz + "/bun.lock"))
            let datos = try Data(contentsOf: URL(fileURLWithPath: instalado + "/datos.js"))
            XCTAssertEqual(datos, Data(repeating: 0x3a, count: 1_048_576))
        }
    }

    func testVuelveAComprobarBunProyectoEnlacesYMarcadores() throws {
        try entorno { raiz, cache, instalado in
            let el = try XCTUnwrap(detectar(cache))
            var procesos = Procesos()
            procesos.fiable = false
            XCTAssertFalse(CacheBun.permite(el, maximo: true, procesos: procesos))
            procesos.fiable = true
            procesos.proyectosEnEditores[raiz.lowercased()] = "IDE"
            XCTAssertFalse(CacheBun.permite(el, maximo: true, procesos: procesos))
            var bun = Procesos(), apps: [String: Procesos.InfoApp] = [:]
            bun.programas = [.init(pid: 342, ruta: "/bin/bun", apps: &apps)]
            XCTAssertFalse(CacheBun.permite(el, maximo: true, procesos: bun))
            let enlace = instalado + "/enlace"
            try fm.createSymbolicLink(atPath: enlace, withDestinationPath: "../../../" + raizCache + "/" + paquete)
            XCTAssertNil(detectar(cache))
            XCTAssertFalse(CacheBun.permite(el, maximo: true, procesos: Procesos()))
            try fm.removeItem(atPath: enlace)
            try Data("nuevo".utf8).write(to: URL(fileURLWithPath: raiz + "/bun.lock"))
            XCTAssertFalse(CacheBun.permite(el, maximo: true, procesos: Procesos()))
            try fm.removeItem(atPath: raiz + "/bun.lock")
            XCTAssertNil(detectar(cache))
        }
    }

    func testLimpiadorEjecutaElMismoLoteQueMuestraLaHoja() throws {
        try entorno { raiz, cache, instalado in
            let el = try XCTUnwrap(detectar(cache))
            let paquete = Elemento(nombre: "Dependencias", detalle: "", consecuencia: "",
                                    rutas: [URL(fileURLWithPath: raiz + "/node_modules")], tamano: 1_048_576,
                                    categoria: .proyectos, riesgo: .seguro, marcable: true, nivel: .maximo)
            let lista = [el, paquete]
            let lote = LoteMaximo(plan: .calcular(lista), visibles: lista, indice: nil, bloqueos: [],
                                  bloqueoGradle: nil, conservarInstalaciones: true)
            let anterior = Historial.registroActivo
            Historial.registroActivo = false
            defer { Historial.registroActivo = anterior }
            let res = Limpiador.limpiar(lote.usuario, modo: .definitivo, maximo: true,
                                        progreso: { _, _ in }, capturar: { Procesos() })
            XCTAssertEqual(res.elementosLimpiados, 1, "\(res.omitidos) \(res.errores)")
            XCTAssertFalse(fm.fileExists(atPath: cache))
            XCTAssertTrue(fm.fileExists(atPath: instalado + "/datos.js"))
            XCTAssertTrue(fm.fileExists(atPath: raiz + "/bun.lock"))
        }
    }

    func testMuestrasDeCertificadosExigenUnaCopiaIdenticaInstalada() throws {
        try entorno { _, cache, instalado in
            let muestra = cache + "/" + paquete + "/test.pem"
            let copia = instalado + "/test.pem"
            let datos = Data("fixture".utf8)
            try datos.write(to: URL(fileURLWithPath: muestra))
            XCTAssertNil(detectar(cache, sensibles: [muestra]))
            try datos.write(to: URL(fileURLWithPath: copia))
            let el = try XCTUnwrap(detectar(cache, sensibles: [muestra]))
            XCTAssertTrue(CacheBun.permite(el, maximo: true, procesos: Procesos()))
            XCTAssertEqual(el.copiasExigidas.map(\.ruta), [copia])
            try Data("cambio".utf8).write(to: URL(fileURLWithPath: copia))
            XCTAssertFalse(CacheBun.permite(el, maximo: true, procesos: Procesos()))
        }
    }

    func testRechazaContenedoresAmbiguosYSeleccionSustituida() throws {
        try entorno { raiz, cache, instalado in
            var el = try XCTUnwrap(detectar(cache))
            el.rutas = [URL(fileURLWithPath: instalado)]
            XCTAssertFalse(CacheBun.permite(el, maximo: true, procesos: Procesos()))
            XCTAssertFalse(CacheBun.esRuta(raiz + "/bun-cache"))
            XCTAssertFalse(CacheBun.esRuta(instalado + "/" + raizCache))
            XCTAssertFalse(CacheBun.esRuta(cache + "-copia"))
            try Data("datos".utf8).write(to: URL(fileURLWithPath: cache + "/personal.txt"))
            XCTAssertNil(detectar(cache))
            try fm.moveItem(atPath: cache, toPath: raiz + "/otra")
            try fm.createSymbolicLink(atPath: cache, withDestinationPath: raiz + "/otra")
            XCTAssertNil(detectar(cache))
        }
    }
}
