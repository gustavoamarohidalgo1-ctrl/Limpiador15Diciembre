import Foundation
import XCTest
@testable import LimpiadorMac

final class PruebasOpenBotTests: XCTestCase {
    private let fm = FileManager.default
    private var luego: Date { Date(timeIntervalSinceNow: 3 * 3600) }
    private let ensayo = ".openbot-build/rust-backend-04b"
    private let cache = "proc.aBc123/home/Library/Caches/bun/@t@"
    private let huellaDePrueba = "1a3456789bcdef01"

    private func escribir(_ url: URL, _ datos: Data) throws {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try datos.write(to: url)
    }

    private func temporal(_ cuerpo: (URL, URL) throws -> Void) throws {
        let raiz = URL(fileURLWithPath: Rutas.tmp + "/lm-openbot-" + UUID().uuidString)
        try fm.createDirectory(at: raiz, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: raiz) }
        try escribir(raiz.appendingPathComponent("package.json"), Data(#"{"name":"openbot"}"#.utf8))
        try escribir(raiz.appendingPathComponent("bun.lock"), Data("{}".utf8))
        try escribir(raiz.appendingPathComponent("native/Cargo.toml"), Data("[workspace]".utf8))
        try cuerpo(raiz, raiz.appendingPathComponent(ensayo))
    }

    private func pile() -> Data {
        var datos = Data(count: 102 + 8192)
        datos[0] = 28
        datos[4] = 1
        datos[5] = 3
        func entero(_ n: Int, _ valor: UInt64) {
            withUnsafeBytes(of: valor.littleEndian) { datos.replaceSubrange(n..<(n + 8), with: $0) }
        }
        entero(22, UInt64(huellaDePrueba, radix: 16)!.byteSwapped)
        entero(30, 102)
        entero(38, 8192)
        entero(54, UInt64(datos.count))
        entero(78, UInt64(datos.count))
        return datos
    }

    private func grupos(_ raiz: URL) -> [Elemento] {
        PruebasOpenBot.analizar(raiz.path, procesos: Procesos(), ahora: luego)
    }

    func testBunSoloEnMaximoYSinTrabajoActivo() throws {
        try temporal { raiz, prueba in
            let carpeta = prueba.appendingPathComponent(cache)
            try escribir(carpeta.appendingPathComponent(huellaDePrueba + ".pile"), pile())
            XCTAssertTrue(PruebasOpenBot.contienePruebas(raiz.appendingPathComponent(".openbot-build").path))
            XCTAssertTrue(PruebasOpenBot.analizar(raiz.path, procesos: Procesos()).isEmpty)
            var el = try XCTUnwrap(grupos(raiz).first)
            XCTAssertEqual(el.nivel, .maximo)
            XCTAssertEqual(el.rutas.map(\.path), [carpeta.path])
            XCTAssertGreaterThan(el.tamanosRutas.first ?? 0, 0)
            el.marcable = true
            XCTAssertFalse(PruebasOpenBot.permite(el, maximo: false, procesos: Procesos(), ahora: luego))
            XCTAssertTrue(PruebasOpenBot.permite(el, maximo: true, procesos: Procesos(), ahora: luego))
            var procesos = Procesos()
            procesos.proyectosEnEditores[raiz.path.lowercased()] = "Editor"
            XCTAssertTrue(PruebasOpenBot.analizar(raiz.path, procesos: procesos, ahora: luego).isEmpty)
            XCTAssertFalse(PruebasOpenBot.permite(el, maximo: true, procesos: procesos, ahora: luego))
            procesos = Procesos()
            procesos.fiable = false
            XCTAssertFalse(PruebasOpenBot.permite(el, maximo: true, procesos: procesos, ahora: luego))
            try escribir(carpeta.appendingPathComponent("estado.sqlite"), Data())
            XCTAssertTrue(grupos(raiz).isEmpty)
            XCTAssertFalse(PruebasOpenBot.permite(el, maximo: true, procesos: Procesos(), ahora: luego))
        }
    }

    func testCachesDeProveedoresDirectosYWorkSinRetirarLosPerfiles() throws {
        try temporal { raiz, prueba in
            let directas = ["pi", "driver", "claude", "comparison", "events"].map { "\($0).aBC123" }
            let anidadas = ["tools", "notification", "last", "end", "misc"].map { "\($0)/work.abc321" }
            let desconocidas = ["otro.aBC123", "pi.corto", "otro/work.abc321", "tools/otro.abc321", "pi.aBC123/home"]
            func carpeta(_ nombre: String) -> URL {
                prueba.appendingPathComponent("providers/" + nombre + "/Library/Caches/bun/@t@")
            }
            for nombre in directas + anidadas + desconocidas {
                try escribir(carpeta(nombre).appendingPathComponent(huellaDePrueba + ".pile"), pile())
            }
            try escribir(prueba.appendingPathComponent("providers/pi.aBC123/perfil.sqlite"), Data())
            try escribir(prueba.appendingPathComponent(cache + "/" + huellaDePrueba + ".pile"), pile())
            XCTAssertTrue(PruebasOpenBot.analizar(raiz.path, procesos: Procesos()).isEmpty)
            var el = try XCTUnwrap(grupos(raiz).first)
            let esperadas = (directas + anidadas).map { carpeta($0).path } + [prueba.appendingPathComponent(cache).path]
            XCTAssertEqual(el.rutas.map(\.path).sorted(), esperadas.sorted())
            XCTAssertEqual(el.nivel, .maximo)
            XCTAssertEqual(AreaMaximo.identificar(el), .pruebas)
            el.marcable = true
            XCTAssertTrue(PruebasOpenBot.permite(el, maximo: true, procesos: Procesos(), ahora: luego))
            try escribir(carpeta(directas[0]).appendingPathComponent("otro.json"), Data())
            XCTAssertFalse(PruebasOpenBot.permite(el, maximo: true, procesos: Procesos(), ahora: luego))
            XCTAssertEqual(grupos(raiz).first?.rutas.count, esperadas.count - 1)
        }
    }

    func testBunRechazaCabecerasNombresYEnlacesIncorrectos() throws {
        try temporal { raiz, prueba in
            let carpeta = prueba.appendingPathComponent(cache)
            let archivo = carpeta.appendingPathComponent(huellaDePrueba + ".pile")
            var falso = pile()
            falso[54] = 0xff
            try escribir(archivo, falso)
            XCTAssertTrue(grupos(raiz).isEmpty)
            try escribir(archivo, pile())
            let nombreFalso = carpeta.appendingPathComponent("2222222222222222.pile")
            try escribir(nombreFalso, pile())
            XCTAssertTrue(grupos(raiz).isEmpty)
            try fm.removeItem(at: nombreFalso)
            try fm.linkItem(at: archivo, to: raiz.appendingPathComponent("copia"))
            XCTAssertTrue(grupos(raiz).isEmpty)
            try fm.removeItem(at: archivo)
            try fm.createSymbolicLink(at: archivo, withDestinationURL: raiz.appendingPathComponent("copia"))
            XCTAssertTrue(grupos(raiz).isEmpty)
            try fm.removeItem(at: carpeta)
            let destino = raiz.appendingPathComponent("externo")
            try escribir(destino.appendingPathComponent(huellaDePrueba + ".pile"), pile())
            try fm.createSymbolicLink(at: carpeta, withDestinationURL: destino)
            XCTAssertTrue(grupos(raiz).isEmpty)
        }
    }

    func testInformesJSONLimitadosALasRamasDePruebaYAlInventario() throws {
        try temporal { raiz, prueba in
            let datos = Data((" \n[{\"value\":\"" + String(repeating: "x", count: 80_000) + "\"}]").utf8)
            let informe = prueba.appendingPathComponent("agent/nodes.json")
            try escribir(informe, datos)
            let comp = try XCTUnwrap(PruebasOpenBot.compresionInformes(raiz.path, hasta: luego))
            XCTAssertEqual(comp.extensiones, ["json"])
            XCTAssertEqual(comp.minDias, 2.0/24)
            let previo = try XCTUnwrap(Compresor.EstadoArchivo(ruta: informe.path))
            let archivo = PrevisionCompresion.Archivo(ruta: informe.path, ahorro: 65_536, estado: previo)
            var el = Elemento(nombre: "Comprimir " + PruebasOpenBot.informes, detalle: "", consecuencia: "",
                              rutas: comp.raices.map { URL(fileURLWithPath: $0) }, categoria: .comprimir, riesgo: .seguro,
                              marcable: true, accion: .comprimir(comp), enUso: .proyecto(nombre: "OpenBot", raiz: raiz.path),
                              nivel: .maximo, prevision: PrevisionCompresion([archivo], ocupan: previo.ocupa))
            XCTAssertEqual(AreaMaximo.identificar(el), .pruebas)
            XCTAssertTrue(PruebasOpenBot.permite(el, maximo: true, procesos: Procesos(), ahora: luego))
            XCTAssertFalse(PruebasOpenBot.permite(el, maximo: false, procesos: Procesos(), ahora: luego))
            XCTAssertFalse(PruebasOpenBot.permite(el, maximo: true, procesos: Procesos()))
            func acepta(_ rel: String, _ contenido: Data) throws -> Bool {
                let url = prueba.appendingPathComponent(rel)
                try escribir(url, contenido)
                let estado = try XCTUnwrap(Compresor.EstadoArchivo(ruta: url.path))
                return PruebasOpenBot.esInforme(url.path, estado: estado, proyecto: raiz.path, hasta: luego)
            }
            for nombre in ["nodes.json", "domain/fn.json", "ops/informes/datos.json"] {
                XCTAssertTrue(try acepta(nombre, datos))
            }
            for nombre in ["original/a.json", "e2e.ABC123/home/a.json", "providers/pi.aBc123/datos.json",
                           "agent/node_modules/a/datos.json", "agent/.git/p.json", "domain/a.jsonl"] {
                XCTAssertFalse(try acepta(nombre, datos))
            }
            XCTAssertFalse(try acepta("chico.json", Data("{}".utf8)))
            XCTAssertFalse(try acepta("falso.json", Data(repeating: 1, count: 70_000)))
            el.prevision = nil
            XCTAssertFalse(PruebasOpenBot.permite(el, maximo: true, procesos: Procesos(), ahora: luego))
            el.prevision = PrevisionCompresion([archivo], ocupan: previo.ocupa)
            try escribir(informe, datos + Data(" ".utf8))
            XCTAssertFalse(PruebasOpenBot.permite(el, maximo: true, procesos: Procesos(), ahora: luego))
            try fm.removeItem(at: raiz.appendingPathComponent("native/Cargo.toml"))
            XCTAssertNil(PruebasOpenBot.compresionInformes(raiz.path, hasta: luego))
        }
    }

    func testRustSoloIntermediosReconocidosYRevalidacionDelMarcador() throws {
        try temporal { raiz, prueba in
            let fixture = prueba.appendingPathComponent("fixture")
            let marca = fixture.appendingPathComponent("CACHEDIR.TAG")
            let debug = fixture.appendingPathComponent("debug")
            try escribir(debug.appendingPathComponent(".cargo-lock"), Data())
            let paquete = debug.appendingPathComponent("build/modulo/" + huellaDePrueba)
            let salida = paquete.appendingPathComponent("out")
            try escribir(paquete.appendingPathComponent("fingerprint/invoked.timestamp"), Data("x".utf8))
            let dependencia = salida.appendingPathComponent("modulo-" + huellaDePrueba + ".d")
            try escribir(dependencia, Data((dependencia.path + ": src/lib.rs").utf8))
            let intermedio = salida.appendingPathComponent("libmodulo-" + huellaDePrueba + ".rlib")
            let contenido = Data("!<arch>\n".utf8) + Data(repeating: 0x42, count: 8192)
            try escribir(intermedio, contenido)
            try escribir(salida.appendingPathComponent("libmodulo-" + huellaDePrueba + ".rmeta"), contenido)
            try escribir(salida.appendingPathComponent("private.rs"), contenido)
            try escribir(salida.appendingPathComponent("usuarios.db"), contenido)
            try escribir(debug.appendingPathComponent("libopenbot_native.dylib"), contenido)
            let grafo = debug.appendingPathComponent("incremental/demo-11zuzhv7hcs0q/s-hoztn3wnyg-0hz5et9-0yk80ih0b68tcd60nx2s0rrwi/dep-graph.bin")
            try escribir(grafo, Data("RSIC".utf8) + Data(repeating: 9, count: 8192))
            let id = "otra-lib-" + huellaDePrueba
            let biblioteca = debug.appendingPathComponent("deps/libotra_lib-" + huellaDePrueba + ".rlib")
            let dep = debug.appendingPathComponent("deps/otra_lib-" + huellaDePrueba + ".d")
            try escribir(biblioteca, contenido)
            try escribir(dep, Data((dep.path + ": src/lib.rs").utf8))
            try escribir(debug.appendingPathComponent(".fingerprint/" + id + "/invoked.timestamp"), Data())
            try escribir(marca, Data("firma falsa".utf8))
            XCTAssertTrue(grupos(raiz).isEmpty)
            try escribir(marca, Data("Signature: 8a477f597d28d172789f06886806bc55\n".utf8))
            var el = try XCTUnwrap(grupos(raiz).first)
            el.marcable = true
            XCTAssertEqual(Set(el.rutas.map(\.path)), [intermedio.path, grafo.path, biblioteca.path])
            XCTAssertTrue(PruebasOpenBot.permite(el, maximo: true, procesos: Procesos(), ahora: luego))
            var adulterado = el
            adulterado.rutas[0] = fixture
            XCTAssertFalse(PruebasOpenBot.permite(adulterado, maximo: true, procesos: Procesos(), ahora: luego))
            try escribir(dependencia, Data("solo texto".utf8))
            XCTAssertFalse(PruebasOpenBot.permite(el, maximo: true, procesos: Procesos(), ahora: luego))
            try fm.removeItem(at: marca)
            XCTAssertFalse(PruebasOpenBot.permite(el, maximo: true, procesos: Procesos(), ahora: luego))
            XCTAssertTrue(grupos(raiz).isEmpty)
        }
    }
}
