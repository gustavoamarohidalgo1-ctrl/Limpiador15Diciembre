import Darwin
import Foundation
import XCTest
@testable import LimpiadorMac

final class CierreSesionMaximoTests: XCTestCase {
    private let id = "com.openai.codex"
    private let pid: pid_t = 700_101
    private let app = URL(fileURLWithPath: "/Applications/ChatGPT.app")

    private func captura(bundle: String = "com.openai.codex", activa: Bool = true) -> Procesos {
        var p = Procesos()
        p.apps = [.init(nombre: "ChatGPT", bundleID: bundle, pid: pid, url: app)]
        if activa {
            p.lineas = ["/usr/local/bin/codex app-server", "/bin/zsh -lc build"]
            p.pidsDeLineas = [500, 501]
            p.padres = [500: pid, 501: 500]
        }
        return p
    }

    private func cache(bundle: String = "com.openai.codex") -> Elemento {
        var el = Elemento(nombre: "Caché", detalle: "", consecuencia: "",
                          rutas: [URL(fileURLWithPath: "/inexistente/cache-sesion")],
                          tamanosRutas: [120_000_000], tamano: 120_000_000,
                          categoria: .cachesApps, riesgo: .seguro)
        el.marcable = true
        el.enUso = .app(nombre: "ChatGPT", claves: [bundle])
        return el
    }

    private func identidad(_ pid: pid_t) -> PermisoCierreSesion.Identidad? {
        .init(propietario: getuid(), segundos: 123, microsegundos: UInt64(pid),
              ejecutable: app.path + "/Contents/MacOS/ChatGPT")
    }

    private func candidatos(_ p: Procesos, _ el: Elemento) -> [PermisoCierreSesion] {
        PermisoCierreSesion.candidatos([el], p, raicesAndroid: [], identidad: identidad)
    }

    func testSoloAppConTrabajoSinDesactivarLaProteccionAutomatica() throws {
        let el = cache()
        let p = captura()
        XCTAssertTrue(candidatos(captura(activa: false), el).isEmpty)
        let permiso = try XCTUnwrap(candidatos(p, el).first)
        XCTAssertEqual(permiso.bloqueo.elementos, [el.id])
        XCTAssertTrue(permiso.vigente(id, procesos: p, actuales: [pid], raicesAndroid: [], identidad: identidad))
        XCTAssertTrue(permiso.vigente(id, procesos: captura(activa: false), actuales: [pid],
                                     raicesAndroid: [], identidad: identidad))
        XCTAssertFalse(ProteccionAgentes(p, raicesAndroid: []).permiteCerrar(id, captura: p, actuales: [pid]))
    }

    func testElTotalYLaAutorizacionRespetanLaSeleccionDeLaHoja() throws {
        let p = captura()
        var el = cache()
        Evaluador.actualizarUso(&el, procesos: p)
        let permiso = try XCTUnwrap(candidatos(p, el).first)
        let propuesta = CierresDeSesion(activas: [permiso])
        func lote(cerrar: Bool = true, saltadas: Set<String> = [], deficit: Int64? = nil) -> LoteMaximo {
            LoteMaximo(plan: .calcular([el]), visibles: [el], indice: nil, bloqueos: [],
                       bloqueoGradle: nil, saltadas: saltadas, propuesta: propuesta,
                       cerrarApps: cerrar, deficit: deficit)
        }
        let inicial = lote()
        XCTAssertTrue(inicial.usuario.isEmpty)
        XCTAssertEqual(inicial.bytesInmediatos, el.tamano)
        XCTAssertEqual(inicial.inmediatos.map(\.id), [el.id])
        XCTAssertEqual(inicial.sesion, propuesta)
        for descartado in [lote(cerrar: false), lote(saltadas: [id]), lote(deficit: 0)] {
            XCTAssertEqual(descartado.bytesInmediatos, 0)
            XCTAssertTrue(descartado.sesion.vacios)
        }
        el.desmarcadoAMano = true
        XCTAssertTrue(lote().sesion.vacios)
        XCTAssertEqual(lote().bytesInmediatos, 0)
    }

    func testRevalidacionGeneralExcluyeReaperturaFaltaDeCapturaYExclusionManual() {
        var el = cache()
        let vacia = Procesos()
        XCTAssertEqual(CierresDeSesion.revalidar([el], procesos: vacia, indice: nil).map(\.id), [el.id])
        XCTAssertTrue(CierresDeSesion.revalidar([el], procesos: captura(), indice: nil).isEmpty)
        var parcial = vacia
        parcial.fiable = false
        XCTAssertTrue(CierresDeSesion.revalidar([el], procesos: parcial, indice: nil).isEmpty)
        el.desmarcadoAMano = true
        XCTAssertTrue(CierresDeSesion.revalidar([el], procesos: vacia, indice: nil).isEmpty)
    }

    func testRespetaAntiguedadServiciosYExclusiones() {
        let p = captura()
        var el = cache()
        el.motivos = [.aviso(Evaluador.iconoReciente, "Cambió hace poco", "")]
        XCTAssertEqual(candidatos(p, el).count, 1)
        el.categoria = .sistema
        XCTAssertTrue(candidatos(p, el).isEmpty)
        el.motivos = [.aviso("macwindow.badge.plus", "Otro" + Evaluador.sufijoServicio, "")]
        XCTAssertTrue(candidatos(p, el).isEmpty)
        el.motivos = []
        el.desmarcadoAMano = true
        XCTAssertTrue(candidatos(p, el).isEmpty)
        el.desmarcadoAMano = false
        el.riesgo = .revisar
        XCTAssertTrue(candidatos(p, el).isEmpty)
    }

    func testExcluyeAlLimpiadorServiciosYCapturasIncompletas() {
        for bloqueada in ["com.gustavo.limpiadormac", "com.apple.finder", "com.google.android.studio"] {
            XCTAssertTrue(candidatos(captura(bundle: bloqueada), cache(bundle: bloqueada)).isEmpty)
        }
        let el = cache()
        var p = captura()
        p.apps[0].normal = false
        XCTAssertTrue(candidatos(p, el).isEmpty)
        p = captura()
        p.apps[0].pid = getpid()
        XCTAssertTrue(candidatos(p, el).isEmpty)
        p = captura()
        p.apps[0].url = nil
        XCTAssertTrue(candidatos(p, el).isEmpty)
        p = captura()
        p.fiable = false
        XCTAssertTrue(candidatos(p, el).isEmpty)
        XCTAssertTrue(PermisoCierreSesion.candidatos([el], captura(), raicesAndroid: [], identidad: { _ in nil }).isEmpty)
    }

    func testRechazaCambioDeIdentificadorUsuarioEjecutableOInicioDelMismoPID() throws {
        let p = captura()
        let permiso = try XCTUnwrap(candidatos(p, cache()).first)
        XCTAssertFalse(permiso.vigente("otro.id", procesos: p, actuales: [pid], raicesAndroid: [], identidad: identidad))
        let base = try XCTUnwrap(identidad(pid))
        let cambios: [PermisoCierreSesion.Identidad] = [
            .init(propietario: getuid() &+ 1, segundos: 123, microsegundos: base.microsegundos, ejecutable: base.ejecutable),
            .init(propietario: getuid(), segundos: 123, microsegundos: 0, ejecutable: base.ejecutable),
            .init(propietario: getuid(), segundos: 123, microsegundos: base.microsegundos, ejecutable: base.ejecutable + "2")
        ]
        for otra in cambios {
            XCTAssertFalse(permiso.vigente(id, procesos: p, actuales: [pid], raicesAndroid: [], identidad: { _ in otra }))
        }
        var nueva = p
        nueva.apps[0].url = URL(fileURLWithPath: "/Applications/Otra.app")
        XCTAssertFalse(permiso.vigente(id, procesos: nueva, actuales: [pid], raicesAndroid: [], identidad: identidad))
        nueva = p
        nueva.fiable = false
        XCTAssertFalse(permiso.vigente(id, procesos: nueva, actuales: [pid], raicesAndroid: [], identidad: identidad))
    }

    func testRevalidaTodasLasInstanciasYRechazaUnaNueva() throws {
        var p = captura()
        p.apps.append(.init(nombre: "ChatGPT", bundleID: id, pid: pid + 1, url: app))
        let permiso = try XCTUnwrap(candidatos(p, cache()).first)
        let ambas: Set<pid_t> = [pid, pid + 1]
        XCTAssertTrue(permiso.vigente(id, procesos: p, actuales: ambas, raicesAndroid: [], identidad: identidad))
        XCTAssertFalse(permiso.vigente(id, procesos: p, actuales: [pid], raicesAndroid: [], identidad: identidad))
        p.apps[1].pid = pid + 2
        XCTAssertFalse(permiso.vigente(id, procesos: p, actuales: ambas, raicesAndroid: [], identidad: identidad))
        XCTAssertFalse(permiso.vigente(id, procesos: p, actuales: [pid, pid + 2], raicesAndroid: [], identidad: identidad))
    }

    func testNoSeAutorizaUnaPruebaAndroidQueEmpezoAntesODespuesDelPermiso() throws {
        var p = captura()
        let el = cache()
        let permiso = try XCTUnwrap(candidatos(p, el).first)
        let raices = ["/private/tmp/ensayo.abcdef"]
        p.lineas[1] = "/usr/bin/java -p /tmp/ensayo.abcdef/gradle"
        XCTAssertTrue(PermisoCierreSesion.candidatos([el], p, raicesAndroid: raices, identidad: identidad).isEmpty)
        XCTAssertFalse(permiso.vigente(id, procesos: p, actuales: [pid], raicesAndroid: raices, identidad: identidad))
    }
}
