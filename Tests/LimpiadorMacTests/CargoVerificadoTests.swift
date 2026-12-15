import Foundation
import XCTest
@testable import LimpiadorMac

final class CargoVerificadoTests: XCTestCase {
    let fm = FileManager.default
    let base = URL(fileURLWithPath: "/private/tmp/lm-cargo-\(UUID().uuidString)", isDirectory: true)
    let id = "prueba-1.2.3"
    let indice = "index.crates.io-1949cf8c6b5b557f"
    let huellaDePrueba = "26a1715a963fe07c72c522371924d80bbe6e3ae6c6335203f294b515a5fdf5e8"
    // gzip de un tar GNU sintético. Solo Cargo.toml y src/lib.rs, con los contenidos de setUp.
    let archivo = "H4sIAAAAAAAC/+3TsQ6CMBRA0c58RcOkg0AR2Jz8DONQCCIRKSngYvx3gUWjqyFR71le89a+29g+T/VKeaG39rfaFsbrzLkSnxQMkiia5uB1BkEcPd7jXqk4VkIGYgZ922krpfhTu0ZnJ13ke6fW51xupNtMF+E6l9y2panH1XQdriPwc5rn/lub+VWZeradt/9QvfWvEvqf5f/7VB5qeTSVXizl9UbkAAAAAAAAAAAAAAAA3+UOlSaTOgAoAAA="
    var registro: URL { base.appendingPathComponent(".cargo/registry") }
    var carpeta: URL { registro.appendingPathComponent("src/\(indice)/\(id)") }
    var paquete: URL { registro.appendingPathComponent("cache/\(indice)/\(id).crate") }
    var bloqueo: URL { base.appendingPathComponent("Cargo.lock") }
    var despues: Date { Date(timeIntervalSinceNow: 3 * 3600) }

    override func setUpWithError() throws {
        try fm.createDirectory(at: carpeta.appendingPathComponent("src"), withIntermediateDirectories: true)
        try fm.createDirectory(at: paquete.deletingLastPathComponent(), withIntermediateDirectories: true)
        try XCTUnwrap(Data(base64Encoded: archivo)).write(to: paquete)
        let manifiesto = Data("[package]\nname = \"prueba\"\nversion = \"1.2.3\"\n".utf8)
        try manifiesto.write(to: carpeta.appendingPathComponent("Cargo.toml"))
        try manifiesto.write(to: base.appendingPathComponent("Cargo.toml"))
        try Data("pub fn hola() {}\n".utf8).write(to: carpeta.appendingPathComponent("src/lib.rs"))
        try Data(#"{"v":1}"#.utf8).write(to: carpeta.appendingPathComponent(".cargo-ok"))
        let texto = """
        version = 4

        [[package]]
        name = "prueba"
        version = "1.2.3"
        source = "registry+https://github.com/rust-lang/crates.io-index"
        checksum = "\(huellaDePrueba)"
        """
        try Data(texto.utf8).write(to: bloqueo)
    }

    override func tearDownWithError() throws { try fm.removeItem(at: base) }

    private func candidatos(_ p: Procesos = Procesos()) -> [Elemento] {
        CargoVerificado.candidatos(registro: registro, proyectos: [base.path], procesos: p, ahora: despues)
    }

    func testCargoSoloFuentesComprobadasEnMaximo() throws {
        let e = try XCTUnwrap(candidatos().first)
        XCTAssertEqual(e.nivel, .maximo)
        XCTAssertEqual(e.rutas.map(\.path), [carpeta.path])
        XCTAssertEqual(e.categoria, .desarrollo)
        XCTAssertEqual(Set(e.copiasExigidas.map(\.ruta)), [paquete.path, bloqueo.path])
        XCTAssertTrue(e.copiasExigidas.allSatisfy(\.sigueIgual))
        XCTAssertFalse(CargoVerificado.permite(e, maximo: false, procesos: Procesos()))
        XCTAssertTrue(CargoVerificado.candidatos(registro: registro, proyectos: [base.path], procesos: Procesos()).isEmpty)
        try Data("cambio".utf8).write(to: paquete)
        XCTAssertFalse(e.copiasExigidas.allSatisfy(\.sigueIgual))
        XCTAssertTrue(candidatos().isEmpty)
    }

    func testCargoFuenteEditadaExtraOEnlaceSeConservan() throws {
        let extra = carpeta.appendingPathComponent("extras")
        try Data([1]).write(to: extra)
        XCTAssertTrue(candidatos().isEmpty)
        try fm.removeItem(at: extra)
        try fm.createSymbolicLink(at: extra, withDestinationURL: bloqueo)
        XCTAssertTrue(candidatos().isEmpty)
        try fm.removeItem(at: extra)
        let archivo = carpeta.appendingPathComponent("src/lib.rs")
        try Data("pub fn otro() {}\n".utf8).write(to: archivo)
        XCTAssertTrue(candidatos().isEmpty)
    }

    func testCargoSinBloqueoPublicoOConEditorAbiertoSeConserva() throws {
        var p = Procesos()
        p.proyectosEnEditores[base.path.lowercased()] = "Editor"
        XCTAssertTrue(candidatos(p).isEmpty)
        var incierto = Procesos()
        incierto.fiable = false
        XCTAssertTrue(candidatos(incierto).isEmpty)
        let cadena = try String(contentsOf: bloqueo, encoding: .utf8)
        let privado = cadena.replacingOccurrences(of: "github.com", with: "privado.invalid")
        try Data(privado.utf8).write(to: bloqueo)
        XCTAssertTrue(candidatos().isEmpty)
        try fm.removeItem(at: bloqueo)
        XCTAssertTrue(candidatos().isEmpty)
    }

    func testInterrupcionRetiraLaMarcaAntesQueCualquierFuente() throws {
        let el = try XCTUnwrap(candidatos().first)
        let plan = try BorradoVerificado(carpeta, analizado: despues)
        let copias = Dictionary(grouping: el.copiasExigidas, by: \.de)
        do {
            try plan.ejecutar(copias: copias, cancelado: { plan.retirados == 1 }, sigueLibre: { true })
            XCTFail("Faltó detener la retirada tras la primera entrada")
        } catch BorradoVerificado.Fallo.cancelado {}
        XCTAssertEqual(plan.retirados, 1)
        XCTAssertFalse(Rutas.existe(carpeta.appendingPathComponent(".cargo-ok")))
        XCTAssertTrue(Rutas.existe(carpeta.appendingPathComponent("Cargo.toml")))
        XCTAssertTrue(Rutas.existe(carpeta.appendingPathComponent("src/lib.rs")))
        XCTAssertTrue(el.copiasExigidas.allSatisfy(\.sigueIgual))
    }

    func testSinMarcaNoSeEmpiezaUnPaqueteConCopiaExigida() throws {
        let el = try XCTUnwrap(candidatos().first)
        try fm.removeItem(at: carpeta.appendingPathComponent(".cargo-ok"))
        let plan = try BorradoVerificado(carpeta, analizado: despues)
        let copias = Dictionary(grouping: el.copiasExigidas, by: \.de)
        do {
            try plan.ejecutar(copias: copias, cancelado: { false }, sigueLibre: { true })
            XCTFail("Falta el marcador del paquete")
        } catch BorradoVerificado.Fallo.cambio {}
        XCTAssertEqual(plan.retirados, 0)
        XCTAssertTrue(Rutas.existe(carpeta.appendingPathComponent("src/lib.rs")))
    }

    func testUnaCopiaModificadaConservaLaMarcaYLasFuentes() throws {
        let el = try XCTUnwrap(candidatos().first)
        let plan = try BorradoVerificado(carpeta, analizado: despues)
        let copias = Dictionary(grouping: el.copiasExigidas, by: \.de)
        try Data([0]).write(to: paquete)
        do {
            try plan.ejecutar(copias: copias, cancelado: { false }, sigueLibre: { true })
            XCTFail("Una copia modificada debe impedir toda retirada")
        } catch BorradoVerificado.Fallo.copia {}
        XCTAssertEqual(plan.retirados, 0)
        XCTAssertTrue(Rutas.existe(carpeta.appendingPathComponent(".cargo-ok")))
        XCTAssertTrue(Rutas.existe(carpeta.appendingPathComponent("src/lib.rs")))
    }

    func testCargoNoPermiteArchivoConEntradaRepetida() throws {
        let doble = "H4sIAAAAAAAC/+3TvQ6CMBRA4c48RcOkg9giuDn5GMahaP2JQEkRF+O7qywaXU0T9XzLbe7aexrf2cKMdJImk/Hc+K1Ljq4qxSepm2mW9fPmdSqVZ4/3fa91nmshlQiga4/GSyn+1KIxq4PZ2mVUm8rKmYyb/iLi6GR9u3f1fdVfRxwJ/Jzmuf/Wr8blvkh8G7b/VL/1r6f0H+T/u0JuarlzpRkM5flC5PQfvH+Vv/WfKvoPYe2K0pIBAAAAAAAAAAAAAHy9K5wy3OMAKAAA"
        try XCTUnwrap(Data(base64Encoded: doble)).write(to: paquete)
        XCTAssertNil(CargoVerificado.verificar(carpeta, archivo: paquete.path,
            huella: "ef02e4e441c67bf45e08e8e1208f0f5c9a33811fc2a84fbba33a4412c10946fd", ahora: despues))
    }

    private func entrada(_ nombre: String, tipo: UInt8, datos: [UInt8]) -> [UInt8] {
        var h = [UInt8](repeating: 0, count: 512)
        func poner(_ texto: String, en i: Int) {
            h.replaceSubrange(i..<(i + texto.utf8.count), with: texto.utf8)
        }
        poner(String(nombre.prefix(100)), en: 0)
        poner(String(format: "%011o", datos.count), en: 124)
        poner("        ", en: 148)
        h[156] = tipo
        poner("ustar  ", en: 257)
        let suma = h.reduce(0) { $0 + Int($1) }
        poner(String(format: "%06o", suma) + "\0 ", en: 148)
        return h + datos + [UInt8](repeating: 0, count: (512 - datos.count % 512) % 512)
    }

    func testCargoRutaLargaGNUAsociadaSoloAlArchivoSiguiente() throws {
        let ruta = id + "/src/" + String(repeating: "a", count: 97) + ".rs"
        let datos = Array(ruta.utf8) + [0]
        let larga = entrada("././@LongLink", tipo: 76, datos: datos)
        let regular = entrada(ruta, tipo: 48, datos: [9, 4])
        let corta = entrada(id + "/Cargo.toml", tipo: 48, datos: [2])
        let fin = [UInt8](repeating: 0, count: 1024)
        let tar = larga + regular + corta + fin
        let indice = try XCTUnwrap(CargoVerificado.inventario(tar, paquete: id))
        let rango = try XCTUnwrap(indice[String(ruta.dropFirst(id.count + 1))])
        XCTAssertEqual(Array(tar[rango]), [9, 4])
        XCTAssertNotNil(indice["Cargo.toml"])
        XCTAssertNil(CargoVerificado.inventario(tar, paquete: id, admitirDirectorios: true))
        let escape = ruta + "/../archivo"
        let casos = [
            larga + larga + regular, larga + corta, corta + larga, larga + regular + larga + regular,
            larga + entrada(ruta, tipo: 50, datos: []),
            entrada("././@LongLink", tipo: 76, datos: Array(escape.utf8) + [0]) + regular,
            entrada("././@LongLink", tipo: 76, datos: Array(ruta.utf8)) + regular,
            entrada("././@LongLink", tipo: 76, datos: datos + [1, 0]) + regular,
            entrada("././@LongLink", tipo: 76, datos: datos + [UInt8](repeating: 1, count: 1024) + [0]) + regular,
            entrada("././@otro", tipo: 76, datos: datos) + regular
        ]
        for caso in casos {
            XCTAssertNil(CargoVerificado.inventario(caso + fin, paquete: id))
        }
    }
}
