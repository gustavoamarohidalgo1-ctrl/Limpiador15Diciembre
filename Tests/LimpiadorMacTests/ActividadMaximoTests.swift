import XCTest
@testable import LimpiadorMac

final class ActividadMaximoTests: XCTestCase {
    private func conPreferencias(_ prueba: (UserDefaults) -> Void) throws {
        let dominio = "prueba.maximo." + UUID().uuidString
        let preferencias = try XCTUnwrap(UserDefaults(suiteName: dominio))
        defer { preferencias.removePersistentDomain(forName: dominio) }
        prueba(preferencias)
    }

    func testMetaInicialYPreferenciaExplicita() throws {
        try conPreferencias { p in
            XCTAssertEqual(LoteMaximo.metaGB(p), 200)
            p.set(200, forKey: LoteMaximo.claveMeta)
            XCTAssertEqual(LoteMaximo.metaGB(p), 200)
            p.set(190, forKey: LoteMaximo.claveMeta)
            XCTAssertEqual(LoteMaximo.metaGB(p), 190)
            p.set(160, forKey: LoteMaximo.claveMeta)
            XCTAssertEqual(LoteMaximo.metaGB(p), 160)
            p.set(180, forKey: LoteMaximo.claveMeta)
            XCTAssertEqual(LoteMaximo.metaGB(p), 180)
            p.set(-1, forKey: LoteMaximo.claveMeta)
            XCTAssertEqual(LoteMaximo.metaGB(p), 200)
        }
    }

    private func capturaDeAgente() -> Procesos {
        var p = Procesos()
        p.apps = [.init(nombre: "ChatGPT", bundleID: "com.openai.codex", pid: 700_101),
                  .init(nombre: "Editor", bundleID: "com.e.editor", pid: 700_102)]
        p.lineas = ["/usr/local/bin/codex -c clave=true app-server", "/bin/codex exec-server",
                    "/opt/app/contents/resources/cua_node/bin/node /app/server.mjs",
                    "/ruta/codex/artifact-sessions/bin/node /ruta/host-daemon.mjs"]
        p.pidsDeLineas = [501, 502, 503, 505]
        p.padres = [501: 700_101, 502: 700_101, 503: 501, 505: 700_101, 700_101: 1, 700_102: 1]
        return p
    }

    func testEjecutablePropioEnUnServidorYEditorConProyecto() {
        var p = capturaDeAgente()
        var info: [String: Procesos.InfoApp] = [:]
        p.programas = [.init(pid: 506, ruta: "/tmp/proyecto/mi-binario", apps: &info)]
        p.padres[506] = 501
        p.proyectosEnEditores = ["/tmp/proyecto": "Editor"]
        XCTAssertEqual(ProteccionAgentes(p, raicesAndroid: []).nombres, ["ChatGPT", "Editor"])
    }

    func testSoloSeProtegeLaAppQueEjecutaUnaTarea() {
        var p = capturaDeAgente()
        var cache = Elemento(nombre: "Caché", detalle: "", consecuencia: "",
                             rutas: [URL(fileURLWithPath: "/inexistente/agente")],
                             tamano: 125_000_000, categoria: .cachesApps, riesgo: .seguro)
        cache.marcable = true
        cache.enUso = .app(nombre: "ChatGPT", claves: ["com.openai.codex"])
        XCTAssertEqual(CierreDeApps.bloqueosAhora([cache], p).map(\.nombre), ["ChatGPT"])
        p.lineas.append("/bin/zsh -lc build")
        p.pidsDeLineas.append(504)
        p.padres[504] = 502
        let proteccion = ProteccionAgentes(p, raicesAndroid: [])
        XCTAssertTrue(proteccion.impideCerrar("COM.OpenAI.Codex"))
        XCTAssertFalse(proteccion.impideCerrar("com.e.editor"))
        XCTAssertEqual(proteccion.nombres, ["ChatGPT"])
        XCTAssertTrue(CierreDeApps.bloqueosAhora([cache], p).isEmpty)
    }

    func testNoCerrarUnaInstanciaNuevaNiConCapturaIncierta() {
        var p = capturaDeAgente()
        let id = "com.openai.codex"
        let proteccion = ProteccionAgentes(p, raicesAndroid: [])
        XCTAssertTrue(proteccion.permiteCerrar(id, captura: p, actuales: [700_101]))
        XCTAssertFalse(proteccion.permiteCerrar(id, captura: p, actuales: [700_103]))
        XCTAssertFalse(proteccion.permiteCerrar(id, captura: p, actuales: [700_101, 700_103]))
        p.fiable = false
        XCTAssertTrue(ProteccionAgentes(p, raicesAndroid: []).impideCerrar(id))
        XCTAssertFalse(proteccion.permiteCerrar(id, captura: p, actuales: [700_101]))
    }

    func testCrecimientoExcluyeDisminucionesYGruposSinReferencia() throws {
        try conPreferencias { p in
            let antes = HuellaMaximo(bytes: ["Brave": 70_000_000, "Gradle": 200_000_000, "npm": 0])
            let despues = HuellaMaximo(bytes: ["Brave": 60_000_000, "Gradle": 600_000_000, "npm": 49_000_000, "Bun": 900_000_000])
            XCTAssertTrue(despues.crecimiento(en: p).isEmpty)
            antes.guardar(en: p)
            XCTAssertEqual(despues.crecimiento(en: p), ["Gradle +\(Formato.bytes(400_000_000))"])
            XCTAssertNil(LoteMaximo.cambioDesdeAnterior(actual: 100, preferencias: p))
        }
    }

    func testNoCerrarAlPadreDeUnEmuladorNiSuGradle() {
        var p = Procesos()
        p.apps = [.init(nombre: "Editor", bundleID: "com.e.editor", pid: 44),
                  .init(nombre: "Navegador", bundleID: "com.e.browser", pid: 22)]
        p.lineas = ["/usr/bin/java -p /tmp/android-speed.abcdef/gradle", "/tmp/android-speed.abcdefg/project"]
        p.pidsDeLineas = [55, 22]
        p.padres = [55: 51, 51: 44, 44: 44, 22: 1]
        let protegidas = TrabajoAndroid(p, raices: ["/private/tmp/android-speed.ABCDEF"])
        XCTAssertEqual(protegidas.apps, ["com.e.editor"])
        XCTAssertEqual(protegidas.pids, [44, 51, 55])
        XCTAssertTrue(TrabajoAndroid(p, raices: []).apps.isEmpty)
    }

    func testGradleExigeClasePrincipalJavaExacta() {
        let java = "/Applications/Android Studio.app/Contents/jbr/Contents/Home/bin/java"
        let daemon = Procesos.JVMGradle.gradle.rawValue
        let kotlin = Procesos.JVMGradle.kotlin.rawValue
        let args = [java, "--add-opens", "java.base/java.lang=ALL-UNNAMED", "-cp", "/ruta con espacios/gradle.jar"]
        XCTAssertEqual(Procesos.claseGradle(ejecutable: java, argumentos: args + [daemon, "8.13"]), .gradle)
        XCTAssertEqual(Procesos.claseGradle(ejecutable: java, argumentos: args + [kotlin]), .kotlin)
        XCTAssertNil(Procesos.claseGradle(ejecutable: "/bin/zsh", argumentos: args + [daemon]))
        XCTAssertNil(Procesos.claseGradle(ejecutable: java, argumentos: ["java", "MiPrograma", daemon]))
        XCTAssertNil(Procesos.claseGradle(ejecutable: java, argumentos: ["java", "-jar", daemon]))
        XCTAssertNil(Procesos.claseGradle(ejecutable: java, argumentos: ["java", "-cp", daemon]))
        XCTAssertNil(Procesos.claseGradle(ejecutable: java, argumentos: ["java", "-Dmencion=" + daemon]))
        XCTAssertNil(Procesos.claseGradle(ejecutable: java, argumentos: ["java", daemon + "Auxiliar"]))
        XCTAssertFalse(Procesos.JVMGradle.wrapper.daemon)
        XCTAssertFalse(Procesos.JVMGradle.cliente.daemon)
        XCTAssertFalse(Procesos.JVMGradle.worker.daemon)
    }

    func testArgumentosDeJavaConEspaciosNoIncluyenElEntorno() {
        let argumentos = ["java", "-cp", "/ruta con espacios/a.jar", "MiPrograma"]
        var cantidad = Int32(argumentos.count)
        var datos = withUnsafeBytes(of: &cantidad) { Array($0) }
        datos += Array("/usr/bin/java\0\0\0".utf8)
        for arg in argumentos { datos += Array(arg.utf8) + [0] }
        XCTAssertNil(Procesos.argumentosDeArranque(Array(datos.dropLast())))
        datos += Array(Procesos.JVMGradle.gradle.rawValue.utf8) + [0]
        XCTAssertEqual(Procesos.argumentosDeArranque(datos), argumentos)
        XCTAssertNil(Procesos.argumentosDeArranque([]))
    }

    func testUnPidRecicladoOClienteActivoNoSePuedeDetener() {
        var p = Procesos()
        let pid: Int32 = 700_999
        let inicial = Procesos.IdentidadGradle(clase: .gradle, segundos: 1_000, microsegundos: 52)
        p.pidsGradleDaemon = [pid]
        p.identidadesGradle[pid] = inicial
        XCTAssertTrue(CierreDeGradle.sigueSiendoDaemon(pid, captura: p, actual: inicial))
        XCTAssertFalse(CierreDeGradle.sigueSiendoDaemon(pid, captura: p, actual: nil))
        XCTAssertFalse(CierreDeGradle.sigueSiendoDaemon(pid, captura: p,
            actual: .init(clase: .gradle, segundos: 1_000, microsegundos: 53)))
        XCTAssertFalse(CierreDeGradle.sigueSiendoDaemon(pid, captura: p,
            actual: .init(clase: .wrapper, segundos: 1_000, microsegundos: 52)))
        p.gradleCompilando = true
        XCTAssertFalse(CierreDeGradle.sigueSiendoDaemon(pid, captura: p, actual: inicial))
        p.gradleCompilando = false
        p.fiable = false
        XCTAssertFalse(CierreDeGradle.sigueSiendoDaemon(pid, captura: p, actual: inicial))
    }

    func testSpotlightSoloSugiereU4ConUnGBAdicionalMedido() {
        func datos(_ u4: Int64, u3: Int64 = 580_000_000) -> DatosDelSistema.DesglosePurgable {
            .init(urgencia3Total: 1_000_000_000, urgencia4Total: 2_000_000_000, spotlightUrgencia3: u3,
                  spotlightUrgencia4: u4, fspurgeable: 0, mobileAssetUrgencia4: 0)
        }
        XCTAssertEqual(ModoSpotlightMaximo.sugerido(nil), .conservadorU3)
        XCTAssertEqual(ModoSpotlightMaximo.sugerido(datos(1_960_000_000, u3: -1)), .conservadorU3)
        XCTAssertEqual(ModoSpotlightMaximo.sugerido(datos(0)), .conservadorU3)
        XCTAssertEqual(ModoSpotlightMaximo.sugerido(datos(1_579_999_999)), .conservadorU3)
        XCTAssertEqual(ModoSpotlightMaximo.sugerido(datos(1_580_000_000)), .completoU4)
        XCTAssertEqual(ModoSpotlightMaximo.sugerido(datos(1_960_000_000)), .completoU4)
    }
}
