import Foundation
import XCTest
@testable import LimpiadorMac

final class SeleccionAutomaticaTests: XCTestCase {
    private func cache(_ nombre: String) -> Elemento {
        Elemento(nombre: nombre, detalle: "", consecuencia: "",
                 rutas: [URL(fileURLWithPath: "/prueba/" + nombre)], tamano: 2_000_000,
                 categoria: .cachesApps, riesgo: .seguro, marcable: true)
    }

    func testAlTerminarSeActualizaLaSeleccionSegunLasAppsAbiertas() {
        var disponible = cache("Libre")
        disponible.abiertoAhora = true
        var ocupada = cache("Ocupada")
        ocupada.seleccionado = true
        ocupada.recomendado = true
        ocupada.enUso = .app(nombre: "Editor", claves: ["com.prueba.editor"])
        var procesos = Procesos()
        procesos.apps = [.init(nombre: "Editor", bundleID: "com.prueba.editor", pid: 700_001)]

        let final = Elemento.alTerminarAnalisis([disponible, ocupada], procesos) { _ in true }
        XCTAssertEqual(final.map(\.seleccionado), [true, false])
        XCTAssertEqual(final.map(\.recomendado), [true, false])
        procesos.fiable = false
        let sinCaptura = Elemento.alTerminarAnalisis([disponible, ocupada], procesos) { _ in true }
        XCTAssertEqual(sinCaptura.map(\.seleccionado), [false, true])
    }

    @MainActor
    func testSeleccionNormalRespetaLaSeleccionManualYExcluyeOtrosNiveles() {
        let almacen = Almacen()
        almacen.analizando = true
        var quitada = cache("Desmarcada")
        quitada.seleccionado = true
        var manual = cache("Manual")
        manual.marcable = false
        var maximo = cache("Máximo")
        maximo.nivel = .maximo
        var aviso = cache("Aviso")
        aviso.motivos = [.aviso("clock", "Reciente", "Revisar")]
        var omitida = cache("Omitida")
        omitida.categoria = .restos
        let libre = cache("Libre")
        almacen.elementos = [quitada, manual, maximo, aviso, omitida, libre]
        almacen.alternar(quitada.id)
        almacen.alternar(manual.id)
        almacen.elegir(.restos) { _ in false }
        almacen.aplicarRecomendaciones()

        XCTAssertEqual(almacen.efectivos.map(\.id), [manual.id, libre.id])
        XCTAssertTrue(almacen.elemento(quitada.id)?.desmarcadoAMano == true)
    }
}
