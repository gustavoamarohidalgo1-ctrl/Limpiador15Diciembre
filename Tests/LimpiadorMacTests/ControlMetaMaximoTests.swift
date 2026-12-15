import Foundation
import XCTest
@testable import LimpiadorMac

final class ControlMetaMaximoTests: XCTestCase {
    private let objetivo: Int64 = 200_000_000_000

    private func lectura(_ libre: Int64, volumen: String = "inicio") -> LecturaDiscoMaximo {
        LecturaDiscoMaximo(volumen: volumen, libre: libre)
    }

    private func elemento(_ ruta: String, conjunto: Bool = false) -> Elemento {
        Elemento(nombre: "Simulación", detalle: "", consecuencia: "", rutas: [URL(fileURLWithPath: ruta)],
                 tamano: 10_000_000, categoria: .cachesApps, riesgo: .seguro, marcable: true,
                 soloEnConjuntoAPFS: conjunto)
    }

    func testAlcanzarLaMetaAlEmpezarNoEsCancelacionNiPermiteReanudar() {
        for libre in [objetivo, objetivo + 1] {
            var control = ControlMetaMaximo(inicial: lectura(libre), objetivo: objetivo)
            XCTAssertEqual(control.parada, .objetivo)
            XCTAssertEqual(control.comprobar(cancelado: false, leer: {
                XCTFail("Un rebote no debe reiniciar la limpieza")
                return self.lectura(10)
            }), .objetivo)
            XCTAssertEqual(control.comprobar(cancelado: true), .objetivo)
        }
    }

    func testMetaExactaEntreFasesYCantidadConfiguradaEnLaConfirmacion() {
        let personalizada: Int64 = 190_000_000_000
        var control = ControlMetaMaximo(inicial: lectura(0), objetivo: personalizada)
        XCTAssertNil(control.parada)
        XCTAssertNil(control.comprobar(cancelado: false, leer: { self.lectura(personalizada - 1) }))
        XCTAssertEqual(control.comprobar(cancelado: false, leer: { self.lectura(personalizada) }), .objetivo)
    }

    func testSiElUsuarioDetieneNoSeConsultaOtraLecturaNiSeDeclaraExito() {
        var control = ControlMetaMaximo(inicial: lectura(1), objetivo: objetivo)
        XCTAssertEqual(control.comprobar(cancelado: true, leer: {
            XCTFail("La cancelación tiene prioridad")
            return self.lectura(self.objetivo)
        }), .cancelacion)
        XCTAssertEqual(control.comprobar(cancelado: false), .cancelacion)
    }

    func testLecturaAusenteNegativaODeOtroVolumenNuncaAcreditaLaMeta() {
        XCTAssertEqual(ControlMetaMaximo(inicial: nil, objetivo: objetivo).parada, .volumen)
        XCTAssertEqual(ControlMetaMaximo(inicial: lectura(1, volumen: ""), objetivo: objetivo).parada, .volumen)
        for valor in [nil, lectura(-1), lectura(objetivo + 10, volumen: "externo")] {
            var control = ControlMetaMaximo(inicial: lectura(1), objetivo: objetivo)
            XCTAssertEqual(control.comprobar(cancelado: false, leer: { valor }), .volumen)
            XCTAssertEqual(control.comprobar(cancelado: false, leer: { self.lectura(self.objetivo) }), .volumen)
        }
    }

    func testSePuedePararAntesDeMoverAPapeleraYDeComprimirSinCancelar() {
        let primero = elemento("/primero")
        var papelera = elemento("/revisar")
        papelera.marcable = false
        var comprimir = elemento("/comprimir")
        comprimir.accion = .comprimir(Compresion(raices: ["/comprimir"], minDias: 1))
        let meta = ControlMetaMaximo(inicial: lectura(1), objetivo: objetivo)
        for siguiente in [papelera, comprimir] {
            var control = ControlLoteMaximo(meta: meta, elementos: [primero, siguiente])
            XCTAssertTrue(control.continuar(primero, leer: { self.lectura(1) }))
            XCTAssertFalse(control.continuar(siguiente, leer: { self.lectura(self.objetivo) }))
            XCTAssertEqual(control.meta.parada, .objetivo)
            XCTAssertFalse(control.inicioCompresion)
            XCTAssertTrue(control.inicioUsuario)
        }
    }

    func testNoParteParejasDeAPFSYCompruebaLaMetaAntesDeLaFaseSiguiente() {
        let primero = elemento("/primero")
        let pareja = elemento("/pareja", conjunto: true)
        var otro = elemento("/comprimir")
        otro.accion = .comprimir(Compresion(raices: ["/comprimir"], minDias: 1))
        let meta = ControlMetaMaximo(inicial: lectura(1), objetivo: objetivo)
        var control = ControlLoteMaximo(meta: meta, elementos: [primero, pareja, otro])
        XCTAssertTrue(control.continuar(primero, leer: { self.lectura(1) }))
        XCTAssertTrue(control.continuar(pareja, leer: {
            XCTFail("No revisar la meta a mitad del conjunto")
            return self.lectura(self.objetivo)
        }))
        XCTAssertFalse(control.continuar(otro, leer: { self.lectura(self.objetivo) }))
        XCTAssertEqual(control.meta.parada, .objetivo)
    }

    func testElResumenReflejaElReboteTrasReabrirAunqueElLoteHayaParadoPorMeta() {
        let inicio = lectura(objetivo - 1_000_000_000)
        let despues = objetivo - 100_000_000
        var muestras = [lectura(objetivo), lectura(despues), lectura(despues)]
        let libre = inicio.estabilizar(leer: { muestras.removeFirst() }, esperar: { _ in })
        XCTAssertEqual(libre, despues)
        var resumen = ResumenEjecucionMaximo(libreAntes: inicio.libre,
            libreDespues: despues, liberadoReal: despues - inicio.libre, fases: [],
            appsReabiertas: ["Prueba"], appsNoCerradas: [], notasRebote: [], detenido: false,
            objetivo: objetivo, paradaPorObjetivo: true)
        XCTAssertFalse(resumen.detenido)
        XCTAssertTrue(resumen.paradaPorObjetivo)
        XCTAssertFalse(resumen.objetivoAlcanzado)
        resumen.objetivo = despues
        XCTAssertTrue(resumen.objetivoAlcanzado)
        resumen.medicionValida = false
        XCTAssertFalse(resumen.objetivoAlcanzado)
        XCTAssertNil(inicio.estabilizar(leer: { self.lectura(self.objetivo, volumen: "externo") }, esperar: { _ in }))
    }

    func testHuellaAgregaCargoDeOpenBotSinSeguirEnlacesNiIncluirOtrosProyectos() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        let descargas = URL(fileURLWithPath: Rutas.real(base))
        func salida(_ proyecto: String) throws -> URL {
            let dir = descargas.appendingPathComponent(proyecto + "/native/target")
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(repeating: 1, count: 16_384).write(to: dir.appendingPathComponent("prueba"))
            return dir
        }
        let a = try salida("Openbot-1"), b = try salida("OpenBot-2")
        let excluida = try salida("Otro")
        let enlace = descargas.appendingPathComponent("OpenBot-3/native")
        try fm.createDirectory(at: enlace.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: enlace, withDestinationURL: excluida.deletingLastPathComponent())
        let grupos = HuellaMaximo.medirOpenBot(en: descargas)
        let esperado = Tamanos.recorriendo(a.path) + Tamanos.recorriendo(b.path)
        XCTAssertGreaterThan(esperado, 0)
        XCTAssertEqual(grupos["Cargo de OpenBot"], esperado)
        XCTAssertEqual(grupos["Dependencias de OpenBot"], 0)
        XCTAssertFalse(grupos.keys.contains(where: { $0.contains("/") || $0.contains("Openbot-1") }))
    }
}
