import XCTest
@testable import LimpiadorMac

final class ComponentesCondicionalesTests: XCTestCase {
    private typealias Sistema = DatosDelSistema
    private typealias Descriptor = DatosDelSistema.Descriptor

    private func archivo(_ nombre: String, _ bytes: Int64 = 100_000_000,
                         tipo: String = "UAF.Siri.Understanding", version: String = "1",
                         enDisco: Bool = true, id: String? = nil) -> Descriptor {
        Descriptor(tipo: "com.apple.MobileAsset." + tipo, especificador: nombre,
                   version: version, bytes: bytes, enDisco: enDisco, bajadoCon: nil, assetID: id)
    }

    func testMacOS27IgnoraLaDisponibilidadHistoricaDeAppleIntelligence() throws {
        let modelos = [archivo("com.apple.fm.language", 5_901_000_000, tipo: "UAF.FM.GenerativeModels")]
        let funciones = try XCTUnwrap(Sistema.funciones([archivo("fotos", 651_000_000, tipo: "UAF.Photos.SpatialPhotosRelive")]))
        let ai = try XCTUnwrap(Sistema.modelosApple(modelos, versionPrincipal: 27, disponible: true))
        let codeLM = try XCTUnwrap(Sistema.prediccionXcode([archivo("com.apple.fm.code.generate_small_v2.base",
                                                                  2_481_623_040, tipo: "UAF.FM.CodeLM")], xcodes: []))
        var informe = Sistema.Informe()
        informe.versionPrincipal = 27
        informe.recursos = [ai, funciones, codeLM]
        XCTAssertEqual(informe.appleIntelligenceBytes, 6_552_000_000)
        XCTAssertEqual(informe.componentesSinRetirada.map(\.id), [.appleIntelligence, .funciones, .prediccionXcode])
        XCTAssertTrue(informe.componentesSinRetirada.allSatisfy { $0.ajuste == nil && $0.destino == nil })
        XCTAssertEqual(informe.bytesComponentesCondicionales, 0)
        XCTAssertEqual(informe.conAjustes, 0)
    }

    func testInterruptorAnteriorSoloPermiteRevisarElModeloActual() throws {
        let a = archivo("modelo", 200_000_000, tipo: "UAF.FM.GenerativeModels", version: "9")
        let b = archivo("modelo", 300_000_000, tipo: "UAF.FM.GenerativeModels", version: "10")
        let ai = try XCTUnwrap(Sistema.modelosApple([a, b], versionPrincipal: 26, disponible: true))
        XCTAssertEqual(ai.bytes, 500_000_000)
        XCTAssertEqual(ai.bytesCondicionales, 300_000_000)
        XCTAssertEqual(ai.liberable, 0)
        XCTAssertEqual(Sistema.modelosApple([b], versionPrincipal: 26, disponible: nil)?.bytesCondicionales, 0)
        var informe = Sistema.Informe()
        informe.versionPrincipal = 26
        informe.recursos = [ai, ai]
        XCTAssertEqual(informe.bytesComponentesCondicionales, 300_000_000)
        informe.versionPrincipal = 27
        XCTAssertTrue(informe.componentesCondicionales.isEmpty)
    }

    func testUnDescriptorEnDiscoPorDescarga() {
        let a = archivo("modelo.a", id: "misma-descarga")
        let b = archivo("modelo.b", id: "misma-descarga")
        let ausente = archivo("modelo.c", enDisco: false)
        let sinID = archivo("modelo.d")
        let unicos = Sistema.descriptoresUnicos([a, b, ausente, sinID, sinID, archivo("vacio", 0)])
        XCTAssertEqual(unicos.map(\.especificador), ["modelo.a", "modelo.d"])
    }

    func testDictadoExcluyeEstadosDesconocidosYModelosSinSelector() throws {
        let ds = [archivo("com.apple.siri.asr.assistant.en_US"), archivo("com.apple.siri.asr.assistant.es_MX")]
        for activo: Bool? in [nil, false] {
            let r = try XCTUnwrap(Sistema.dictado(ds, activo: activo, siriActiva: false, idiomaSiri: nil,
                                                  instalados: ["es-MX", "en-US"], preferidos: ["es-MX", "en-US"], sistema: ["es-PE"]))
            XCTAssertEqual(r.liberable, 0)
            XCTAssertEqual(r.bytesCondicionales, 0)
            XCTAssertNil(r.destino)
        }
        let fuera = try XCTUnwrap(Sistema.dictado(ds, activo: true, siriActiva: false, idiomaSiri: nil,
                                                  instalados: ["en-US"], preferidos: ["es-MX"], sistema: ["es-PE"]))
        XCTAssertEqual(fuera.bytesCondicionales, 0)
    }

    func testDictadoSoloIncluyeLaVarianteSecundariaConfirmada() throws {
        let ds = [archivo("com.apple.siri.asr.assistant.en_US"),
                  archivo("com.apple.siri.asr.assistant.es_MX"),
                  archivo("com.apple.siri.asr.assistant.fr_FR"),
                  archivo("com.apple.siri.asr.assistant.es_US", 562_475_008),
                  archivo("com.apple.siri.sp.invocation.es_US"),
                  archivo("com.apple.siri.asr.hammer.es_US", tipo: "UAF.Siri.UnderstandingASRHammer")]
        let idiomas = ["en-US", "es-MX", "fr-FR", "es-US"]
        let r = try XCTUnwrap(Sistema.dictado(ds, activo: true, siriActiva: true, idiomaSiri: "es-MX",
                                              instalados: idiomas, preferidos: idiomas, sistema: ["fr-FR"]))
        XCTAssertEqual(r.bytes, 1_062_475_008)
        XCTAssertEqual(r.bytesCondicionales, 562_475_008)
        XCTAssertEqual(r.liberable, 0)
        XCTAssertEqual(r.destino, .ajustes(Sistema.ajustesTeclado))
    }

    func testVocesNoIncluyenRecursosComunesNiVocesElegidas() throws {
        let ds = [archivo("com.apple.siri.tts.voice.es_ES.luisa.natural.premium"),
                  archivo("com.apple.siri.tts.voice.es_MX.carmen.natural.premium"),
                  archivo("com.apple.siri.tts.voice.en_US.maria.natural.premium", 150_000_000),
                  archivo("com.apple.siri.tts.resource.es_MX")]
        let r = try XCTUnwrap(Sistema.voces(ds, idiomaSiri: "es-MX", nombreSiri: "Carmen", contenidoLeido: "Luisa"))
        XCTAssertEqual(r.bytes, 450_000_000)
        XCTAssertEqual(r.bytesCondicionales, 150_000_000)
        XCTAssertEqual(r.liberable, 0)
        XCTAssertEqual(r.destino, .ajustes(Sistema.ajustesAccesibilidad))
    }

    func testInventarioNoCuentaSimuladoresPurgableNiComponentesSinXcode() {
        var informe = Sistema.Informe()
        informe.purgable = 5_000_000_000
        informe.recursos = [Sistema.Recurso.Clase.prediccionXcode, .documentacionXcode, .simuladoresXcode,
                            .idiomas, .actualizacionMacOS, .otros].map { id in
            Sistema.Recurso(id: id, titulo: "Recurso", icono: "gear", bytes: 100_000_000, quiza: 200_000_000,
                            que: "Prueba", ajuste: "Revisar", destino: .app("com.apple.dt.Xcode"), medida: "prueba")
        }
        XCTAssertEqual(informe.bytesComponentesCondicionales, 0)
        informe.tieneXcodeInstalado = true
        XCTAssertEqual(informe.componentesCondicionales.map(\.id), [.prediccionXcode, .documentacionXcode])
        XCTAssertEqual(informe.bytesComponentesCondicionales, 200_000_000)
        XCTAssertEqual(informe.componentesSinRetirada.map(\.id), [.idiomas, .actualizacionMacOS, .otros])
    }

    func testRosettaNoSeSumaAlVolumenNiALaProyeccion() {
        var informe = Sistema.Informe()
        let r = Sistema.Rosetta(bytes: 6_000_000_000, appsIntel: [], bytesPrivados: 0)
        informe.rosetta = r
        XCTAssertTrue(r.descripcion.contains("compartidos"))
        XCTAssertTrue(Sistema.Rosetta(bytes: 6_000_000_000, appsIntel: []).descripcion.contains("No se pudo medir"))
        XCTAssertEqual(informe.total, 0)
        XCTAssertEqual(informe.bytesComponentesCondicionales, 0)
    }
}
