import Foundation
import XCTest
@testable import LimpiadorMac

final class PotencialLocalTests: XCTestCase {
    private let gb: Int64 = 1_000_000_000

    private func candidato(_ ruta: String, _ bytes: Int64, enUso: Bool = false) -> Elemento {
        Elemento(nombre: ruta, detalle: "", consecuencia: "",
                 rutas: [URL(fileURLWithPath: "/private/tmp/potencial/" + ruta)],
                 tamanosRutas: [bytes], tamano: bytes, categoria: .cachesApps, riesgo: .seguro,
                 seleccionado: !enUso, marcable: true, abiertoAhora: enUso)
    }

    private func proyeccion(_ visibles: [Elemento], informe: DatosDelSistema.Informe? = nil,
                            administrador: Bool = true, libre: Int64 = 174_000_000_000) -> LimpiezaLocal {
        let disco = InfoDisco(total: 245 * gb, libre: libre, libreImportante: libre, usadoDatos: 245 * gb - libre)
        let lote = LoteMaximo(plan: .calcular(visibles), visibles: visibles, indice: nil,
                              bloqueos: [], bloqueoGradle: nil)
        return LimpiezaLocal(disco: disco, lote: lote, visibles: visibles, informe: informe,
                             limpiarSistema: administrador, optimizar: administrador)
    }

    func testDistingueCincoGBInmediatosDeOnceConSetentaYCincoPotenciales() {
        var reciente = candidato("reciente", 3 * gb)
        reciente.seleccionado = false
        reciente.motivos = [.aviso(Evaluador.iconoReciente, "Cambió hace poco", "Espera a que deje de cambiar.")]
        let local = proyeccion([candidato("lista", 5 * gb), reciente,
                                candidato("abierta", 3_750_000_000, enUso: true)])
        XCTAssertEqual(local.ahorro, 5 * gb)
        XCTAssertEqual(local.libre, 179 * gb)
        XCTAssertEqual(local.potencial, 11_750_000_000)
        XCTAssertEqual(local.pendiente, 6_750_000_000)
        XCTAssertEqual(local.tituloSesion, "Esta sesión · 5.00 GB estimados")
    }

    func testLaCifraDeLaSesionNoRedondeaNiIncluyeCierresNoDisponibles() {
        let casos: [(Int64, String)] = [
            (2_350_000_000, "2.35 GB"),
            (11_499_999_999, "11.49 GB"),
            (11_500_000_000, "11.50 GB"),
            (11_750_000_000, "11.75 GB")
        ]
        for (bytes, titulo) in casos {
            let local = proyeccion([candidato("pendiente", bytes, enUso: true)])
            XCTAssertEqual(local.potencial, bytes)
            XCTAssertEqual(local.pendiente, bytes)
            XCTAssertEqual(local.tituloSesion, "Esta sesión · 0.00 GB estimados")
            let disponibles = proyeccion([candidato("disponible", bytes)])
            XCTAssertTrue(disponibles.tituloSesion.contains(titulo))
        }
        let pequeno = proyeccion([candidato("pequeña", 3_000_000)])
        XCTAssertTrue(pequeno.tituloSesion.contains("MB"))
    }

    func testAdministradorSumaSoloAccionesHabilitadasSinConvertirlasEnEspera() {
        var informe = DatosDelSistema.Informe()
        informe.registros = .init(bytes: 1_250_000_000, masAntiguo: nil, horasPersist: nil)
        informe.optAppsRoot = .init(apps: [], ahorroClonacion: 0, archivosClonables: 0,
                                   ahorroCompresion: 0, archivosComprimibles: 0,
                                   ahorroCLT: 750_000_000, archivosCLT: 1)
        let visibles = [candidato("ahora", 3 * gb), candidato("ocupada", 6 * gb, enUso: true)]
        let sin = proyeccion(visibles, informe: informe, administrador: false)
        let con = proyeccion(visibles, informe: informe)
        XCTAssertEqual(sin.potencial, 9 * gb)
        XCTAssertEqual(con.potencial, 11 * gb)
        XCTAssertEqual(sin.pendiente, 6 * gb)
        XCTAssertEqual(con.pendiente, sin.pendiente)
    }

    func testRespetaExclusionesEnCarpetasYNoPrometePapeleraNiRevision() {
        var protegida = candidato("grupo/conservar", gb)
        protegida.desmarcadoAMano = true
        protegida.seleccionado = false
        var revisar = candidato("revisar", 3 * gb, enUso: true)
        revisar.riesgo = .revisar
        revisar.marcable = false
        var papelera = candidato("papelera", 2 * gb)
        papelera.marcable = false
        let local = proyeccion([candidato("grupo", 8 * gb, enUso: true), protegida, revisar, papelera,
                                candidato("pendiente", gb, enUso: true)])
        XCTAssertEqual(local.ahorro, 0)
        XCTAssertEqual(local.potencial, gb)
        XCTAssertEqual(local.pendiente, gb)
    }

    func testCuentaUnaVezLaRutaCompartidaPorAccionesInmediatasYEnEspera() {
        let local = proyeccion([candidato("grupo/a", gb), candidato("grupo", 4 * gb, enUso: true),
                                candidato("grupo", 4 * gb, enUso: true), candidato("otra", gb)])
        XCTAssertEqual(local.ahorro, 2 * gb)
        XCTAssertEqual(local.potencial, 5 * gb)
        XCTAssertEqual(local.pendiente, 3 * gb)
    }

    func testSoloCuentaBloquesLiberablesDeUnCandidatoEnEspera() {
        var clon = candidato("clon", 8 * gb, enUso: true)
        clon.liberable = 2 * gb
        clon.liberablesRutas = [2 * gb]
        let local = proyeccion([candidato("ahora", gb), clon])
        XCTAssertEqual(local.potencial, 3 * gb)
        XCTAssertEqual(local.pendiente, 2 * gb)
    }

    func testNoInventaPotencialCuandoNoHayNadaQueLiberar() {
        let vacio = proyeccion([])
        XCTAssertEqual(vacio.potencial, 0)
        XCTAssertEqual(vacio.pendiente, 0)
        XCTAssertEqual(vacio.tituloSesion, "Esta sesión · 0.00 GB estimados")
        let listo = proyeccion([candidato("lista", 4 * gb)])
        XCTAssertEqual(listo.potencial, listo.ahorro)
        XCTAssertEqual(listo.pendiente, 0)
    }

    func testLimitaLaEsperaALoOcupadoDespuesDeLaLimpiezaInmediata() {
        let local = proyeccion([candidato("lista", 2 * gb), candidato("ocupada", 19 * gb, enUso: true)],
                               libre: 241_750_000_000)
        XCTAssertEqual(local.potencial, 3_250_000_000)
        XCTAssertEqual(local.pendiente, 1_250_000_000)
        XCTAssertEqual(local.libre + local.pendiente, 245 * gb)
    }

    func testConservarNodeYLasExclusionesTambienLimitanElPotencial() {
        let paquete = candidato("repo/node_modules/modulo", 3 * gb, enUso: true)
        let repo = candidato("repo/target", 2 * gb, enUso: true)
        let listado = [paquete, repo]
        let plan = PlanMaximo.calcular(listado)
        let lote = LoteMaximo(plan: plan, visibles: listado, indice: nil, bloqueos: [], bloqueoGradle: nil,
                              conservarInstalaciones: true)
        XCTAssertTrue(lote.usuario.isEmpty)
        XCTAssertTrue(lote.inmediatos.isEmpty)
        XCTAssertEqual(lote.potencialUsuario, 2 * gb)
        XCTAssertEqual(proyeccion(listado).potencial, 5 * gb)
    }

    func testComprimirRustYRetirarloDespuesNoSumaDosVeces() {
        let rust = candidato("repo/target", 2_410_000_000, enUso: true)
        let ruta = rust.rutaPrincipal.path
        var comp = candidato("repo/target/debug", 1_060_000_000)
        comp.accion = .comprimir(.init(raices: [ruta + "/debug"], minDias: 1))
        comp.prevision = PrevisionCompresion([.init(ruta: ruta + "/debug/lib.rlib", ahorro: 1_060_000_000)],
                                             ocupan: 1_550_000_000)
        let local = proyeccion([rust, comp])
        XCTAssertEqual(local.ahorro, 1_060_000_000)
        XCTAssertEqual(local.potencial, 2_410_000_000)
        XCTAssertEqual(local.pendiente, 1_350_000_000)
    }

    func testTemporalTrasReposoSoloEsInformativoYExigeReanalisis() {
        var temporal = candidato("cache", 213_000_000)
        temporal.categoria = .sistema
        temporal.marcable = false
        temporal.seleccionado = false
        temporal.requiereReposoMaximo = true
        let lote = LoteMaximo(plan: .calcular([temporal]), visibles: [temporal],
                              indice: nil, bloqueos: [], bloqueoGradle: nil)
        XCTAssertTrue(lote.requiereNuevoAnalisis)
        XCTAssertEqual(lote.potencialUsuario, temporal.tamano)
        XCTAssertTrue(lote.usuario.isEmpty)
        XCTAssertEqual(lote.bytesInmediatos, 0)
        XCTAssertEqual(lote.bytesPapelera, 0)
        temporal.desmarcadoAMano = true
        XCTAssertEqual(proyeccion([temporal]).potencial, 0)
    }

    func testLaSeleccionDeCierreCuentaSoloUnaVez() {
        let abierto = candidato("app", 2 * gb, enUso: true)
        let bloqueo = BloqueoDeApp(bundleID: "com.brave.browser", nombre: "Brave", url: nil, elementos: [abierto.id])
        let plan = PlanMaximo.calcular([abierto], bloqueos: [bloqueo])
        let lote = LoteMaximo(plan: plan, visibles: [abierto], indice: nil,
                              bloqueos: [bloqueo], bloqueoGradle: nil)
        XCTAssertEqual(lote.bytesInmediatos, 2 * gb)
        XCTAssertEqual(lote.potencialUsuario, 2 * gb)
        let omitida = LoteMaximo(plan: plan, visibles: [abierto], indice: nil,
                                 bloqueos: [bloqueo], bloqueoGradle: nil, saltadas: [bloqueo.id])
        XCTAssertEqual(omitida.bytesInmediatos, 0)
        XCTAssertEqual(omitida.potencialUsuario, 0)
    }
}
