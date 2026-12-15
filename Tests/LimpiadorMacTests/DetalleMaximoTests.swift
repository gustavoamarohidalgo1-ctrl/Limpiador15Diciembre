import Foundation
import XCTest
@testable import LimpiadorMac

final class DetalleMaximoTests: XCTestCase {
    private func elemento(_ ruta: String, categoria: Categoria = .cachesApps) -> Elemento {
        Elemento(nombre: "Candidato", detalle: "", consecuencia: "", rutas: [URL(fileURLWithPath: ruta)],
                 tamanosRutas: [30_000_000], tamano: 30_000_000, categoria: categoria,
                 riesgo: .seguro, seleccionado: true, marcable: true)
    }

    private func lote(_ lista: [Elemento], comprimir: Bool = true) -> LoteMaximo {
        LoteMaximo(plan: .calcular(lista), visibles: lista, indice: nil, bloqueos: [],
                   bloqueoGradle: nil, comprimir: comprimir, incluirOptIn: true, agresivos: true)
    }

    func testSoloSeCuentaLaCompresionDelEntornoPrincipalInclusoEnAgresivo() {
        let principal = Rutas.enHome(".cache/codex-runtimes/codex-primary-runtime").path
        let ruta = principal + "/dependencies"
        var comprimir = elemento(ruta, categoria: .comprimir)
        comprimir.accion = .comprimir(Compresion(raices: [ruta], minDias: 1))
        comprimir.prevision = PrevisionCompresion([.init(ruta: ruta + "/node", ahorro: 7_000_000)], ocupan: 30_000_000)
        let lista = [elemento(Rutas.padre(principal)), elemento(principal), elemento(ruta), comprimir]
        let resultado = lote(lista)
        XCTAssertEqual(resultado.inmediatos.map(\.id), [comprimir.id])
        XCTAssertEqual(resultado.bytesPapelera, 0)
        XCTAssertEqual(resultado.bytesInmediatos, 7_000_000)
        XCTAssertEqual(AreaMaximo.filas(lote: resultado, visibles: lista).first { $0.area == .codex }?.bytes, 7_000_000)
        XCTAssertEqual(lote(lista, comprimir: false).bytesInmediatos, 0)
        XCTAssertFalse(elemento(principal + "-anterior").retiraEntornoPrincipal)
    }

    func testDesgloseRespetaCierresYExclusionesSinSumarCarpetasAnidadas() {
        let cache = elemento("/casa/Library/Caches/BraveSoftware")
        let hijo = elemento(cache.rutaPrincipal.path + "/Brave-Browser/Default")
        var clon = elemento("/X/com.brave.Browser.code_sign_clone/code_sign_clone.X54A3B", categoria: .sistema)
        clon.abiertoAhora = true
        let b = BloqueoDeApp(bundleID: "com.brave.browser", nombre: "Brave", url: nil, elementos: [clon.id])
        let lista = [hijo, cache, clon]
        for cerrar in [true, false] {
            let resultado = LoteMaximo(plan: .calcular(lista, bloqueos: [b]), visibles: lista,
                                       indice: nil, bloqueos: [b], bloqueoGradle: nil, cerrarApps: cerrar)
            let filas = AreaMaximo.filas(lote: resultado, visibles: lista)
            XCTAssertEqual(filas.map(\.area), AreaMaximo.allCases)
            XCTAssertTrue(filas.contains { $0.area == .antigravity })
            XCTAssertTrue(filas.contains { $0.area == .modulos })
            XCTAssertEqual(filas.reduce(Int64(0)) { $0 + $1.bytes }, resultado.bytesInmediatos)
            XCTAssertEqual(filas.first { $0.area == .caches }?.bytes, 30_000_000)
            XCTAssertEqual(filas.first { $0.area == .firmas }?.bytes, cerrar ? 30_000_000 : 0)
        }
    }

    func testCacheTectonicNoSeVuelveASumarSiSeRetiraElContenedor() {
        let cache = "/casa/Library/Caches/TectonicProject.Tectonic"
        var comp = elemento(cache + "/formats", categoria: .comprimir)
        comp.accion = .comprimir(Compresion(raices: [cache + "/formats"], minDias: 1))
        comp.prevision = PrevisionCompresion([.init(ruta: cache + "/formats/latex.fmt", ahorro: 12_000_000)], ocupan: 30_000_000)
        let lista = [comp, elemento(cache, categoria: .desarrollo)]
        let resultado = lote(lista)
        XCTAssertEqual(resultado.bytesInmediatos, 30_000_000)
        XCTAssertEqual(AreaMaximo.filas(lote: resultado, visibles: lista).first { $0.area == .tectonic }?.bytes, 0)
    }

    func testOpenBotSeparaCambiosRecientesYConservaLosLanzadores() throws {
        let fm = FileManager.default
        let base = URL(fileURLWithPath: "/private/tmp/openbot-" + UUID().uuidString)
        defer { try? fm.removeItem(at: base) }
        let modulos = base.appendingPathComponent("node_modules")
        let rutas = ["antiguo", "electron", ".bin"].map { modulos.appendingPathComponent($0) }
        for u in rutas { try fm.createDirectory(at: u, withIntermediateDirectories: true) }
        for n in ["package.json", "bun.lock"] { try Data("{}".utf8).write(to: base.appendingPathComponent(n)) }
        let ahora = Date().addingTimeInterval(3 * 3600)
        try fm.setAttributes([.modificationDate: ahora], ofItemAtPath: rutas[1].path)
        let grupos = Escaner.gruposNode(rutas, modulos: modulos.path, raiz: base.path, indice: Indice(), ahora: ahora)
        XCTAssertEqual(grupos.map { $0.map(\.lastPathComponent) }, [["antiguo"], ["electron", ".bin"]])
        try fm.removeItem(at: base.appendingPathComponent("bun.lock"))
        XCTAssertEqual(Escaner.gruposNode(rutas, modulos: modulos.path, raiz: base.path,
                                          indice: Indice(), ahora: ahora), [rutas])
    }

    func testSoloSeAdmitenGeneracionesDeBraveConEstructuraValida() throws {
        let base = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let dir = base.appendingPathComponent("code_sign_clone.qwA091")
        let contenido = dir.appendingPathComponent("Brave Browser.app.bundle/Contents")
        try FileManager.default.createDirectory(at: contenido, withIntermediateDirectories: true)
        let info = contenido.appendingPathComponent("Info.plist")
        func escribir(_ id: String) throws {
            try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": id], format: .binary, options: 0).write(to: info)
        }
        try escribir("com.brave.Browser")
        XCTAssertTrue(Rutas.validarGeneracionBrave(dir.path))
        XCTAssertFalse(Rutas.esGeneracionBrave(dir.path)) // fuera del árbol de firma
        try escribir("com.ejemplo.otra")
        XCTAssertFalse(Rutas.validarGeneracionBrave(dir.path))
        try escribir("com.brave.Browser")
        try Data().write(to: dir.appendingPathComponent("documento.txt"))
        XCTAssertFalse(Rutas.validarGeneracionBrave(dir.path))
    }
}
