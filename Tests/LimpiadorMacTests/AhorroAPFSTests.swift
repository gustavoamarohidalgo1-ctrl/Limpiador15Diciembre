import Darwin
import Foundation
import XCTest
@testable import LimpiadorMac

final class AhorroAPFSTests: XCTestCase {
    private func ruta(_ ruta: String, _ inodo: UInt64, clon: UInt64 = 1, copias: UInt32 = 2,
                      enlaces: UInt16 = 1, dispositivo: Int32 = 1) -> ReferenciaAPFS {
        ReferenciaAPFS(ruta: ruta, dispositivo: dispositivo, inodo: inodo, enlaces: enlaces,
                       clon: clon, copias: copias, bytes: 4096)
    }

    private func borrar(_ rutas: String...) -> Elemento {
        Elemento(nombre: "Prueba", detalle: "", consecuencia: "",
                 rutas: rutas.map { URL(fileURLWithPath: $0, isDirectory: true) },
                 categoria: .desarrollo, riesgo: .seguro, marcable: true)
    }

    func testClonesPequenosEntreCacheYDependencias() {
        let grupos = GruposAPFS([ruta("/bun/cache/a", 1), ruta("/proyecto/node_modules/a", 2),
                                 ruta("/bun/cache/b", 3, clon: 2), ruta("/proyecto/node_modules/b", 4, clon: 2)])
        let bun = borrar("/bun/cache")
        let proyecto = borrar("/proyecto/node_modules")
        let otro = borrar("/bun/cache.old")
        let plan = grupos.plan([bun, proyecto, otro])
        XCTAssertEqual(plan.adicional([bun]), 0)
        XCTAssertEqual(plan.adicional([otro, proyecto]), 0)
        XCTAssertEqual(plan.adicional([proyecto, bun, proyecto]), 8192)
        XCTAssertEqual(grupos.credito(["/bun/cache"], retenidos: [8192]).cubierto, 0)
    }

    func testConservarUnEnlaceExternoImpideContarElInodo() {
        var st = stat()
        st.st_blocks = 8
        st.st_ino = 7
        st.st_nlink = 2
        let datos = Privado.Info(privado: 4096, clon: 0, copias: 1)
        var refs: [ReferenciaAPFS] = []
        let a = borrar("/cache"), b = borrar("/documentos")
        XCTAssertEqual(ReferenciaAPFS.medir(st, ruta: "/cache/x", info: datos, referencias: &refs), 2048)
        XCTAssertEqual(GruposAPFS(refs).plan([a, b]).adicional([a, b]), 0)
        XCTAssertEqual(ReferenciaAPFS.medir(st, ruta: "/documentos/x", info: datos, referencias: &refs), 2048)
        let grupos = GruposAPFS(refs)
        XCTAssertEqual(grupos.plan([a, b]).adicional([a]), 0)
        XCTAssertEqual(grupos.plan([a, b]).adicional([a, b]), 4096)
        XCTAssertEqual(grupos.credito(["/cache", "/documentos"], retenidos: [2048, 2048]).porRuta, [2048, 2048])
    }

    func testGrupoParcialConEnlacesYClonesEnVolumenesDiferentes() {
        let a = borrar("/a"), b = borrar("/b"), c = borrar("/c")
        let elegidos = [a, b, c]
        let enlaces = [ruta("/a/p", 1, enlaces: 2), ruta("/b/q", 1, enlaces: 2)]
        for adicional in [ruta("/c/r", 2, dispositivo: 2), ruta("/c/r", 2, copias: 3),
                           ruta("/c/r", 2, enlaces: 2), ruta("/c/r", 1)] {
            XCTAssertEqual(GruposAPFS(enlaces + [adicional]).plan(elegidos).adicional(elegidos), 0)
        }
        let plan = GruposAPFS(enlaces + [ruta("/c/r", 2)]).plan(elegidos)
        XCTAssertEqual(plan.adicional([a, c]), 0)
        XCTAssertEqual(plan.adicional(elegidos), 4096)
    }

    func testNoSumarDosVecesCarpetaCompletaYSubcarpetas() {
        let grupos = GruposAPFS([ruta("/raiz/a/p", 1), ruta("/raiz/b/q", 2)])
        let padre = borrar("/raiz"), a = borrar("/raiz/a"), b = borrar("/raiz/b")
        let plan = grupos.plan([padre, a, b])
        XCTAssertEqual(plan.adicional([padre, a, b]), 0)
        XCTAssertEqual(plan.adicional([a, b]), 4096)
        let propio = grupos.credito(["/raiz/a", "/raiz", "/raiz"], retenidos: [4096, 8192, 8192])
        XCTAssertEqual(propio.porRuta, [0, 4096, 0])
        XCTAssertEqual(propio.cubierto, 8192)
    }

    func testDesmarcadoPapeleraYRaizCambiadaNoAportan() {
        let grupos = GruposAPFS([ruta("/a/p", 1), ruta("/b/q", 2)])
        let a = borrar("/a")
        var b = borrar("/b")
        let plan = grupos.plan([a, b])
        b.desmarcadoAMano = true
        XCTAssertEqual(plan.adicional([a, b]), 0)
        b.desmarcadoAMano = false
        b.marcable = false
        XCTAssertEqual(plan.adicional([a, b]), 0)
        b.marcable = true
        b.riesgo = .revisar
        XCTAssertEqual(plan.adicional([a, b]), 0)
        b.riesgo = .seguro
        b.rutas = a.rutas
        XCTAssertEqual(plan.adicional([a, b]), 0)
    }

    func testDatosDesconocidosYComprimidosNoInflanLaPrevision() {
        var st = stat()
        st.st_blocks = 8
        st.st_nlink = 1
        var refs: [ReferenciaAPFS] = []
        XCTAssertEqual(ReferenciaAPFS.medir(st, ruta: "/a", info: nil, referencias: &refs), 4096)
        st.st_flags = UInt32(UF_COMPRESSED)
        let datos = Privado.Info(privado: 0, clon: 15, copias: 2)
        XCTAssertEqual(ReferenciaAPFS.medir(st, ruta: "/a", info: datos, referencias: &refs), 4096)
        XCTAssertTrue(refs.isEmpty)
    }

    func testElLoteRequiereAlMenosUnMegabyteDeAhorroAdicional() {
        var refs: [ReferenciaAPFS] = []
        for i in UInt64(1)...245 {
            refs.append(ruta("/a/\(i)", i, clon: i))
            refs.append(ruta("/b/\(i)", 1000 + i, clon: i))
        }
        var a = borrar("/a")
        a.soloEnConjuntoAPFS = true
        var b = borrar("/b")
        let plan = GruposAPFS(refs).plan([a, b])
        XCTAssertTrue(plan.sinAhorroConjunto([a, b]).isEmpty)
        XCTAssertEqual(plan.sinAhorroConjunto([a]), Set([a.id]))
        let reducida = GruposAPFS(Array(refs.dropLast(2))).plan([a, b])
        XCTAssertEqual(reducida.sinAhorroConjunto([a, b]), Set([a.id]))
        b.desmarcadoAMano = true
        XCTAssertEqual(plan.sinAhorroConjunto([a, b]), Set([a.id]))
    }

    func testNodeExigeBloqueoYNoPermiteMezclarSalidas() throws {
        let raiz = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("prueba-ahorro-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: raiz, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: raiz) }
        try Data("{}".utf8).write(to: raiz.appendingPathComponent("package.json"))
        var el = borrar(raiz.path + "/node_modules")
        el.categoria = .proyectos
        el.enUso = .proyecto(nombre: "Prueba", raiz: raiz.path)
        el.tamano = 2_000_000
        el.liberable = 16_384
        el.cambioAnalizado = Date()
        el.nivel = .maximo
        el.seleccionado = true
        XCTAssertFalse(Evaluador.admiteAhorroConjunto(el, riesgo: .seguro, nuevos: []))
        try Data("{}".utf8).write(to: raiz.appendingPathComponent("bun.lock"))
        XCTAssertTrue(Evaluador.admiteAhorroConjunto(el, riesgo: .seguro, nuevos: []))
        XCTAssertFalse(Evaluador.admiteAhorroConjunto(el, riesgo: .revisar, nuevos: []))
        el.nivel = .normal
        XCTAssertFalse(Evaluador.admiteAhorroConjunto(el, riesgo: .seguro, nuevos: []))
        el.nivel = .maximo
        el.rutas.append(raiz.appendingPathComponent("dist"))
        XCTAssertFalse(Evaluador.admiteAhorroConjunto(el, riesgo: .seguro, nuevos: []))
    }
}
