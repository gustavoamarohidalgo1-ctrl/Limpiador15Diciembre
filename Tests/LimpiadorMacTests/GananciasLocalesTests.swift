import Darwin
import Foundation
import XCTest
@testable import LimpiadorMac

final class GananciasLocalesTests: XCTestCase {
    private let fm = FileManager.default
    private let hash = "0123456789abcdef"
    private var luego: Date { Date(timeIntervalSinceNow: 3 * 3600) }
    private var procesos: Procesos {
        var p = Procesos()
        p.abiertos = ArchivosAbiertos.capturar(pids: [], nombres: [:])
        return p
    }

    private func guardar(_ ruta: String, _ datos: Data) throws {
        try fm.createDirectory(atPath: Rutas.padre(ruta), withIntermediateDirectories: true)
        try datos.write(to: URL(fileURLWithPath: ruta))
    }

    private func conPrueba(_ verificar: (String, String, String) throws -> Void) throws {
        let raiz = Rutas.tmp + "/lm-ganancias-" + UUID().uuidString
        let sesion = raiz + GananciasLocales.sesion
        try fm.createDirectory(atPath: raiz, withIntermediateDirectories: false)
        defer { try? fm.removeItem(atPath: raiz) }
        try guardar(raiz + "/package.json", Data(#"{"name":"openbot","devDependencies":{"electron":"45"}}"#.utf8))
        try guardar(raiz + "/bun.lock", Data("{}".utf8))
        try guardar(raiz + "/native/Cargo.toml", Data("[workspace]".utf8))
        try guardar(sesion + "/target/CACHEDIR.TAG", Data("Signature: 8a477f597d28d172789f06886806bc55".utf8))
        try guardar(sesion + "/target/release/.cargo-lock", Data())
        let carpeta = sesion + "/target/release/build/demo-lib/" + hash
        try guardar(carpeta + "/fingerprint/invoked.timestamp", Data())
        let dep = carpeta + "/out/demo_lib-" + hash + ".d"
        try guardar(dep, Data((dep + ": " + sesion + "/cargo/registry/src/demo/src/lib.rs").utf8))
        let biblioteca = carpeta + "/out/libdemo_lib-" + hash + ".rlib"
        try guardar(biblioteca, Data("!<arch>\n".utf8) + Data(repeating: 0x61, count: 8192))
        let cache = sesion + "/tmp/tsx-\(getuid())/123-" + String(repeating: "a", count: 40)
        let mapa: [String: Any] = ["version": 3, "sources": [raiz + "/src/demo.ts"], "mappings": "AAC",
                                   "sourcesContent": [String(repeating: "s", count: 8192)]]
        try guardar(cache, JSONSerialization.data(withJSONObject: ["code": "demo()", "map": mapa, "warnings": []]))
        try verificar(raiz, biblioteca, cache)
    }

    func testSoloIntermediosYTransformacionesVerificadas() throws {
        try conPrueba { raiz, biblioteca, cache in
            let sesion = raiz + GananciasLocales.sesion
            for ruta in [sesion + "/original/src/app.ts", sesion + "/before/demo.js", sesion + "/target/release/final",
                         raiz + "/native/target/release/programa", raiz + "/node_modules/app/index.js",
                         Rutas.padre(cache) + "/db.sqlite", Rutas.padre(cache) + "/123-" + String(repeating: "f", count: 40)] {
                try guardar(ruta, Data(repeating: 0x42, count: 8192))
            }
            let p = procesos
            XCTAssertTrue(GananciasLocales.analizar(raiz, procesos: p).isEmpty)
            let grupos = GananciasLocales.analizar(raiz, procesos: p, ahora: luego)
            XCTAssertEqual(Set(grupos.flatMap { $0.rutas.map(\.path) }), [biblioteca, cache])
            XCTAssertEqual(grupos.count, 2)
            for var grupo in grupos {
                grupo.marcable = true
                XCTAssertTrue(CachesMaximo200.reconoce(grupo))
                XCTAssertTrue(GananciasLocales.vigente(grupo, procesos: p, ahora: luego))
                XCTAssertFalse(CachesMaximo200.permite(grupo, procesos: p, maximo: false))
                XCTAssertFalse(CachesMaximo200.permite(grupo, procesos: p, maximo: true))
            }
        }
    }

    func testNoOfreceProyectoEnUsoNiModificado() throws {
        try conPrueba { raiz, biblioteca, cache in
            var p = procesos
            let grupos = GananciasLocales.analizar(raiz, procesos: p, ahora: luego)
            XCTAssertEqual(grupos.count, 2)
            p.proyectosEnEditores[raiz.lowercased()] = "Editor"
            XCTAssertTrue(GananciasLocales.analizar(raiz, procesos: p, ahora: luego).isEmpty)
            p.proyectosEnEditores = [:]
            p.fiable = false
            XCTAssertTrue(GananciasLocales.analizar(raiz, procesos: p, ahora: luego).isEmpty)
            p.fiable = true
            try guardar(biblioteca, Data(repeating: 0x00, count: 8192))
            try guardar(cache, Data(#"{"code":"personal"}"#.utf8))
            XCTAssertTrue(GananciasLocales.analizar(raiz, procesos: p, ahora: luego).isEmpty)
            for grupo in grupos { XCTAssertFalse(GananciasLocales.vigente(grupo, procesos: p, ahora: luego)) }
        }
    }

    func testNoDuplicaTargetNormalNiSigueEnlaces() throws {
        try conPrueba { raiz, _, cache in
            try guardar(raiz + GananciasLocales.sesion + "/Cargo.toml", Data("[package]".utf8))
            try fm.linkItem(atPath: cache, toPath: raiz + "/archivo-conservado")
            XCTAssertTrue(GananciasLocales.analizar(raiz, procesos: procesos, ahora: luego).isEmpty)
            try fm.removeItem(atPath: cache)
            try fm.createSymbolicLink(atPath: cache, withDestinationPath: raiz + "/archivo-conservado")
            XCTAssertTrue(GananciasLocales.analizar(raiz, procesos: procesos, ahora: luego).isEmpty)
        }
    }
}
