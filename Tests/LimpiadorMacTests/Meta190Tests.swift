import Foundation
import XCTest
@testable import LimpiadorMac

final class Meta190Tests: XCTestCase {
    private func elemento(_ ruta: String, revision: Bool = false) -> Elemento {
        Elemento(nombre: "Prueba", detalle: "", consecuencia: "", rutas: [URL(fileURLWithPath: ruta)],
                 tamanosRutas: [80_000_000], tamano: 80_000_000, categoria: .restos,
                 riesgo: revision ? .revisar : .seguro, marcable: !revision)
    }

    func testPapeleraSeSeparaDelAhorroInmediato() {
        let cache = elemento("/prueba/cache")
        let resto = elemento("/prueba/resto", revision: true)
        let lista = [cache, resto]
        let lote = LoteMaximo(plan: .calcular(lista), visibles: lista, indice: nil,
                              bloqueos: [], bloqueoGradle: nil, incluirOptIn: true)
        XCTAssertEqual(lote.usuario.count, 2)
        XCTAssertEqual(lote.bytesInmediatos, 80_000_000)
        XCTAssertEqual(lote.bytesPapelera, 80_000_000)
        XCTAssertEqual(LoteMaximo.objetivo, Int64(LoteMaximo.metaGB()) * 1_000_000_000)
    }

    @MainActor
    func testNadaSeRespetaInclusoEnAgresivo() {
        let almacen = Almacen()
        almacen.elementos = [elemento("/prueba/resto", revision: true), elemento("/prueba/cache")]
        almacen.elegir(.restos, decision: true) { _ in false }
        XCTAssertTrue(almacen.elementos.allSatisfy(\.desmarcadoAMano))
        let plan = PlanMaximo.calcular(almacen.elementos)
        XCTAssertTrue(plan.aLimpiar(incluirOptIn: true, incluirAgresivos: true).isEmpty)
    }

    func testUnaRutaProtegidaImpideBorrarPorOtraRegla() {
        var preservado = elemento("/prueba/A/guardado", revision: true)
        preservado.desmarcadoAMano = true
        var temporal = elemento("/prueba/temporal")
        temporal.copiasExigidas = [.init(ruta: "/prueba/B/copia", de: "archivo", tamano: 1, huella: "x")]
        let lista = [elemento("/prueba/a"), preservado, elemento("/prueba/B"), temporal,
                     elemento("/prueba/A/guardado/interior"), elemento("/prueba/AB")]
        let lote = LoteMaximo(plan: .calcular(lista), visibles: lista, indice: nil,
                              bloqueos: [], bloqueoGradle: nil, incluirOptIn: true)
        XCTAssertEqual(Set(lote.usuario.map(\.id)), Set([temporal.id, lista[5].id]))
        XCTAssertEqual(lote.reservados, 3)
    }

    func testSaltarAppRespetaCompresionYCierre() {
        var el = elemento("/prueba/app")
        el.accion = .comprimir(Compresion(raices: ["/prueba/app"], minDias: 1))
        el.abiertoAhora = true
        let b = BloqueoDeApp(bundleID: "com.test.app", nombre: "App", url: nil, elementos: [el.id])
        func calcular(_ saltadas: Set<String> = [], comprimir: Bool = true, cerrar: Bool = true) -> LoteMaximo {
            LoteMaximo(plan: .calcular([el], bloqueos: [b]), visibles: [el], indice: nil, bloqueos: [b],
                       bloqueoGradle: nil, saltadas: saltadas, cerrarApps: cerrar, comprimir: comprimir)
        }
        XCTAssertEqual(calcular().apps.count, 1)
        XCTAssertTrue(calcular([b.id]).apps.isEmpty)
        XCTAssertTrue(calcular(comprimir: false).apps.isEmpty)
        XCTAssertEqual(calcular(cerrar: false).bytesInmediatos, 0)
        XCTAssertEqual(calcular([b.id]).bytesInmediatos, 0)
    }

    func testClonSinBeneficioVerificableSeConserva() {
        var debil = elemento("/prueba/node_modules")
        debil.soloEnConjuntoAPFS = true
        let lote = LoteMaximo(plan: .calcular([debil]), visibles: [debil], indice: nil,
                              bloqueos: [], bloqueoGradle: nil)
        XCTAssertTrue(lote.usuario.isEmpty)
        XCTAssertEqual(lote.bytesInmediatos, 0)
    }

    func testNoConfundirMuestrasConCopiaCompleta() throws {
        let fm = FileManager.default
        let proyecto = Rutas.enHome("Prueba-Copia-\(UUID().uuidString)")
        let build = proyecto.appendingPathComponent("build")
        try fm.createDirectory(at: build, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: proyecto) }
        let generado = build.appendingPathComponent("resultado.dat")
        let original = proyecto.appendingPathComponent("resultado.dat")
        let datos = Data(repeating: 65, count: 2_097_152)
        try datos.write(to: generado)
        var cambia = datos
        cambia[1_048_576] = 66
        try cambia.write(to: original)
        func copias() -> [CopiaExigida] {
            Escaner.copiasDelProyecto([generado.path], raiz: proyecto.path, artefactos: [build.path])
        }
        XCTAssertTrue(copias().isEmpty)
        try datos.write(to: original)
        let copia = try XCTUnwrap(copias().first)
        XCTAssertTrue(copia.sigueIgual)
        try cambia.write(to: original)
        XCTAssertFalse(copia.sigueIgual)
        try fm.removeItem(at: original)
        try fm.linkItem(at: generado, to: original)
        XCTAssertTrue(copias().isEmpty)
        XCTAssertFalse(copia.sigueIgual)
    }

    func testNoSumarCompresionDeLoQueVaALaPapelera() {
        var comprimir = elemento("/prueba/entorno")
        comprimir.accion = .comprimir(Compresion(raices: ["/prueba/entorno"], minDias: 1))
        comprimir.prevision = PrevisionCompresion([.init(ruta: "/prueba/entorno/datos", ahorro: 25_000_000)],
                                                   ocupan: 80_000_000)
        let lista = [comprimir, elemento("/prueba/entorno", revision: true)]
        let plan = PlanMaximo.calcular(lista)
        let soloCompresion = LoteMaximo(plan: plan, visibles: lista, indice: nil, bloqueos: [], bloqueoGradle: nil)
        XCTAssertEqual(soloCompresion.bytesInmediatos, 25_000_000)
        let papelera = LoteMaximo(plan: plan, visibles: lista, indice: nil, bloqueos: [],
                                  bloqueoGradle: nil, incluirOptIn: true)
        XCTAssertEqual(papelera.bytesInmediatos, 0)
        XCTAssertEqual(papelera.bytesPapelera, 80_000_000)
    }

    func testEvolucionNoSumaGananciasDeSesionesAnteriores() throws {
        let suite = "pruebas.limpiador." + UUID().uuidString
        let preferencias = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferencias.removePersistentDomain(forName: suite) }
        let libre: Int64 = 173_000_000_000
        XCTAssertNil(LoteMaximo.cambioDesdeAnterior(actual: libre, preferencias: preferencias))
        preferencias.set(Int64(180_000_000_000), forKey: LoteMaximo.claveUltimoLibre)
        XCTAssertEqual(LoteMaximo.cambioDesdeAnterior(actual: libre, preferencias: preferencias), -7_000_000_000)
        XCTAssertEqual(LoteMaximo.cambioDesdeAnterior(actual: 190_000_000_000, preferencias: preferencias),
                       10_000_000_000)
        XCTAssertNil(LoteMaximo.cambioDesdeAnterior(actual: 0, preferencias: preferencias))
    }
}
