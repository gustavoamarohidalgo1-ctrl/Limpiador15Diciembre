import Foundation
import XCTest
@testable import LimpiadorMac

final class IntegracionMaximo200Tests: XCTestCase {
    private func elemento(_ ruta: String) -> Elemento {
        Elemento(nombre: "Prueba", detalle: "", consecuencia: "", rutas: [URL(fileURLWithPath: ruta)],
                 tamanosRutas: [10_000_000], tamano: 10_000_000, categoria: .sistema,
                 riesgo: .seguro, seleccionado: true, marcable: true)
    }

    func testArchivoExcluyePadreHijosYCompresionInclusoTrasCerrarUnaApp() {
        let raiz = "/private/tmp/siga-caso.123456"
        let hermano = elemento(raiz + "7/resultado")
        let padre = elemento("/private/tmp")
        let hijo = elemento("/tmp/siga-caso.123456/log")
        var comp = elemento("/datos")
        comp.accion = .comprimir(Compresion(raices: [raiz + "/venv"], minDias: 1))
        var cierre = elemento(raiz + "/web")
        cierre.abiertoAhora = true
        let bloqueo = BloqueoDeApp(bundleID: "com.brave.browser", nombre: "Brave", url: nil, elementos: [cierre.id])
        let lista = [hermano, padre, hijo, comp, cierre]
        let plan = PlanMaximo.calcular(lista, bloqueos: [bloqueo])
        let lote = LoteMaximo(plan: plan, visibles: lista, indice: nil, bloqueos: [bloqueo],
                              bloqueoGradle: nil, archivar: [raiz])
        XCTAssertTrue(lote.apps.isEmpty)
        XCTAssertEqual(lote.usuario.map(\.id), [hermano.id])
        XCTAssertEqual(lote.bytesInmediatos, hermano.tamano)
        XCTAssertEqual(lote.excluidos, Set([padre.id, hijo.id, comp.id, cierre.id]))
    }

    func testNoSeSumaUnPaqueteTrasCerrarLaAppSiSeConservanLasInstalaciones() {
        var paquete = elemento("/casa/Openbot43-main/node_modules/paquete")
        paquete.abiertoAhora = true
        let bloqueo = BloqueoDeApp(bundleID: "com.brave.browser", nombre: "Brave", url: nil, elementos: [paquete.id])
        let lote = LoteMaximo(plan: .calcular([paquete], bloqueos: [bloqueo]), visibles: [paquete], indice: nil,
                              bloqueos: [bloqueo], bloqueoGradle: nil, conservarInstalaciones: true)
        XCTAssertTrue(lote.apps.isEmpty)
        XCTAssertEqual(lote.bytesInmediatos, 0)
    }

    func testConservaArchivoAnteriorYGuiaSinAceptarEnlaces() throws {
        let fm = FileManager.default
        let dir = URL(fileURLWithPath: Rutas.tmp).appendingPathComponent("lm-copia-" + UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: dir) }
        let archivo = dir.appendingPathComponent("SIGA-pruebas-2026-12-11.tar.zst")
        let guia = dir.appendingPathComponent("SIGA-restaurar-2026-12-11.txt")
        for u in [archivo, guia] {
            XCTAssertTrue(fm.createFile(atPath: u.path, contents: Data([42]), attributes: [.posixPermissions: 0o600]))
        }
        let indice = Indice()
        indice.copiasSIGA = ArchivoSIGA.copias(en: dir)
        XCTAssertEqual(indice.copiasSIGA.map(\.archivo), [archivo])
        let candidatos = [elemento(archivo.path), elemento(guia.path), elemento(dir.path)]
        let lote = LoteMaximo(plan: .calcular(candidatos), visibles: candidatos,
                              indice: indice, bloqueos: [], bloqueoGradle: nil)
        XCTAssertTrue(lote.inmediatos.isEmpty)
        try fm.removeItem(at: guia)
        try fm.createSymbolicLink(at: guia, withDestinationURL: archivo)
        XCTAssertTrue(ArchivoSIGA.copias(en: dir).isEmpty)
    }

    #if DEBUG
    func testArchivoDeUnClusterPostgres16RealSinLevantarElServidor() throws {
        let fm = FileManager.default
        let candidatos = Rutas.homebrew.flatMap { [$0 + "/opt/postgresql@16/bin/initdb", $0 + "/bin/initdb"] }
        guard ArchivoSIGA.postgresDisponible,
              let initdb = candidatos.first(where: fm.isExecutableFile(atPath:)),
              Shell.ejecutar(initdb, ["--version"]).salida.contains(" 16.") else {
            throw XCTSkip("Requiere PostgreSQL 16 instalado.")
        }
        let tmp = URL(fileURLWithPath: Rutas.tmp)
        let sesion = tmp.appendingPathComponent("siga-prueba." + UUID().uuidString.prefix(8))
        let destino = tmp.appendingPathComponent("verificacion-" + UUID().uuidString)
        try fm.createDirectory(at: sesion, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: sesion) }
        try fm.createDirectory(at: destino, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: destino) }
        let datos = sesion.appendingPathComponent("pg")
        let r = Shell.ejecutar(initdb, ["-D", datos.path, "--auth-local=peer", "--auth-host=scram-sha-256",
                                        "--locale=C", "--encoding=UTF8", "--no-sync"])
        XCTAssertEqual(r.estado, 0)
        let fecha = Date(timeIntervalSinceNow: 3 * 3600)
        let plan = try XCTUnwrap(ArchivoSIGA.analizar([sesion.path], procesos: Procesos(), ahora: fecha))
        XCTAssertEqual(plan.bases, 1)
        let resultado = try ArchivoSIGA.probar(plan, destino: destino, ahora: fecha)
        XCTAssertNil(resultado.aviso)
        XCTAssertGreaterThan(resultado.ahorro, 0)
        XCTAssertTrue(fm.fileExists(atPath: resultado.archivo.path))
        XCTAssertFalse(fm.fileExists(atPath: sesion.path))
    }
    #endif
}
