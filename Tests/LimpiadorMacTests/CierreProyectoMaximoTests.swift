import Darwin
import Foundation
import XCTest
@testable import LimpiadorMac

final class CierreProyectoMaximoTests: XCTestCase {
    /// Ninguna prueba consulta un PID ni envía señales al sistema. Las capturas,
    /// la salida y el paso del tiempo son datos de la simulación.
    private final class Simulacion {
        typealias Proceso = BloqueoProyecto.Proceso
        let raiz: String
        let bun: pid_t = 800_011
        let head: pid_t = 800_012
        let shell: pid_t = 800_013
        var procesos = Procesos()
        var identidades = [pid_t: Proceso]()
        var solicitados = [pid_t]()
        var android = Set<pid_t>()
        var termina = true
        var duranteCierre: (() -> Void)?
        var consulta: ((pid_t) -> Proceso?)?
        let item: Elemento

        init(_ ruta: String) {
            raiz = ruta
            item = Elemento(nombre: "Caché de Vite", detalle: "", consecuencia: "",
                            rutas: [URL(fileURLWithPath: ruta + "/node_modules/.vite")],
                            categoria: .proyectos, riesgo: .seguro, marcable: true,
                            motivos: [.aviso("play.circle.fill", "En uso", "Proyecto en uso")],
                            enUso: .proyecto(nombre: Rutas.nombre(ruta), raiz: ruta),
                            abiertoAhora: true, usadoPor: "bun", nivel: .maximo)
            identidades[bun] = identidad(bun)
            identidades[head] = identidad(head)
            actualizar()
        }

        func identidad(_ pid: pid_t, uid: uid_t = getuid(), ejecutable: String? = nil,
                       inicio: UInt64 = 15, trabajo: String? = nil) -> Proceso {
            let ruta = ejecutable ?? (pid == bun ? Rutas.enHome(".bun/bin/bun").path : "/usr/bin/head")
            return .init(pid: pid, uid: uid, ruta: ruta, segundos: 1000,
                         microsegundos: inicio, trabajo: trabajo ?? raiz)
        }

        func actualizar(usaBiblioteca: Bool = true, cwdTerminal: String? = nil) {
            var p = Procesos()
            var info = [String: Procesos.InfoApp]()
            let nombres = [bun: "bun", head: "head", shell: "zsh"]
            for (pid, id) in identidades {
                p.padres[pid] = 1
                p.programas.append(.init(pid: pid, ruta: id.ruta, apps: &info))
            }
            p.abiertos = ArchivosAbiertos.indexar(pids: Array(identidades.keys) + [shell],
                nombres: nombres, terminales: [shell], todos: true) { pid in
                if pid == self.shell { return (cwdTerminal ?? self.raiz, []) }
                let rutas = pid == self.bun && usaBiblioteca ? [self.raiz + "/native/target/debug/libdemo.dylib"] : []
                return (self.raiz, rutas)
            }
            procesos = p
        }

        var entorno: CierreProyectoMaximo.Entorno {
            .init(capturar: { self.procesos },
                  identidad: { pid in
                      if let consulta = self.consulta { return consulta(pid) }
                      return self.identidades[pid]
                  },
                  android: { _ in self.android },
                  solicitar: { pid in
                      self.solicitados.append(pid)
                      if self.termina {
                          self.identidades.removeValue(forKey: pid)
                          self.actualizar()
                      }
                      self.duranteCierre?()
                      return true
                  },
                  salio: { self.identidades[$0] == nil }, esperar: {})
        }

        func grupos(_ visibles: [Elemento]? = nil) -> [BloqueoProyecto] {
            CierreProyectoMaximo.bloqueos(visibles ?? [item], procesos, entorno: entorno)
        }

        func simular(_ grupo: BloqueoProyecto, elementos: [Elemento]? = nil,
                     cancelar: () -> Bool = { false }) -> CierreProyectoMaximo.Resultado {
            CierreProyectoMaximo.detener(grupo, elementos: elementos ?? [item], cancelado: cancelar, entorno: entorno)
        }
    }

    private func proyecto(_ comprobar: (Simulacion) throws -> Void) throws {
        let fm = FileManager.default
        let raiz = Rutas.tmp + "/lm-cierre-" + UUID().uuidString
        try fm.createDirectory(atPath: raiz, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(atPath: raiz) }
        try fm.createDirectory(atPath: raiz + "/node_modules/.vite", withIntermediateDirectories: true)
        for nombre in ["package.json", "bun.lock"] {
            try Data("{}".utf8).write(to: URL(fileURLWithPath: raiz + "/" + nombre))
        }
        try comprobar(Simulacion(raiz))
    }

    func testParejaConfirmadaSeRevalidaYLiberaSoloLoAprobado() throws {
        try proyecto { s in
            let grupo = try XCTUnwrap(s.grupos().first)
            XCTAssertEqual(grupo.raiz, s.raiz)
            XCTAssertTrue(grupo.descripcion.contains("bun (PID \(s.bun))"))
            XCTAssertTrue(grupo.descripcion.contains("head (PID \(s.head))"))
            XCTAssertEqual(s.procesos.abiertos.procesos(dentroDe: s.raiz), [s.bun, s.head, s.shell])
            XCTAssertEqual(s.procesos.abiertos.procesos(dentroDe: s.raiz, terminales: false), [s.bun, s.head])
            let otra = Simulacion(s.raiz).item
            let resultado = s.simular(grupo, elementos: [s.item, otra])
            XCTAssertTrue(resultado.exito, resultado.detalle)
            XCTAssertEqual(resultado.libres.map(\.id), [s.item.id])
            XCTAssertTrue(resultado.libres.allSatisfy { !$0.abiertoAhora && $0.avisos.isEmpty })
            XCTAssertEqual(Set(s.solicitados), [s.bun, s.head])
        }
    }

    func testVinculoRealYTerminalDentroDeLaSeleccion() throws {
        try proyecto { s in
            s.actualizar(usaBiblioteca: false)
            s.procesos.lineas = ["bun " + s.raiz + "/node_modules/demo"]
            s.procesos.pidsDeLineas = [s.bun]
            XCTAssertTrue(s.grupos().isEmpty)
            s.actualizar(cwdTerminal: s.raiz + "/node_modules/.vite")
            XCTAssertTrue(s.grupos().isEmpty)
            s.identidades.removeValue(forKey: s.bun)
            s.actualizar()
            XCTAssertTrue(s.grupos().isEmpty)
        }
    }

    func testLaCacheDeBunSoloSeOfreceConElProyectoYUnUnicoBun() throws {
        try proyecto { s in
            let cache = Elemento(nombre: "Caché de bun", detalle: "", consecuencia: "",
                                 rutas: [Rutas.enHome("Library/Caches/bun")], categoria: .cachesApps,
                                 riesgo: .seguro, marcable: true, enUso: .app(nombre: "bun", claves: ["bun", "bun"]),
                                 abiertoAhora: true)
            XCTAssertTrue(s.grupos([cache]).isEmpty)
            let visibles = [s.item, cache]
            let completo = try XCTUnwrap(s.grupos(visibles).first)
            XCTAssertEqual(Set(completo.elementos), [s.item.id, cache.id])
            var info = [String: Procesos.InfoApp]()
            s.procesos.programas.append(.init(pid: 800_014, ruta: Rutas.enHome(".bun/bin/bun").path, apps: &info))
            XCTAssertEqual(s.grupos(visibles).first?.elementos, [s.item.id])
            XCTAssertFalse(s.simular(completo, elementos: visibles).exito)
            XCTAssertTrue(s.solicitados.isEmpty)
        }
    }

    func testLoteCuentaProyectoSoloHastaDondeSeAutorizaElCierre() throws {
        try proyecto { s in
            var el = s.item
            el.tamano = 2_576_000_000
            el.tamanosRutas = [el.tamano]
            let grupo = try XCTUnwrap(s.grupos([el]).first)
            let propuesta = CierresDeSesion(proyectos: [grupo])
            func lote(_ omitir: Set<String> = [], coste: Bool = true, deficit: Int64? = nil) -> LoteMaximo {
                LoteMaximo(plan: .calcular([el]), visibles: [el], indice: nil,
                           bloqueos: [], bloqueoGradle: nil, propuesta: propuesta,
                           proyectosSaltados: omitir, coste: coste, deficit: deficit)
            }
            XCTAssertTrue(lote().usuario.isEmpty)
            XCTAssertEqual(lote().sesion, propuesta)
            XCTAssertEqual(lote().bytesInmediatos, el.tamano)
            for reducido in [lote([s.raiz]), lote(coste: false), lote(deficit: 0)] {
                XCTAssertEqual(reducido.bytesInmediatos, 0)
                XCTAssertTrue(reducido.sesion.vacios)
            }
            el.desmarcadoAMano = true
            XCTAssertEqual(lote().bytesInmediatos, 0)
            XCTAssertTrue(lote().sesion.vacios)
        }
    }

    func testSiSeCierraTodaLaTuberiaNoSeEnviaOtraPeticion() throws {
        try proyecto { s in
            let grupo = try XCTUnwrap(s.grupos().first)
            s.duranteCierre = { [unowned s] in
                s.identidades.removeAll()
                s.actualizar()
            }
            let resultado = s.simular(grupo)
            XCTAssertEqual(resultado.libres.map(\.id), [s.item.id])
            XCTAssertEqual(s.solicitados, [s.head])
        }
    }

    func testInterrupcionEntrePeticionesNoActuaSobreElSiguientePID() throws {
        try proyecto { s in
            let grupo = try XCTUnwrap(s.grupos().first)
            s.duranteCierre = { [unowned s] in s.procesos.editoresSinLeer = ["Editor"] }
            XCTAssertTrue(s.simular(grupo).libres.isEmpty)
            XCTAssertEqual(s.solicitados, [s.head])
        }
    }

    func testNoProponeDetenerEditoresAntecesoresAndroidNiHerramientasDesconocidas() throws {
        try proyecto { s in
            s.procesos.proyectosEnEditores[s.raiz.lowercased()] = "Editor"
            XCTAssertTrue(s.grupos().isEmpty)
            s.actualizar()
            s.procesos.padres[getppid()] = s.bun
            XCTAssertTrue(s.grupos().isEmpty)
            s.actualizar()
            s.android = [s.head]
            XCTAssertTrue(s.grupos().isEmpty)
            s.android = []
            s.procesos.padres[s.head] = 77
            XCTAssertTrue(s.grupos().isEmpty)
            s.identidades[s.bun] = s.identidad(s.bun, ejecutable: "/tmp/bun")
            s.actualizar()
            XCTAssertTrue(s.grupos().isEmpty)
            XCTAssertTrue(s.solicitados.isEmpty)
        }
    }

    func testRechazaReutilizacionDePIDCambioDeUsuarioRutaOCarpeta() throws {
        try proyecto { s in
            let aprobado = try XCTUnwrap(s.grupos().first)
            for cambio in [s.identidad(s.bun, inicio: 16), s.identidad(s.bun, uid: getuid() + 1),
                           s.identidad(s.bun, ejecutable: "/bin/sh"), s.identidad(s.bun, trabajo: "/")] {
                s.identidades[s.bun] = cambio
                XCTAssertFalse(s.simular(aprobado).exito)
                XCTAssertTrue(s.solicitados.isEmpty)
            }
        }
    }

    func testRevalidaLaIdentidadJustoAntesDePedirElCierre() throws {
        try proyecto { s in
            let grupo = try XCTUnwrap(s.grupos().first)
            var veces = 0
            s.consulta = { [unowned s] pid in
                if pid == s.head { veces += 1 }
                return pid == s.head && veces > 1 ? s.identidad(pid, inicio: 17) : s.identidades[pid]
            }
            XCTAssertTrue(s.simular(grupo).libres.isEmpty)
            XCTAssertTrue(s.solicitados.isEmpty)
        }
    }

    func testDesmarcadoCancelacionYCapturaFallidaNoSenalan() throws {
        try proyecto { s in
            let grupo = try XCTUnwrap(s.grupos().first)
            var otro = s.item
            otro.desmarcadoAMano = true
            XCTAssertFalse(s.simular(grupo, elementos: [otro]).exito)
            XCTAssertFalse(s.simular(grupo, cancelar: { true }).exito)
            s.procesos.fiable = false
            XCTAssertFalse(s.simular(grupo).exito)
            XCTAssertTrue(s.solicitados.isEmpty)
        }
    }

    func testNuncaEscalaSiElProcesoNoSaleYConservaAnteActividadNueva() throws {
        try proyecto { s in
            s.termina = false
            let grupo = try XCTUnwrap(s.grupos().first)
            XCTAssertTrue(s.simular(grupo).libres.isEmpty)
            XCTAssertEqual(s.solicitados.count, 2)
        }
        try proyecto { s in
            let grupo = try XCTUnwrap(s.grupos().first)
            s.duranteCierre = { [unowned s] in
                if s.identidades.isEmpty { s.procesos.proyectosEnEditores[s.raiz.lowercased()] = "Editor" }
            }
            XCTAssertTrue(s.simular(grupo).libres.isEmpty)
        }
    }
}
