import Foundation
import XCTest
@testable import LimpiadorMac

final class LimpiezaLocalTests: XCTestCase {
    private let gb: Int64 = 1_000_000_000
    private var disco: InfoDisco {
        .init(total: 245 * gb, libre: 174 * gb, libreImportante: 188 * gb, usadoDatos: 43 * gb)
    }

    private func archivo(_ ruta: String, _ bytes: Int64) -> Elemento {
        Elemento(nombre: ruta, detalle: "", consecuencia: "", rutas: [URL(fileURLWithPath: ruta)],
                 tamanosRutas: [bytes], tamano: bytes, categoria: .sistema,
                 riesgo: .seguro, seleccionado: true, marcable: true)
    }

    private func calcular(_ elementos: [Elemento], _ informe: DatosDelSistema.Informe? = nil,
                          sistema: Bool = true, optimizar: Bool = true) -> LimpiezaLocal {
        let lote = LoteMaximo(plan: .calcular(elementos, bloqueos: []), visibles: elementos, indice: nil,
                              bloqueos: [], bloqueoGradle: nil)
        return .init(disco: disco, lote: lote, visibles: elementos, informe: informe,
                     limpiarSistema: sistema, optimizar: optimizar)
    }

    func testSoloMuestraVeinteAlAlcanzarElUmbralReal() {
        XCTAssertEqual(calcular([]).titulo, "Limpieza local · +0.00 GB")
        XCTAssertEqual(calcular([archivo("/tmp/a", 2_351_000_000)]).titulo, "Limpieza local · +2.35 GB")
        XCTAssertEqual(calcular([archivo("/tmp/a", 20 * gb - 1)]).titulo, "Limpieza local · +19.99 GB")
        let total = calcular([archivo("/tmp/a", 19 * gb), archivo("/tmp/b", gb)])
        XCTAssertEqual(total.titulo, "Limpieza local · +20.00 GB")
        XCTAssertEqual(total.libre, 194 * gb)
        XCTAssertEqual(calcular([archivo("/tmp/a", 25 * gb)]).titulo, "Limpieza local · +25.00 GB")
    }

    func testDescuentaSubrutasInactivasYExcluyePapeleraYUso() {
        var uso = archivo("/tmp/trabajo", 12 * gb)
        uso.abiertoAhora = true
        var papelera = archivo("/tmp/revisar", 10 * gb)
        papelera.riesgo = .revisar
        papelera.marcable = false
        let total = calcular([uso, papelera, archivo("/tmp/carpeta", 2 * gb), archivo("/tmp/carpeta/sub", gb)])
        XCTAssertEqual(total.ahorro, 2 * gb)
        XCTAssertEqual(total.libre, 176 * gb)
    }

    func testRegistroMedidoEsOpcionalYNoSeCuentaLaVMNiElPurgable() {
        var datos = DatosDelSistema.Informe()
        datos.registros = .init(bytes: gb, masAntiguo: nil, horasPersist: nil)
        datos.swap = 5 * gb
        datos.sleepimage = 3 * gb
        datos.purgable = 18 * gb
        let registros = calcular([archivo("/tmp/a", 19 * gb)], datos)
        XCTAssertEqual(registros.ahorro, 20 * gb)
        XCTAssertEqual(registros.acciones, [.registros])
        XCTAssertEqual(calcular([archivo("/tmp/a", 19 * gb)], datos, sistema: false).ahorro, 19 * gb)
        XCTAssertEqual(calcular([archivo("/var/db/diagnostics/Persist", gb)], datos).ahorro, gb)
    }

    func testNoCombinaDesinstalacionYCompresionDeCLT() {
        var datos = DatosDelSistema.Informe()
        datos.optAppsRoot = .init(apps: [], ahorroClonacion: 0, archivosClonables: 0, ahorroCompresion: 0,
                                  archivosComprimibles: 0, ahorroCLT: gb, archivosCLT: 2)
        datos.restos = [.init(id: "clt", titulo: "CLT", detalle: "", bytes: 3 * gb, comando: "prueba",
                              destino: nil, accion: .commandLineTools)]
        XCTAssertEqual(calcular([], datos).ahorro, 3 * gb)
        XCTAssertEqual(calcular([], datos, sistema: false).ahorro, gb)
        XCTAssertEqual(calcular([], datos, sistema: false, optimizar: false).ahorro, 0)
    }

    func testMedicionOpcionalSoloCuentaLaRutaExactaVigente() {
        let ahora = Date()
        let ruta = MedicionAdicional.simbolos
        let extra = MedicionAdicional(salida: """
        9012345\t/System/Library/Caches/com.apple.coresymbolicationd
        4000000\t/private/var/db
        700000\t\(ruta)
        800000\t\(ruta)
        90\t\(MedicionAdicional.cola)
        """, fecha: ahora)
        XCTAssertEqual(extra.bytes(.simbolosSistema), 716_800_000)
        XCTAssertEqual(extra.bytes(.registros), 0)
        XCTAssertEqual(extra.bytes(.colaDeBorrado), 90 * 1024)
        XCTAssertEqual(extra.bytes(.simbolosSistema, ahora: ahora.addingTimeInterval(301)), 0)
        XCTAssertEqual(MedicionAdicional(salida: "800\t" + ruta).bytes(.simbolosSistema), 0)
        var informe = DatosDelSistema.Informe()
        informe.restos = [.init(id: "símbolos", titulo: "Símbolos", detalle: "", comando: "prueba", accion: .simbolosSistema)]
        let lote = LoteMaximo(plan: PlanMaximo(), visibles: [], indice: nil, bloqueos: [], bloqueoGradle: nil)
        let local = LimpiezaLocal(disco: disco, lote: lote, visibles: [], informe: informe, adicional: extra)
        XCTAssertEqual(local.acciones, [.simbolosSistema])
        XCTAssertEqual(local.sistema, 716_800_000)
        XCTAssertTrue(calcular([], informe).acciones.isEmpty)
        XCTAssertEqual(calcular([], informe).ahorro, 0)
    }

    func testNoPuedeSuperarLoOcupado() {
        XCTAssertEqual(calcular([archivo("/tmp/excesivo", 200 * gb)]).libre, disco.total)
    }

    func testLoteMinimoEvitaCierresYConservaLasProtecciones() {
        func ejemplo(_ nombre: String, _ n: Int64) -> Elemento {
            Elemento(nombre: nombre, detalle: "", consecuencia: "", rutas: [URL(fileURLWithPath: "/tmp/" + nombre)],
                     tamanosRutas: [n], tamano: n, categoria: .sistema, riesgo: .seguro, seleccionado: true, marcable: true)
        }
        let a = ejemplo("a", gb), b = ejemplo("b", 3 * gb), c = ejemplo("c", 10 * gb)
        let todos = [a,b,c]
        var plan = PlanMaximo()
        plan.regenera = [a,b]
        plan.cuesta = [c]
        let fuera = LoteMaximo.innecesarios(todos, deficit: 2 * gb, indice: nil, plan: plan, cierres: [c.id])
        XCTAssertEqual(fuera, Set([a.id, c.id]))
        XCTAssertTrue(LoteMaximo.innecesarios(todos, deficit: 20 * gb, indice: nil, plan: plan, cierres: []).isEmpty)
        XCTAssertEqual(LoteMaximo.innecesarios(todos, deficit: 0, indice: nil, plan: plan, cierres: []).count, 3)
    }
}
