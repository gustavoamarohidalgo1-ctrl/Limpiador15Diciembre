import Darwin
import Foundation
import XCTest
@testable import LimpiadorMac

final class OptimizacionBunTests: XCTestCase {
    private let fm = FileManager.default

    func testSoloGruposCompletosEnCacheEInstalacion() {
        func ref(_ ruta: String, _ inodo: UInt64, clon: UInt64, n: UInt32 = 2) -> ReferenciaAPFS {
            .init(ruta: ruta, dispositivo: 1, inodo: inodo, enlaces: 1, clon: clon, copias: n, bytes: 65_536)
        }
        let indice = GruposAPFS([
            ref("/cache/a", 1, clon: 1), ref("/npm/a", 2, clon: 1),
            ref("/cache/b", 3, clon: 2, n: 3), ref("/npm/b", 4, clon: 2, n: 3), ref("/otro/b", 5, clon: 2, n: 3),
            ref("/cache/c", 6, clon: 3), ref("/cache/d", 7, clon: 3),
            ref("/npm/e", 8, clon: 4), ref("/npm/f", 9, clon: 4)
        ])
        XCTAssertEqual(indice.clonesDeBun(["/cache","/npm"]).map(\.rutas), [["/cache/a","/npm/a"]])
        XCTAssertEqual(indice.clonesDeBun(["/cache","/npm","/otro"]).count, 2)
        XCTAssertTrue(indice.clonesDeBun(["/cache","/npm-old"]).isEmpty)
    }

    func testParchesConAmbitoYSeparadores() {
        let cache = "/cache"
        let nombre = "@lib/paquete@1.2.0@@@1"
        XCTAssertEqual(OptimizacionBun.sinParche(cache + "/" + nombre + "_patch_hash=220de/a.js", cache: cache),
                       cache + "/" + nombre + "/a.js")
        for p in ["/cache.old/a@1@@@1_patch_hash=a/a", "/cache/a@1@@@1_patch_hash=no/a",
                  "/cache/a@1@@@1/otro@1@@@1_patch_hash=a/a", "/cache/a@1@@@1_patch_hash=a/../b"] {
            XCTAssertNil(OptimizacionBun.sinParche(p, cache: cache))
        }
    }

    private func entorno(_ comprobar: (String, String, String, String, String) throws -> Void) throws {
        let raiz = Rutas.enHome("lm-bun-test-" + UUID().uuidString).path
        try fm.createDirectory(atPath: raiz, withIntermediateDirectories: false)
        defer { try? fm.removeItem(atPath: raiz) }
        let cache = raiz + "/.bun/install/cache", modulos = raiz + "/proyecto/node_modules"
        let original = cache + "/ejemplo@1.0.0@@@1"
        let variante = original + "_patch_hash=dcc8"
        let instalado = modulos + "/ejemplo"
        for dir in [original, variante, instalado] {
            try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        }
        for nombre in ["package.json", "bun.lock"] {
            try Data("{}".utf8).write(to: URL(fileURLWithPath: raiz + "/proyecto/" + nombre))
        }
        let archivo = "/index.js"
        let datos = Data(repeating: 0x62, count: 1_048_576)
        for d in [original, variante] { try datos.write(to: URL(fileURLWithPath: d + archivo)) }
        XCTAssertEqual(clonefile(variante + archivo, instalado + archivo, UInt32(CLONE_NOFOLLOW)), 0)
        try comprobar(cache, modulos, variante + archivo, instalado + archivo, original + archivo)
    }

    private func analizar(_ cache: String, _ modulos: String, _ a: String, _ b: String,
                          procesos: Procesos = Procesos(), hora: Date = Date(timeIntervalSinceNow: 10_800)) -> Elemento? {
        OptimizacionBun.analizar(raices: [cache, modulos], grupos: [([a,b], 1_048_576)], privados: [],
                                 procesos: procesos, ahora: hora)
    }

    func testContabilizaSoloUnClonYUnaCopiaPrivadaYRespetaLaEleccion() throws {
        try entorno { cache, modulos, a, b, original in
            XCTAssertNil(analizar(cache, modulos, a, b, hora: Date()))
            var el = try XCTUnwrap(analizar(cache, modulos, a, b))
            let plan = try XCTUnwrap(el.planBun)
            let prevision = try XCTUnwrap(el.prevision)
            XCTAssertEqual(prevision.archivos.map(\.ruta), [a, original])
            XCTAssertEqual(prevision.ocupan, 2_097_152)
            el.marcable = true
            el.tamano = prevision.ahorro
            XCTAssertFalse(OptimizacionBun.permite(el, maximo: false, procesos: Procesos()))
            XCTAssertTrue(OptimizacionBun.permite(el, maximo: true, procesos: Procesos()))
            XCTAssertTrue(OptimizacionBun.conflicto(plan, borradas: [Rutas.padre(cache)]))
            XCTAssertTrue(OptimizacionBun.conflicto(plan, borradas: [b]))
            XCTAssertFalse(OptimizacionBun.conflicto(plan, borradas: [cache + ".otro"]))
            let borrar = Elemento(nombre: "Caché", detalle: "", consecuencia: "",
                                  rutas: [URL(fileURLWithPath: cache)], tamano: 3_000_000,
                                  categoria: .desarrollo, riesgo: .seguro, seleccionado: true, marcable: true)
            func lote(_ conservar: Bool) -> LoteMaximo {
                LoteMaximo(plan: PlanMaximo(regenera: [borrar], sinBorrar: [el]), visibles: [el, borrar],
                           indice: nil, bloqueos: [], bloqueoGradle: nil, conservarBun: conservar)
            }
            XCTAssertEqual(lote(true).usuario.map(\.id), [el.id])
            XCTAssertEqual(lote(false).usuario.map(\.id), [borrar.id])
            XCTAssertEqual(lote(true).bytesInmediatos, prevision.ahorro)
            XCTAssertEqual(Compresor.comprimir(plan.compresion, prevision: nil).comprimidos, 0)
            XCTAssertTrue(Compresor.comprimir(plan.compresion, cancelado: { true }, prevision: prevision).detenido)
            XCTAssertEqual(Compresor.comprimir(plan.compresion, omitirArboles: [b], prevision: prevision).comprimidos, 0)
            try Data("otro".utf8).write(to: URL(fileURLWithPath: Rutas.padre(modulos) + "/bun.lock"))
            XCTAssertFalse(OptimizacionBun.permite(el, maximo: true, procesos: Procesos()))
        }
    }

    func testEjecutaUnGrupoSinModificarElContenidoNiLasDiferenciasDelParche() throws {
        try entorno { cache, modulos, a, b, original in
            let distinto = Data(repeating: 0x63, count: 1_048_576)
            try distinto.write(to: URL(fileURLWithPath: original))
            let el = try XCTUnwrap(analizar(cache, modulos, a, b))
            let plan = try XCTUnwrap(el.planBun)
            let resultado = Compresor.comprimir(plan.compresion, prevision: plan.prevision)
            XCTAssertTrue(resultado.fallos.isEmpty)
            XCTAssertEqual(resultado.comprimidos, 1)
            XCTAssertTrue(resultado.ahorro > 0 && resultado.ahorro < 1_048_576)
            let esperado = Data(repeating: 0x62, count: 1_048_576)
            for ruta in [a, b] {
                let despues = try Data(contentsOf: URL(fileURLWithPath: ruta))
                XCTAssertEqual(despues, esperado)
            }
            let conservado = try Data(contentsOf: URL(fileURLWithPath: original))
            XCTAssertEqual(conservado, distinto)
            XCTAssertEqual(Compresor.comprimir(plan.compresion, prevision: plan.prevision).comprimidos, 0)
        }
    }

    func testMaximoAutomaticoComparaLasAlternativasSinSumarlas() throws {
        try entorno { cache, modulos, a, b, _ in
            var optimizar = try XCTUnwrap(analizar(cache, modulos, a, b))
            let previsto = try XCTUnwrap(optimizar.prevision).ahorro
            optimizar.tamano = previsto
            optimizar.marcable = true
            optimizar.seleccionado = false
            func lote(_ ahorro: Int64, comprimir: Bool = true, conservar: Bool = false) -> LoteMaximo {
                let borrar = Elemento(nombre: "Paquete", detalle: "", consecuencia: "",
                                      rutas: [URL(fileURLWithPath: Rutas.padre(b))],
                                      tamanosRutas: [ahorro], tamano: ahorro,
                                      categoria: .proyectos, riesgo: .seguro, marcable: true, nivel: .maximo)
                let lista = [optimizar, borrar]
                return LoteMaximo(plan: .calcular(lista), visibles: lista, indice: nil,
                                  bloqueos: [], bloqueoGradle: nil, comprimir: comprimir, conservarBun: conservar)
            }
            XCTAssertEqual(lote(previsto - 1).usuario.map(\.id), [optimizar.id])
            XCTAssertEqual(lote(previsto - 1).bytesInmediatos, previsto)
            XCTAssertEqual(lote(previsto + 1).bytesInmediatos, previsto + 1)
            XCTAssertEqual(lote(previsto + 1, conservar: true).bytesInmediatos, previsto)
            XCTAssertTrue(lote(previsto + 1, comprimir: false, conservar: true).usuario.isEmpty)
            XCTAssertEqual(lote(previsto - 1, comprimir: false).bytesInmediatos, previsto - 1)
        }
    }

    func testDescartaTercerasReferenciasParchesDistintosActividadYEnlaces() throws {
        try entorno { cache, modulos, a, b, original in
            var p = Procesos()
            p.proyectosEnEditores[Rutas.padre(modulos).lowercased()] = "Editor"
            XCTAssertNil(analizar(cache, modulos, a, b, procesos: p))
            try Data(repeating: 0x63, count: 1_048_576).write(to: URL(fileURLWithPath: original))
            XCTAssertEqual(analizar(cache, modulos, a, b)?.prevision?.archivos.count, 1)
            let externo = cache + "/externo"
            XCTAssertEqual(clonefile(a, externo, UInt32(CLONE_NOFOLLOW)), 0)
            XCTAssertNil(analizar(cache, modulos, a, b))
            try fm.removeItem(atPath: externo)
            try fm.moveItem(atPath: b, toPath: externo)
            try fm.createSymbolicLink(atPath: b, withDestinationPath: externo)
            XCTAssertNil(analizar(cache, modulos, a, b))
        }
    }
}
