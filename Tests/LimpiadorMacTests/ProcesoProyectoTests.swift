import Foundation
import XCTest
@testable import LimpiadorMac

final class ProcesoProyectoTests: XCTestCase {
    private let raiz = "/proyecto-simulado/OpenBot"
    private let head: pid_t = 8101
    private let bun: pid_t = 8102
    private let shell: pid_t = 8103

    private func captura(_ pids: [pid_t], todos: Bool = true) -> Procesos {
        var p = Procesos()
        p.abiertos = ArchivosAbiertos.indexar(
            pids: pids, nombres: [head: "head", bun: "bun", shell: "zsh"],
            terminales: [shell], todos: todos
        ) { pid in
            if pid == self.bun {
                return (self.raiz, [self.raiz + "/native/target/release/lib.dylib",
                                    self.raiz + "/node_modules/addon/lib.node"])
            }
            return (self.raiz, [])
        }
        return p
    }

    private func elemento() -> Elemento {
        Elemento(nombre: "Intermedios", detalle: "", consecuencia: "",
                 rutas: [URL(fileURLWithPath: raiz + "/native/target/release")],
                 tamano: 100_000_000, categoria: .proyectos, riesgo: .seguro, marcable: true,
                 enUso: .proyecto(nombre: "OpenBot", raiz: raiz), nivel: .maximo)
    }

    func testPriorizaElProcesoConArchivosAunqueElLectorAparezcaPrimero() {
        for orden in [[head, bun, shell], [bun, shell, head]] {
            let p = captura(orden)
            XCTAssertEqual(p.quienUsa(elemento()), "bun")
            XCTAssertEqual(p.abiertos.proceso(dentroDe: raiz), bun)
            XCTAssertEqual(p.abiertos.procesos(dentroDe: raiz), [head, bun, shell])
            XCTAssertEqual(p.abiertos.procesos(dentroDe: raiz + "/native/target"), [bun])
            XCTAssertEqual(p.abiertos.procesos(dentroDe: raiz + "/node_modules"), [bun])
            XCTAssertEqual(captura(orden, todos: false).quienUsa(elemento()), "bun")
        }
    }

    func testUnDirectorioDeTrabajoDeHeadSigueBloqueandoSinBun() {
        let p = captura([head, shell])
        var el = elemento()
        Evaluador.actualizarUso(&el, procesos: p)
        XCTAssertTrue(el.abiertoAhora)
        XCTAssertEqual(el.usadoPor, "head")
        XCTAssertTrue(PlanMaximo.calcular([el]).aLimpiar(sinBorrar: true, cuesta: true, aMano: true).isEmpty)
        XCTAssertNil(captura([shell]).quienUsa(el))
        XCTAssertEqual(captura([shell]).abiertos.hayAbierto(dentroDe: raiz), "zsh")
    }

    func testSeActualizaElMotivoSinPerderAvisosNiConsentimiento() {
        var el = elemento()
        el.desmarcadoAMano = true
        let aviso = Motivo.aviso("clock", "Pendiente", "Esperar.")
        el.motivos = [aviso]
        Evaluador.actualizarUso(&el, procesos: captura([head]))
        XCTAssertEqual(el.motivos.last?.etiqueta, "En uso por head")
        for _ in 0..<2 { Evaluador.actualizarUso(&el, procesos: captura([head, bun])) }
        XCTAssertEqual(el.motivos.map(\.etiqueta), ["Pendiente", "En uso por bun"])
        XCTAssertEqual(el.usadoPor, "bun")
        var incompleta = captura([])
        incompleta.fiable = false
        Evaluador.actualizarUso(&el, procesos: incompleta)
        XCTAssertEqual(el.usadoPor, "bun")
        XCTAssertTrue(el.abiertoAhora)
        Evaluador.actualizarUso(&el, procesos: captura([]))
        XCTAssertNil(el.usadoPor)
        XCTAssertFalse(el.abiertoAhora)
        XCTAssertEqual(el.motivos, [aviso])
        XCTAssertTrue(el.desmarcadoAMano)
        XCTAssertFalse(el.seleccionado)
    }
}
