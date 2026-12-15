import Foundation
import XCTest
@testable import LimpiadorMac

final class ProyectosMaximoTests: XCTestCase {
    let fm = FileManager.default
    let raiz = URL(fileURLWithPath: "/private/tmp/lm-proyectos-\(UUID().uuidString)", isDirectory: true)

    override func setUpWithError() throws {
        try fm.createDirectory(at: raiz, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws { try fm.removeItem(at: raiz) }

    @discardableResult private func crear(_ relativa: String, _ datos: Data = Data("{}".utf8)) throws -> URL {
        let u = raiz.appendingPathComponent(relativa)
        try fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try datos.write(to: u)
        return u
    }

    private func envejecer(_ ruta: URL, horas: Double = 3) throws {
        let anterior = Date().addingTimeInterval(-horas * 3600)
        let entradas = try XCTUnwrap(fm.enumerator(at: ruta, includingPropertiesForKeys: nil))
        for case let u as URL in entradas {
            try fm.setAttributes([.modificationDate: anterior], ofItemAtPath: u.path)
        }
        try fm.setAttributes([.modificationDate: anterior], ofItemAtPath: ruta.path)
    }

    private func prepararNode() throws -> URL {
        try crear("package.json", Data(#"{"dependencies":{"modulo":"^1.0.0","@grupo/paquete":"1.0.0"}}"#.utf8))
        try crear("bun.lock", Data(#"{"packages":{"modulo":["modulo@1.0.0"],"@grupo/paquete":["@grupo/paquete@1.0.0"],}}"#.utf8))
        let modulos = raiz.appendingPathComponent("node_modules")
        try crear("node_modules/modulo/package.json", Data(#"{"name":"modulo","version":"1.0.0"}"#.utf8))
        try crear("node_modules/modulo/lib.js", Data(repeating: 77, count: 2_000_000))
        try crear("node_modules/@grupo/paquete/package.json", Data(#"{"name":"@grupo/paquete","version":"1.0.0"}"#.utf8))
        try crear("node_modules/propio/package.json", Data(#"{"name":"propio","version":"1.0.0"}"#.utf8))
        try envejecer(modulos)
        try crear("node_modules/.vite/deps/cache.js")
        try crear("node_modules/.vite-temp/prueba.txt")
        try crear("node_modules/informe.pdf")
        return modulos
    }

    private func dependencias(_ modulos: URL, _ c: Contexto, inactivo: Bool = false,
                              perdidos: [String] = [], enGit: [String] = []) -> Elemento {
        let rutas = Escaner.partesNode(modulos).dependencias
        let a = Artefacto(ruta: modulos.path, tipo: .node)
        var el = Escaner().restoDelProyecto("Web", raiz: raiz.path, rutas, [a],
                     actividad: Date(), inactivo: inactivo, conSalidas: false, perdidos: perdidos, enGit: enGit, c)
        el.tamano = el.tamanosRutas.reduce(0, +)
        Evaluador.evaluar(&el, c)
        return el
    }

    private func contexto(_ p: Procesos = Procesos()) -> Contexto {
        Contexto(indice: Indice(), apps: AppsInstaladas(), procesos: p, accesoTotal: false)
    }

    func testViteRecienteYEdicionDelCodigoNoAplazanPaquetesQuietos() throws {
        let modulos = try prepararNode()
        let partes = Escaner.partesNode(modulos)
        XCTAssertEqual(Set(partes.dependencias.map(\.lastPathComponent)), ["modulo", "@grupo"])
        XCTAssertEqual(partes.caches.map(\.lastPathComponent), [".vite"])
        let el = dependencias(modulos, contexto())
        XCTAssertTrue(el.motivos.contains { $0.etiqueta == "Proyecto activo" })
        XCTAssertFalse(el.motivos.contains { $0.etiqueta == "Compilado hace poco" })
        XCTAssertEqual(el.nivel, .maximo)
        XCTAssertTrue(Escaner.conservaRequisitosProyecto(el))
        XCTAssertTrue(Evaluador.admiteAhorroConjunto(el, riesgo: .seguro, nuevos: []))
        XCTAssertEqual(PlanMaximo.calcular([el]).cuesta.map(\.id), [el.id])
        try fm.removeItem(at: raiz.appendingPathComponent("bun.lock"))
        XCTAssertFalse(Escaner.conservaRequisitosProyecto(el))
        XCTAssertFalse(dependencias(modulos, contexto(), inactivo: true).marcable)
    }

    func testRetiradaEnDirectorioDePruebaConservaTrabajoYCacheReciente() throws {
        let modulos = try prepararNode()
        let el = dependencias(modulos, contexto())
        let plan = PlanMaximo.calcular([el])
        let lote = LoteMaximo(plan: plan, visibles: [el], indice: nil, bloqueos: [], bloqueoGradle: nil)
        XCTAssertEqual(lote.usuario.map(\.id), [el.id])
        for candidato in lote.usuario {
            XCTAssertTrue(Escaner.conservaRequisitosProyecto(candidato))
            for url in candidato.rutas {
                guard url.deletingLastPathComponent().path == modulos.path else {
                    XCTFail("Fuera del área de prueba")
                    return
                }
                let operacion = try BorradoVerificado(url, analizado: candidato.creadoParaAnalisis)
                try operacion.ejecutar(copias: [:], cancelado: { false }, sigueLibre: { true })
            }
        }
        XCTAssertFalse(fm.fileExists(atPath: modulos.path + "/modulo/lib.js"))
        for ruta in ["propio/package.json", ".vite/deps/cache.js", ".vite-temp/prueba.txt", "informe.pdf"] {
            XCTAssertTrue(fm.fileExists(atPath: modulos.path + "/" + ruta), ruta)
        }
        XCTAssertTrue(fm.fileExists(atPath: raiz.path + "/bun.lock"))
        XCTAssertTrue(fm.fileExists(atPath: raiz.path + "/package.json"))
    }

    func testCambioRealEnDependenciasEsperaDosHoras() throws {
        let modulos = try prepararNode(), c = contexto()
        try crear("node_modules/modulo/nuevo.js")
        let el = dependencias(modulos, c)
        XCTAssertFalse(el.marcable)
        XCTAssertTrue(el.motivos.contains { $0.etiqueta == "Compilado hace poco" })
        XCTAssertTrue(c.indice.notas.contains { $0.titulo.hasPrefix("En espera · ") })
        try envejecer(modulos, horas: 1.75)
        XCTAssertFalse(dependencias(modulos, contexto()).marcable)
    }

    func testEditorAbiertoDatosUnicosOGitBloqueanMaximo() throws {
        let modulos = try prepararNode()
        var p = Procesos()
        p.proyectosEnEditores[raiz.path.lowercased()] = "Editor"
        let el = dependencias(modulos, contexto(p))
        XCTAssertTrue(el.abiertoAhora)
        XCTAssertTrue(PlanMaximo.calcular([el]).cuesta.isEmpty)
        XCTAssertFalse(dependencias(modulos, contexto(), perdidos: ["copia.db"]).marcable)
        XCTAssertFalse(dependencias(modulos, contexto(), enGit: ["archivo.js"]).marcable)
    }

    func testNoAceptarBloqueoVacioEnlazadoOSustituido() throws {
        let modulos = try prepararNode()
        let el = dependencias(modulos, contexto())
        let bloqueo = try crear("bun.lock", Data("otro".utf8))
        XCTAssertFalse(Escaner.conservaRequisitosProyecto(el))
        try crear("bun.lock", Data())
        XCTAssertFalse(dependencias(modulos, contexto()).marcable)
        try fm.removeItem(at: bloqueo)
        try fm.createSymbolicLink(at: bloqueo, withDestinationURL: raiz.appendingPathComponent("package.json"))
        XCTAssertFalse(dependencias(modulos, contexto()).marcable)
    }

    func testIntermediosRustDistinguenPaquetesSinMezclarPerfilesNiVite() throws {
        try crear("Cargo.toml")
        try crear("target/.rustc_info.json")
        let candado = try crear("target/debug/.cargo-lock", Data())
        let build = raiz.appendingPathComponent("target/debug/build")
        let inc = raiz.appendingPathComponent("target/debug/incremental")
        try crear("target/debug/build/anterior/0123456789abcdef/lib.rmeta")
        try crear("target/debug/build/antiguo-1234567890abcdef/output")
        try crear("target/debug/build/mi-backup/1234567890abcdef/output")
        try crear("target/debug/incremental/crate-a1b2c3d4e5f6g/query-cache.bin")
        try envejecer(raiz)
        try crear("target/debug/build/actual/1234567890abcdef/lib.rmeta")
        try crear("target/debug/build/usuario/nota.txt")
        try crear("target/debug/incremental/nuevo-b1b2c3d4e5f6g/dep-graph.bin")
        let vite = try crear("node_modules/.vite/cache").deletingLastPathComponent()
        let grupos = Escaner.intermediosPorActividad([build, inc, vite], indice: Indice())
        XCTAssertEqual(grupos.otros.map(\.path), [vite.path])
        XCTAssertEqual(Set(grupos.rust.map(\.lastPathComponent)), ["anterior", "antiguo-1234567890abcdef", "crate-a1b2c3d4e5f6g"])
        XCTAssertEqual(Set(grupos.recientes.map(\.lastPathComponent)), ["actual", "nuevo-b1b2c3d4e5f6g"])
        let el = Elemento(nombre: "Compilación", detalle: "", consecuencia: "", rutas: grupos.rust,
                         categoria: .proyectos, riesgo: .seguro, marcable: true, enUso: .proyecto(nombre: "Rust", raiz: raiz.path))
        XCTAssertTrue(Escaner.conservaRequisitosProyecto(el))
        try fm.removeItem(at: candado)
        XCTAssertFalse(Escaner.conservaRequisitosProyecto(el))
        XCTAssertTrue(Escaner.intermediosPorActividad([build, inc], indice: Indice()).rust.isEmpty)
    }
}
